/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 * <p>
 * Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
 * All rights reserved.
 * Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */
package com.alexmercerind.media_kit_video;

import android.graphics.Rect;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.ViewGroup;

import java.lang.reflect.Method;
import java.util.HashSet;
import java.util.Locale;
import java.util.Objects;

import io.flutter.view.TextureRegistry;

public class VideoOutput implements TextureRegistry.SurfaceProducer.Callback {
    private static final String TAG = "VideoOutput";
    private static final Method newGlobalObjectRef;
    private static final Method deleteGlobalObjectRef;
    private static final HashSet<Long> deletedGlobalObjectRefs = new HashSet<>();
    private static final Handler handler = new Handler(Looper.getMainLooper());

    static {
        try {
            // com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper is part of package:media_kit_libs_android_video & package:media_kit_libs_android_audio packages.
            // Use reflection to invoke methods of com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper.
            Class<?> mediaKitAndroidHelperClass = Class.forName("com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper");
            newGlobalObjectRef = mediaKitAndroidHelperClass.getDeclaredMethod("newGlobalObjectRef", Object.class);
            deleteGlobalObjectRef = mediaKitAndroidHelperClass.getDeclaredMethod("deleteGlobalObjectRef", long.class);
            newGlobalObjectRef.setAccessible(true);
            deleteGlobalObjectRef.setAccessible(true);
        } catch (Throwable e) {
            Log.i("media_kit", "package:media_kit_libs_android_video missing. Make sure you have added it to pubspec.yaml.");
            throw new RuntimeException("Failed to initialize com.alexmercerind.media_kit_video.VideoOutput.");
        }
    }

    private long id = 0;
    private long wid = 0;

    private final TextureUpdateCallback textureUpdateCallback;

    private final TextureRegistry.SurfaceProducer surfaceProducer;

    private final Object lock = new Object();

    // gerdTV patch, direct output (Android TV): a view of the app's activity behind the (transparent) Flutter view. mpv
    // draws straight onto its surface and the display hardware scales it, so Flutter copies no video frame. The app
    // sets it before the first player starts and clears it when the activity goes; one output at a time holds it, any
    // other one (multiview) gets a texture as before. Main thread only, like everything here.
    public static SurfaceView directView;
    private static VideoOutput directOwner;

    /** The activity goes, and its view with it. Its engine disposes no output, so the hold on the view ends here. */
    public static void releaseDirectView(SurfaceView gone) {
        if (directView == gone) directView = null;
        if (directOwner != null && directOwner.view == gone) directOwner = null;
    }

    private final SurfaceView view;
    private int directWidth = 0;
    private int directHeight = 0;
    // The surface mpv has now, so a callback that changes nothing doesn't restart its video output.
    private Surface reported;
    private final SurfaceHolder.Callback holderCallback = new SurfaceHolder.Callback() {
        @Override
        public void surfaceCreated(SurfaceHolder holder) {
            // surfaceChanged always follows, with the size.
        }

        @Override
        public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
            reportDirect(holder.getSurface(), width, height);
        }

