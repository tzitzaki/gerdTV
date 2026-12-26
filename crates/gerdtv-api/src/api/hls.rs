//! Bridge surface for the local HLS that feeds AVPlayer on Apple platforms (logic: gerdtv_core::hls). Started from
//! the library (`Library::start_local_hls`), so the provider URL with its login never crosses into Dart.

use crate::frb_generated::StreamSink;
use gerdtv_core::hls as core;
use std::sync::Mutex;

/// A running local HLS; stops when Dart calls [LocalHlsStream::stop] (dropping it isn't enough while its status is
/// watched).
pub struct LocalHlsStream(pub(crate) Mutex<core::LocalHls>);

/// What the player shows about it (pushed on every change: [LocalHlsStream::watch_status]).
pub struct LocalHlsStatus {
    /// Seconds AVPlayer can rewind.
    pub window_secs: f64,
    pub reconnects: u32,
    /// The provider connection is being re-established right now.
    pub reconnecting: bool,
    /// The provider refused the stream (the message to show); it was not retried.
    pub failure: Option<String>,
}

impl LocalHlsStream {
    /// The playlist URL for AVPlayer (127.0.0.1 with a random port and path token).
    #[flutter_rust_bridge::frb(sync)]
    pub fn url(&self) -> String {
        self.0.lock().unwrap().url().to_string()
    }

    /// The status now and on every change (instead of Dart polling it). Ends when the local HLS stops (the core
    /// drops its sender) or Dart cancels the stream (the next send fails).
    pub async fn watch_status(&self, sink: StreamSink<LocalHlsStatus>) {
        // The guard is a temporary: the lock is not held across the awaits below.
        let mut rx = self.0.lock().unwrap().watch();
        loop {
            let s = rx.borrow_and_update().clone();
            let info = LocalHlsStatus {
                window_secs: s.window_secs,
                reconnects: s.reconnects,
                reconnecting: s.reconnecting,
                failure: s.refused.map(core::refusal_message),
            };
            if sink.add(info).is_err() || rx.changed().await.is_err() {
                return;
            }
        }
    }

    /// Closes the provider connection and the server, and deletes the segments.
    #[flutter_rust_bridge::frb(sync)]
    pub fn stop(&self) {
        self.0.lock().unwrap().stop();
    }
}
