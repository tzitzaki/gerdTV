package world.zakis.gerdtv

// The Android side of "playback keeps going" (docs/ARCHITECTURE.md, "Platform channels"):
// - Picture-in-Picture: while something plays, leaving the app (Home, another app) shrinks it to the system's floating
//   window instead of stopping; Dart is told so it shows only the picture (Session.pictureMode).
// - Background playback: PlaybackService (a foreground service with a notification, wake and Wi-Fi locks) keeps the
//   process and the stream alive with the screen off, until Dart says playback stopped.
// - The launcher icon: one <activity-alias> per logo in the manifest, exactly one enabled (setLogo).
// - Voice search: the search field's mic starts the system's speech recognizer (RecognizerIntent); it records, so
//   gerdTV needs no microphone permission. voiceAvailable says whether one is installed (<queries> in the manifest).
// - Updates: installApk hands the downloaded APK to the system's installer through a FileProvider (res/xml/
//   file_paths.xml); the user confirms there, and allows "install unknown apps" for gerdTV the first time.
// - Quick actions: setQuickActions(profile, items) sets the launcher icon's shortcuts (ShortcutManager); each opens
//   its item like a TV home screen entry (takeOpenItem at start, openItem while running).
// - The home-screen widget: setHomeWidget(profile, rows) hands its rows to HomeWidget.kt; a tap opens like a quick action.
// - Settings → Your data: saveToDownloads writes the export into the public Downloads folder (MediaStore, Android
//   10+, no permission needed); older Android gets the app's own Downloads folder and the path is returned.
// Channel "gerdtv/platform": Dart → setPlaying(Boolean, String title), nowPlaying(…) and
// clearNowPlaying() (the media session's card, PlaybackService; its play/pause → mediaCommand(String)), setFloating(Boolean), setLogo(String name), installApk(String
// path), saveToDownloads(String name, String text) → String, systemVolume(String change) → true, voiceAvailable(), listen(String prompt) → String?
// (null: cancelled or nothing heard); native →
// pictureMode(Boolean).
// Debug hints: `adb shell dumpsys activity services world.zakis.gerdtv` shows the service; PiP needs
// android:supportsPictureInPicture in the manifest and Android 8+.