        @Override
        public void surfaceDestroyed(SurfaceHolder holder) {
            dropDirect();
        }
    };

    VideoOutput(TextureRegistry textureRegistryReference, TextureUpdateCallback textureUpdateCallback) {
        this.textureUpdateCallback = textureUpdateCallback;

        if (directView != null && directOwner == null) {
            directOwner = this;
            view = directView;
            surfaceProducer = null;
            view.getHolder().addCallback(holderCallback);
            return;
        }
        view = null;
        surfaceProducer = textureRegistryReference.createSurfaceProducer();
        surfaceProducer.setCallback(this);
    }

    /** Whether mpv draws on the activity's own surface instead of a Flutter texture. */
    public boolean isDirect() {
        return view != null;
    }

    /** Where the picture lies on the screen, in the window's pixels (null: not shown, but still played). */
    public void setBounds(Rect bounds) {
        if (view == null) return;
        // One pixel instead of hiding it: a hidden view loses its surface, and mpv would restart its output.
        final ViewGroup.MarginLayoutParams params = (ViewGroup.MarginLayoutParams) view.getLayoutParams();
        params.leftMargin = bounds == null ? 0 : bounds.left;
        params.topMargin = bounds == null ? 0 : bounds.top;
        params.width = bounds == null ? 1 : bounds.width();
        params.height = bounds == null ? 1 : bounds.height();
        view.setLayoutParams(params);
    }

    private void reportDirect(Surface surface, int width, int height) {
        // Until the video's size is known the surface has the view's: mpv would start on it and once more after.
        if (width != directWidth || height != directHeight || !surface.isValid() || surface == reported) return;
        dropRef();
        reported = surface;
        wid = newGlobalObjectRef(surface);
        textureUpdateCallback.onTextureUpdate(id, wid, width, height);
    }

    private void dropDirect() {
        reported = null;
        if (wid == 0) return; // by what mpv has: [reported] is empty while a new size is on its way
        textureUpdateCallback.onTextureUpdate(id, 0, directWidth, directHeight);
        dropRef();
    }

    private void dropRef() {
        if (wid == 0) return;
        final long widReference = wid;
        wid = 0;
        // mpv lets go of it a moment later, as in onSurfaceCleanup.
        handler.postDelayed(() -> deleteGlobalObjectRef(widReference), 5000);
    }

    public void dispose() {
        if (view != null) {
            view.getHolder().removeCallback(holderCallback);
            dropDirect();
            setBounds(null);
            view.setVisibility(SurfaceView.GONE);
            if (directOwner == this) directOwner = null;
            return;
        }
        synchronized (lock) {
            try {
                surfaceProducer.getSurface().release();
            } catch (Throwable e) {
                Log.e(TAG, "dispose", e);
            }
            try {
                surfaceProducer.release();
            } catch (Throwable e) {
                Log.e(TAG, "dispose", e);
            }
            onSurfaceCleanup();
        }
    }

    public void setSurfaceSize(int width, int height) {
        setSurfaceSize(width, height, false);
    }

    private void setSurfaceSize(int width, int height, boolean force) {
        if (view != null) {
            if (width == directWidth && height == directHeight) return;
            directWidth = width;
            directHeight = height;
            // A new size makes a new buffer behind the same Surface object: mpv has to look at it again.
            reported = null;
            view.getHolder().setFixedSize(width, height);
            view.setVisibility(SurfaceView.VISIBLE);
            return;
        }
        synchronized (lock) {
            try {
                if (!force && surfaceProducer.getWidth() == width && surfaceProducer.getHeight() == height) {
                    return;
                }
                surfaceProducer.setSize(width, height);
                onSurfaceAvailable();
            } catch (Throwable e) {
                Log.e(TAG, "setSurfaceSize", e);
            }
        }
    }

    @Override
    public void onSurfaceAvailable() {
        synchronized (lock) {
            Log.i(TAG, "onSurfaceAvailable");
            id = surfaceProducer.id();
            wid = newGlobalObjectRef(surfaceProducer.getSurface());
            textureUpdateCallback.onTextureUpdate(id, wid, surfaceProducer.getWidth(), surfaceProducer.getHeight());
        }
    }

    @Override
    public void onSurfaceCleanup() {
        synchronized (lock) {
            Log.i(TAG, "onSurfaceCleanup");
            textureUpdateCallback.onTextureUpdate(id, 0, surfaceProducer.getWidth(), surfaceProducer.getHeight());
            if (wid != 0) {
                final long widReference = wid;
                handler.postDelayed(() -> deleteGlobalObjectRef(widReference), 5000);
            }
        }
    }

    private static long newGlobalObjectRef(Object object) {
        Log.i(TAG, String.format(Locale.ENGLISH, "newGlobalRef: object = %s", object));
        try {
            return (long) Objects.requireNonNull(newGlobalObjectRef.invoke(null, object));
        } catch (Throwable e) {
            Log.e(TAG, "newGlobalRef", e);
            return 0;
        }
    }

    private static void deleteGlobalObjectRef(long ref) {
        if (deletedGlobalObjectRefs.contains(ref)) {
            Log.i(TAG, String.format(Locale.ENGLISH, "deleteGlobalObjectRef: ref = %d ALREADY DELETED", ref));
            return;
        }
        if (deletedGlobalObjectRefs.size() > 100) {
            deletedGlobalObjectRefs.clear();
        }
        deletedGlobalObjectRefs.add(ref);
        Log.i(TAG, String.format(Locale.ENGLISH, "deleteGlobalObjectRef: ref = %d", ref));
        try {
            deleteGlobalObjectRef.invoke(null, ref);
        } catch (Throwable e) {
            Log.e(TAG, "deleteGlobalObjectRef", e);
        }
    }
}
