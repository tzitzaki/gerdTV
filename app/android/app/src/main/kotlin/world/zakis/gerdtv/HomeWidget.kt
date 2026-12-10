package world.zakis.gerdtv

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.view.View
import android.widget.RemoteViews
import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

// The phone's home-screen widget: Continue watching and the favourite channels with what runs on them now. Dart sends
// the rows whenever the app icon's quick actions change (app/lib/services/tv_home.dart, setHomeWidget); they are kept
// in SharedPreferences, so the widget also draws while gerdTV is closed: the system redraws it every 30 minutes
// (res/xml/home_widget_info.xml), and a channel then shows the programme of its now and next that runs at that time.
// A tap opens the row's item like a quick action (TvHome.EXTRA_PROFILE, EXTRA_ITEM → MainActivity.openItem).
// Debugging: `adb shell dumpsys appwidget` lists the placed widgets; the stored rows are in shared_prefs/home_widget.xml.
class HomeWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) = draw(context, manager, ids)

    companion object {
        private const val PREFS = "home_widget"

        /** The six lines of res/layout/home_widget.xml (tv_home.dart sends at most six rows). */
        private val lines = intArrayOf(R.id.row0, R.id.row1, R.id.row2, R.id.row3, R.id.row4, R.id.row5)

        fun update(context: Context, profile: String, rows: List<Map<String, Any?>>) {
            val json = JSONArray(rows.map { JSONObject(it) })
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putString("profile", profile).putString("rows", json.toString()).apply()
            val manager = AppWidgetManager.getInstance(context)
            draw(context, manager, manager.getAppWidgetIds(ComponentName(context, HomeWidget::class.java)))
        }

        private fun draw(context: Context, manager: AppWidgetManager, ids: IntArray) {
            if (ids.isEmpty()) return // none placed
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val profile = prefs.getString("profile", "") ?: ""
            val rows = JSONArray(prefs.getString("rows", "[]"))
            val views = RemoteViews(context.packageName, R.layout.home_widget)
            // The header opens gerdTV as it is.
            views.setOnClickPendingIntent(
                R.id.header,
                PendingIntent.getActivity(
                    context, 0, Intent(context, MainActivity::class.java),
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                ),
            )
            val now = System.currentTimeMillis() / 1000
            val clock = SimpleDateFormat("HH:mm", Locale.getDefault())
            lines.forEachIndexed { i, line ->
                val row = rows.optJSONObject(i)
                if (row == null) {
                    views.setViewVisibility(line, View.GONE)
                    return@forEachIndexed
                }
                // A channel's programme running now (its now may have ended since: then its next).
                val programmes = row.optJSONArray("programmes") ?: JSONArray()
                val running = (0 until programmes.length()).map { programmes.getJSONObject(it) }
                    .firstOrNull { it.getLong("start") <= now && now < it.getLong("stop") }
                val detail = running?.let { "${it.getString("title")} · ${clock.format(Date(it.getLong("stop") * 1000))}" }
                    ?: row.optString("subtitle")
                views.setViewVisibility(line, View.VISIBLE)
                views.setTextViewText(line, listOf(row.getString("title"), detail).filter { it.isNotEmpty() }.joinToString("  ·  "))
                val open = Intent(context, MainActivity::class.java)
                    .setAction(Intent.ACTION_VIEW)
                    .putExtra(TvHome.EXTRA_PROFILE, profile)
                    .putExtra(TvHome.EXTRA_ITEM, row.getString("key"))
                // One request code per line: the intents differ only in their extras, which PendingIntent doesn't compare.
                views.setOnClickPendingIntent(
                    line,
                    PendingIntent.getActivity(
                        context, i + 1, open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                    ),
                )
            }
            manager.updateAppWidget(ids, views)
        }
    }
}
