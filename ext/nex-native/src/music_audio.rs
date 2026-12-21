//! The music player's native side on macOS (`swift/NexMusicPlayer.swift`):
//! an AVPlayer over an AVURLAsset opened with precise duration and timing
//! (`AVURLAssetPreferPreciseDurationAndTimingKey`), so seeking FLAC files
//! lands on the requested time. (nsh's `AudioPlayer` builds its AVPlayer from
//! a bare URL, where AVFoundation estimates FLAC timing and seeks land
//! seconds off while the reported position stays at the target.)
//!
//! The Swift player reports events as JSON through a C callback; they are
//! forwarded to JS listeners on the engine thread. Elsewhere the player is
//! unavailable and every command is a no-op.

/// Whether the app's own music audio player exists here.
pub fn available() -> bool {
    cfg!(target_os = "macos")
}

#[cfg(target_os = "macos")]
mod platform {
    use std::ffi::{CStr, CString, c_char};
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::sync::{Mutex, OnceLock};

    use futures_channel::mpsc::{UnboundedReceiver, UnboundedSender, unbounded};
    use nsh_core::JsonValue;

    unsafe extern "C" {
        fn nex_music_player_set_event_callback(cb: Option<extern "C" fn(*const c_char)>);
        fn nex_music_player_open(path: *const c_char, volume: f64);
        fn nex_music_player_play();
        fn nex_music_player_pause();
        fn nex_music_player_seek(seconds: f64);
        fn nex_music_player_set_volume(volume: f64);
        fn nex_music_player_close();
    }

    struct Listener {
        id: u64,
        sender: UnboundedSender<JsonValue>,
    }

    fn listeners() -> &'static Mutex<Vec<Listener>> {
        static LISTENERS: OnceLock<Mutex<Vec<Listener>>> = OnceLock::new();
        LISTENERS.get_or_init(|| Mutex::new(Vec::new()))
    }

    /// Called from Swift (the main thread): hands the event to every listener.
    extern "C" fn on_event(json: *const c_char) {
        if json.is_null() {
            return;
        }
        let text = unsafe { CStr::from_ptr(json) }.to_string_lossy();
        let Ok(event) = serde_json::from_str::<JsonValue>(&text) else { return };
        let mut list = listeners().lock().unwrap_or_else(|e| e.into_inner());
        list.retain(|l| l.sender.unbounded_send(event.clone()).is_ok());
    }

    /// Starts receiving the player's events, after installing the callback.
    pub fn subscribe() -> (u64, UnboundedReceiver<JsonValue>) {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        static REGISTERED: OnceLock<()> = OnceLock::new();
        REGISTERED.get_or_init(|| unsafe { nex_music_player_set_event_callback(Some(on_event)) });
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let (sender, receiver) = unbounded();
        listeners()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(Listener { id, sender });
        (id, receiver)
    }

    pub fn unsubscribe(id: u64) {
        listeners()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|l| l.id != id);
    }

    pub fn open(path: &str, volume: f64) {
        let Ok(c_path) = CString::new(path) else { return };
        unsafe { nex_music_player_open(c_path.as_ptr(), volume) }
    }

    pub fn play() {
        unsafe { nex_music_player_play() }
    }

    pub fn pause() {
        unsafe { nex_music_player_pause() }
    }

    pub fn seek(seconds: f64) {
        unsafe { nex_music_player_seek(seconds) }
    }

    pub fn set_volume(volume: f64) {
        unsafe { nex_music_player_set_volume(volume) }
    }

    pub fn close() {
        unsafe { nex_music_player_close() }
    }
}

#[cfg(not(target_os = "macos"))]
mod platform {
    use futures_channel::mpsc::{UnboundedReceiver, unbounded};
    use nsh_core::JsonValue;

    pub fn subscribe() -> (u64, UnboundedReceiver<JsonValue>) {
        (0, unbounded().1)
    }

    pub fn unsubscribe(_id: u64) {}
    pub fn open(_path: &str, _volume: f64) {}
    pub fn play() {}
    pub fn pause() {}
    pub fn seek(_seconds: f64) {}
    pub fn set_volume(_volume: f64) {}
    pub fn close() {}
}

pub use platform::*;