import android.app.PictureInPictureParams
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.content.ContentValues
import android.content.res.Configuration
import android.graphics.Rect
import android.os.Environment
import android.provider.MediaStore
import android.os.Build
import android.speech.RecognizerIntent
import android.util.Rational
import android.view.SurfaceView
import android.view.View
import android.widget.FrameLayout
import androidx.core.content.FileProvider
import com.alexmercerind.media_kit_video.VideoOutput
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.RenderMode
import io.flutter.embedding.android.TransparencyMode
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.renderer.FlutterRenderer
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var channel: MethodChannel? = null
    /** A gerdtv:// link that came while Dart was starting, and whether Dart has asked for the start link (takeLink). */
    private var pendingLink: String? = null
    private var dartAsked = false
    private var playing = false
    private var multicast: android.net.wifi.WifiManager.MulticastLock? = null
    private var playingTitle = ""
    /// The running recording's title, or null.
    private var recording: String? = null
    /// The Dart call waiting for the folder picker's answer.
    private var picking: MethodChannel.Result? = null

    /// The foreground service runs while something plays or records.
    private fun updateService() {
        val title = if (playing) playingTitle else recording ?: ""
        val service = Intent(this, PlaybackService::class.java).putExtra("title", title)
        when {
            !playing && recording == null -> stopService(service)
            // Running already: only its title changes. Starting it again from the background (a new episode, the
            // recordings check every 20 s) throws ForegroundServiceStartNotAllowedException on Android 12+.
            PlaybackService.retitle(title) -> {}
            else -> startForegroundServiceCompat(service)
        }
    }

    @Suppress("DEPRECATION") // FlutterActivity is no ComponentActivity: no Activity Result API here
    private fun pickFolder(result: MethodChannel.Result) {
        // Tried rather than checked with resolveActivity: since Android 11 package visibility hides the picker from
        // that check without a <queries> entry, so the system picker was never offered.
        picking?.success(null)
        picking = result
        try {
            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), FOLDER_REQUEST)
        } catch (e: android.content.ActivityNotFoundException) {
            picking = null
            result.success(null)
        }
    }

    /// Leaving the app floats the picture (Dart decides: lib/player/floating.dart).
    private var floating = false

    /// The Dart call waiting for the speech recognizer's answer (one at a time).
    private var listening: MethodChannel.Result? = null

    /// Android TV: the picture on a surface of its own behind the interface (owner decision). mpv draws straight onto it
    /// and the display hardware puts the two together, so a video frame costs Flutter nothing; as a texture every frame
    /// went through Flutter's GPU thread, which is what stuttered on a TV box. For that Flutter's own view is see-through
    /// and lies on top; where the picture belongs it clears its pixels (third_party/media_kit_video, video_hole.dart).
    /// Settings → Playback → Picture goes back (the marker file: app/lib/platform/engine.dart), at the next start.
    private val directVideo by lazy { isTv() && !java.io.File(filesDir, "tv-picture-flutter").exists() }

    override fun getRenderMode() = if (directVideo) RenderMode.surface else super.getRenderMode()
    override fun getTransparencyMode() =
        if (directVideo) TransparencyMode.transparent else super.getTransparencyMode()

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        if (!directVideo) return
        // First in the layout: below Flutter's view. No size and hidden until a stream has a picture. Set after
        // super.onCreate made the layout, and before Dart can ask for a video output (that waits for this thread).
        val view = SurfaceView(this).also { videoView = it }.apply {
            visibility = View.GONE
            // Opaque: the display hardware needn't blend the picture with what is behind it.
            holder.setFormat(android.graphics.PixelFormat.RGBX_8888)
        }
        findViewById<FrameLayout>(android.R.id.content).addView(view, 0, FrameLayout.LayoutParams(1, 1))
        VideoOutput.directView = view
    }

    private var videoView: SurfaceView? = null

    override fun onDestroy() {
        // Before the engine goes with this activity: a next one brings its own view.
        videoView?.let { VideoOutput.releaseDirectView(it) }
        super.onDestroy()
        launcherThread.shutdown() // what is queued still runs
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        // Android TV: the video surface is a SurfaceTexture, not Flutter's default ImageReader (HardwareBuffer) from
        // Android 10 on. gerdTV renders with Skia over OpenGL ES (Impeller off, the manifest), and on the Shield live
        // video froze after about a minute with the UI dead while the sound went on; SurfaceTexture is the GL path
        // media_kit used for years. Flutter documents the flag for devices whose HardwareBuffer path breaks video
        // (FlutterRenderer.hasAndroidHardwareBufferDefect); undefined only under Impeller's Vulkan, which is off.
        // Phones keep the default that passed their device checks. Read when media_kit creates its surface, so it
        // must be set before Dart starts. Debugging: logcat "New SurfaceTextureSurfaceProducer" (verbose) shows it.
        if (isTv()) FlutterRenderer.debugForceSurfaceProducerGlTextures = true
        super.configureFlutterEngine(flutterEngine)
        PlaybackService.onCommand = { action -> channel?.invokeMethod("mediaCommand", action) }
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "gerdtv/platform").also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    "setPlaying" -> {
                        playing = call.argument<Boolean>("playing") ?: false
                        playingTitle = call.argument<String>("title") ?: ""
                        updateService()
                        result.success(null)
                    }
                    // A recording runs: the service keeps the process alive also with nothing playing (it's started
                    // while the app is in front, which Android allows; a recording must not freeze in the background).
                    "setRecording" -> {
                        recording = call.argument<String>("title")
                        PlaybackService.recording = recording != null
                        updateService()
                        result.success(null)
                    }
                    // Downloads: whether the network costs money, and the room left on a folder's drive.
                    "metered" -> result.success(
                        (getSystemService(CONNECTIVITY_SERVICE) as android.net.ConnectivityManager).isActiveNetworkMetered,
                    )
                    "freeBytes" -> result.success(java.io.File(call.argument<String>("path") ?: "/").usableSpace)
                    // The recordings folder: the system's folder picker (null: none on this device, e.g. some TVs).
                    "pickFolder" -> pickFolder(result)
                    // A new file in the picked folder: its descriptor (Rust takes it over) and content URI.
                    "createDocument" -> {
                        try {
                            val tree = android.net.Uri.parse(call.argument<String>("tree"))
                            val parent = android.provider.DocumentsContract.buildDocumentUriUsingTree(
                                tree, android.provider.DocumentsContract.getTreeDocumentId(tree),
                            )
                            val doc = android.provider.DocumentsContract.createDocument(
                                contentResolver, parent, "video/mp2t", call.argument<String>("name") ?: "recording.ts",
                            ) ?: throw java.io.IOException("the folder refused a new file")
                            val fd = contentResolver.openFileDescriptor(doc, "w")!!.detachFd()
                            result.success(mapOf("fd" to fd, "uri" to doc.toString()))
                        } catch (e: Exception) {
                            result.error("folder", e.message, null)
                        }
                    }
                    "deleteDocument" -> {
                        val ok = try {
                            android.provider.DocumentsContract.deleteDocument(
                                contentResolver, android.net.Uri.parse(call.argument<String>("uri")),
                            )
                        } catch (e: Exception) {
                            false
                        }
                        result.success(ok)
                    }
                    // Without a picker: the app's own folder on each mounted drive (USB too); deleted on uninstall.
                    "appFolders" -> result.success(
                        getExternalFilesDirs(android.os.Environment.DIRECTORY_MOVIES).filterNotNull().map { it.path },
                    )
                    "nowPlaying" -> {
                        PlaybackService.show(
                            PlaybackService.Card(
                                title = call.argument<String>("title") ?: "",
                                subtitle = call.argument<String>("subtitle") ?: "",
                                artwork = call.argument<String>("artwork"),
                                playing = call.argument<Boolean>("playing") ?: false,
                                positionMs = ((call.argument<Double>("position") ?: 0.0) * 1000).toLong(),
                                durationMs = ((call.argument<Double>("duration") ?: 0.0) * 1000).toLong(),
                            )
                        )
                        result.success(null)
                    }
                    // Cast discovery (mDNS in the core): Android drops multicast packets unless an app holds this.
                    "multicastLock" -> {
                        if (call.argument<Boolean>("on") == true) {
                            if (multicast == null) {
                                val wifi = applicationContext.getSystemService(android.content.Context.WIFI_SERVICE)
                                    as android.net.wifi.WifiManager
                                multicast = wifi.createMulticastLock("gerdTV cast").apply { acquire() }
                            }
                        } else {
                            multicast?.release()
                            multicast = null
                        }
                        result.success(null)
                    }
                    "isTv" -> result.success(isTv())
                    // A remote's volume buttons (Dart: services/remote.dart): the media stream, with the system's
                    // volume bar, as the device's own remote would move it.
                    "systemVolume" -> {
                        val audio = getSystemService(android.content.Context.AUDIO_SERVICE) as android.media.AudioManager
                        val direction = when (call.argument<String>("change")) {
                            "volUp" -> android.media.AudioManager.ADJUST_RAISE
                            "volDown" -> android.media.AudioManager.ADJUST_LOWER
                            else -> android.media.AudioManager.ADJUST_TOGGLE_MUTE
                        }
                        audio.adjustStreamVolume(
                            android.media.AudioManager.STREAM_MUSIC, direction, android.media.AudioManager.FLAG_SHOW_UI
                        )
                        result.success(true)
                    }
                    // The gerdtv:// link gerdTV was started with (once; null without one).
                    "takeLink" -> {
                        dartAsked = true
                        result.success(pendingLink ?: link(intent))
                        pendingLink = null
                        intent.data = null
                    }
                    "takeOpenItem" -> {
                        result.success(openItem(intent))
                        intent.removeExtra(TvHome.EXTRA_ITEM)
                    }
                    "setHomeWidget" -> {
                        val profile = call.argument<String>("profile") ?: ""
                        val rows = call.argument<List<Map<String, Any?>>>("rows") ?: emptyList()
                        onLauncherThread { HomeWidget.update(applicationContext, profile, rows) }
                        result.success(null)
                    }
                    "setQuickActions" -> {
                        val profile = call.argument<String>("profile") ?: ""
                        val items = call.argument<List<Map<String, String>>>("items") ?: emptyList()
                        onLauncherThread { setQuickActions(profile, items) }
                        result.success(null)
                    }
                    "tvHome" -> {
                        val profile = call.argument<String>("profile") ?: ""
                        val resume = call.argument<List<Map<String, Any?>>>("resume") ?: emptyList()
                        val channels = call.argument<List<Map<String, Any?>>>("channels") ?: emptyList()
                        onLauncherThread { TvHome.update(applicationContext, profile, resume, channels) }
                        result.success(null)
                    }
                    // TV only: the display's modes, the current one first (app/lib/player/frame_rate.dart).
                    "displayModes" -> result.success(
                        if (isTv()) {
                            val current = display().mode
                            (listOf(current) + display().supportedModes.filter { m -> m.modeId != current.modeId }).map { m ->
                                mapOf(
                                    "id" to m.modeId, "width" to m.physicalWidth, "height" to m.physicalHeight,
                                    "rate" to m.refreshRate.toDouble(),
                                )
                            }
                        } else emptyList()
                    )
                    // 0: the system's own choice again.
                    "setDisplayMode" -> {
                        window.attributes = window.attributes.apply {
                            preferredDisplayModeId = call.argument<Int>("id") ?: 0
                        }
                        result.success(null)
                    }
                    "clearNowPlaying" -> {
                        PlaybackService.show(null)
                        result.success(null)
                    }
                    "setFloating" -> {
                        // A TV plays only in front (owner decision): no picture-in-picture there.
                        floating = !isTv() && (call.argument<Boolean>("on") ?: false)
                        call.argument<Double>("ratio")?.let { pipRatio = Rational((it * 1000).toInt(), 1000) }
                        val edges = listOf("left", "top", "right", "bottom").mapNotNull { call.argument<Int>(it) }
                        pipFrom = if (edges.size == 4) Rect(edges[0], edges[1], edges[2], edges[3]) else null
                        updatePipParams()
                        result.success(null)
                    }
                    "setLogo" -> {
                        setLogo(call.argument<String>("name") ?: "gtv")
                        result.success(null)
                    }
                    "voiceAvailable" -> result.success(speechIntent("").resolveActivity(packageManager) != null)
                    "listen" -> listen(call.argument<String>("prompt") ?: "", result)
                    "installApk" -> {
                        val apk = java.io.File(call.argument<String>("path") ?: "")
                        val uri = FileProvider.getUriForFile(this, "$packageName.files", apk)
                        startActivity(
                            Intent(Intent.ACTION_VIEW)
                                .setDataAndType(uri, "application/vnd.android.package-archive")
                                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                        )
                        result.success(null)
                    }
                    "openUrl" -> {
                        // A TV may have no browser: false lets Dart show the address instead.
                        try {
                            startActivity(
                                Intent(Intent.ACTION_VIEW, android.net.Uri.parse(call.argument<String>("url") ?: ""))
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                            result.success(true)
                        } catch (e: android.content.ActivityNotFoundException) {
                            result.success(false)
                        }
                    }
                    "saveToDownloads" -> {
                        val name = call.argument<String>("name") ?: "gerdtv.json"
                        val text = call.argument<String>("text") ?: ""
                        val mime = call.argument<String>("mime") ?: "application/json"
                        try {
                            result.success(saveToDownloads(name, mime, text.toByteArray()))
                        } catch (e: Exception) {
                            result.error("save", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    /// Writes [bytes] as [name] ([mime]: Android adds the type's extension if the name lacks it) into Downloads;
    /// returns where it went (shown to the user).
    private fun saveToDownloads(name: String, mime: String, bytes: ByteArray): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            val dir = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: filesDir
            val file = java.io.File(dir, name)
            file.writeBytes(bytes)
            return file.path
        }
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name)
            put(MediaStore.Downloads.MIME_TYPE, mime)
        }
        val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw java.io.IOException("Downloads refused the file")
        contentResolver.openOutputStream(uri).use { it!!.write(bytes) }
        return "Downloads/$name"
    }

    /// Enables the chosen logo's launcher alias and disables the others. DONT_KILL_APP keeps this process running;
    /// the launcher picks up the new icon after a moment (some launchers drop a home-screen shortcut of the old one).
    private fun setLogo(name: String) {
        val aliases = mapOf("gtv" to "LogoGtv", "screen" to "LogoScreen", "monogram" to "LogoMonogram", "signal" to "LogoSignal")
        val chosen = aliases[name] ?: "LogoGtv"
        // Enable first, then disable the rest: there is always a launcher entry, even if the app dies in between.
        for (alias in listOf(chosen) + aliases.values.filter { it != chosen }) {
            packageManager.setComponentEnabledSetting(
                ComponentName(this, "$packageName.$alias"),
                if (alias == chosen) PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                else PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
                PackageManager.DONT_KILL_APP,
            )
        }
    }

    private fun speechIntent(prompt: String) = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
        .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_WEB_SEARCH)
        .putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
        .putExtra(RecognizerIntent.EXTRA_PROMPT, prompt)

    /// Starts the recognizer; its answer arrives in onActivityResult. A recognizer that vanished since voiceAvailable
    /// (uninstalled) answers null instead of crashing.
    @Suppress("DEPRECATION") // FlutterActivity is no ComponentActivity: no Activity Result API here
    private fun listen(prompt: String, result: MethodChannel.Result) {
        listening?.success(null)
        listening = result
        try {
            startActivityForResult(speechIntent(prompt), VOICE_REQUEST)
        } catch (e: android.content.ActivityNotFoundException) {
            listening = null
            result.success(null)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == FOLDER_REQUEST) {
            val tree = data?.data.takeIf { resultCode == RESULT_OK }
            // Kept across restarts: recordings are written there later, also after a reboot.
            tree?.let {
                contentResolver.takePersistableUriPermission(
                    it, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
            }
            picking?.success(tree?.toString() ?: "")
            picking = null
            return
        }
        if (requestCode != VOICE_REQUEST) return
        val text = if (resultCode == RESULT_OK) {
            data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)?.firstOrNull()
        } else null
        listening?.success(text)
        listening = null
    }

    private val launcherThread = java.util.concurrent.Executors.newSingleThreadExecutor()

    /// What the launcher shows of gerdTV (widget, quick actions, TV home), off the UI thread, whose frames the system's
    /// answers held up, and one update at a time. An update a launcher refuses is left out: the next one comes soon.
    private fun onLauncherThread(update: () -> Unit) = launcherThread.execute {
        try {
            update()
        } catch (e: Exception) {
            android.util.Log.w("gerdTV", "launcher not updated", e)
        }
    }

    /// The launcher icon's shortcuts (a long press; Android 7.1+): each opens an item like a TV home screen entry
    /// (EXTRA_PROFILE, EXTRA_ITEM → openItem), so a cold start and a running app are handled alike.
    private fun setQuickActions(profile: String, items: List<Map<String, String>>) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N_MR1) return
        // Shortcuts belong to a launcher entry: the logo's alias enabled now (setLogo switches them; the system drops
        // a disabled one's shortcuts, and the next update sets them on the new one).
        val launcher = packageManager.queryIntentActivities(
            Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER).setPackage(packageName), 0,
        ).firstOrNull()?.activityInfo?.let { ComponentName(it.packageName, it.name) } ?: return
        val shortcuts = items.mapNotNull { item ->
            val key = item["key"] ?: return@mapNotNull null
            val intent = Intent(this, MainActivity::class.java)
                .setAction(Intent.ACTION_VIEW)
                .putExtra(TvHome.EXTRA_PROFILE, profile)
                .putExtra(TvHome.EXTRA_ITEM, key)
            android.content.pm.ShortcutInfo.Builder(this, key)
                .setShortLabel(item["title"]?.ifEmpty { null } ?: key)
                .setLongLabel(listOfNotNull(item["title"], item["subtitle"]).filter { it.isNotEmpty() }.joinToString(" · "))
                .setIcon(android.graphics.drawable.Icon.createWithResource(this, R.mipmap.ic_launcher))
                .setActivity(launcher)
                .setIntent(intent)
                .build()
        }
        try {
            getSystemService(android.content.pm.ShortcutManager::class.java)?.dynamicShortcuts = shortcuts
        } catch (e: IllegalStateException) {
            // Rate limited while in the background (the system's limit); the next update sets them.
            android.util.Log.w("gerdTV", "quick actions not set", e)
        }
    }

    /// What a home screen entry asks for (TvHome), or null for a plain start.
    private fun openItem(intent: Intent): Map<String, String>? {
        val key = intent.getStringExtra(TvHome.EXTRA_ITEM) ?: return null
        return mapOf("profile" to (intent.getStringExtra(TvHome.EXTRA_PROFILE) ?: ""), "key" to key)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        openItem(intent)?.let { channel?.invokeMethod("openItem", it) }
        // Before Dart asked for the start link, its handler may not be there yet: kept for takeLink (the newest wins),
        // as on iOS, macOS and Linux.
        link(intent)?.let { if (dartAsked) channel?.invokeMethod("link", it) else pendingLink = it }
    }

    /** A gerdtv://pair link (the camera scanned another device's pairing QR) or gerdtv://play link, or null. */
    private fun link(intent: Intent): String? =
        intent.data?.takeIf { it.scheme == "gerdtv" && (it.host == "pair" || it.host == "play") }?.toString()

    private fun isTv() = packageManager.hasSystemFeature(PackageManager.FEATURE_LEANBACK)

    @Suppress("DEPRECATION") // Activity.getDisplay needs Android 11
    private fun display() = windowManager.defaultDisplay

    private fun startForegroundServiceCompat(intent: Intent) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent) else startService(intent)
    }

    /// Picture-in-Picture exists here: Android 8+ and the device has it. Low-RAM phones and many TV sticks don't, and
    /// there the PiP calls throw IllegalStateException.
    private fun hasPip() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
        packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)

    /// The floating window has the picture's shape and shrinks from where the picture is (Dart's floatingSpot), so the
    /// system moves the running picture itself instead of the whole app. Android 12+ enters it by itself when the user
    /// leaves while floating is on (smoother than onUserLeaveHint).
    private var pipRatio = Rational(16, 9)
    private var pipFrom: Rect? = null

    private fun pipParams(): PictureInPictureParams {
        val builder = PictureInPictureParams.Builder().setAspectRatio(pipRatio).setSourceRectHint(pipFrom)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) builder.setAutoEnterEnabled(floating)
        return builder.build()
    }

    private fun updatePipParams() {
        if (hasPip()) setPictureInPictureParams(pipParams())
    }

    /// Android 8–11: enter PiP by hand when the user leaves (Home, recents) while floating is on.
    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (floating && hasPip() && Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            enterPictureInPictureMode(pipParams())
        }
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        channel?.invokeMethod("pictureMode", isInPictureInPictureMode)
    }

    private companion object {
        const val VOICE_REQUEST = 7301
        const val FOLDER_REQUEST = 7302
    }
}
