use crate::Desktop;
use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use tauri::{Emitter, Manager};

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ScreenshotSettings {
    pub enabled: bool,
    pub mode: String,
    pub clipboard_only: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenshotResult {
    pub status: String,
    pub mode: String,
    pub clipboard_only: bool,
    pub saved_path: Option<String>,
}

#[cfg(any(target_os = "macos", test))]
fn screencapture_args(mode: &str, output_path: Option<&std::path::Path>) -> Vec<String> {
    let mut args = Vec::new();
    if mode == "region" {
        args.push("-i".into());
    }
    args.push(output_path.map_or_else(|| "-c".into(), |path| path.to_string_lossy().into_owned()));
    args
}

#[derive(Default)]
pub struct ScreenshotController {
    in_progress: Arc<AtomicBool>,
}

impl ScreenshotController {
    fn try_acquire(&self) -> Result<CaptureGuard> {
        ensure!(
            self.in_progress
                .compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
                .is_ok(),
            "A screenshot capture is already in progress"
        );
        Ok(CaptureGuard(Arc::clone(&self.in_progress)))
    }
}

struct CaptureGuard(Arc<AtomicBool>);

impl Drop for CaptureGuard {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

pub async fn capture_with_settings(
    app: &tauri::AppHandle,
    controller: &ScreenshotController,
    mode: &str,
    clipboard_only: bool,
) -> Result<ScreenshotResult> {
    ensure!(
        matches!(mode, "region" | "fullscreen"),
        "Screenshot mode must be 'region' or 'fullscreen'"
    );
    let _guard = controller.try_acquire()?;
    #[cfg(target_os = "macos")]
    {
        macos::capture(app, mode, clipboard_only).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (app, clipboard_only);
        Err(anyhow::anyhow!(
            "Screenshot capture is only supported on macOS"
        ))
    }
}

pub async fn trigger_configured_capture(app: tauri::AppHandle) {
    let desktop = app.state::<Desktop>();
    let (mode, clipboard_only) = {
        let inner = desktop.inner.lock().await;
        (
            inner.config.screenshot_mode.clone(),
            inner.config.screenshot_clipboard_only,
        )
    };
    match capture_with_settings(&app, &desktop.screenshot, &mode, clipboard_only).await {
        Ok(result) => {
            let _ = app.emit("desktop-screenshot-result", &result);
        }
        Err(error) => {
            let _ = app.emit("desktop-screenshot-error", error.to_string());
        }
    }
}

#[cfg(target_os = "macos")]
pub use macos::{sync_hotkey, unregister_hotkey};
#[cfg(not(target_os = "macos"))]
pub fn sync_hotkey(_app: &tauri::AppHandle, _enabled: bool) {}
#[cfg(not(target_os = "macos"))]
pub fn unregister_hotkey() {}

#[cfg(target_os = "macos")]
mod macos {
    use super::{screencapture_args, trigger_configured_capture, ScreenshotResult};
    use anyhow::{Context, Result};
    use objc2::{
        msg_send,
        runtime::{AnyClass, AnyObject},
    };
    use std::{
        ffi::{c_ulong, c_void},
        path::PathBuf,
        process::Stdio,
        ptr,
        sync::{
            atomic::{AtomicBool, Ordering},
            Mutex, OnceLock,
        },
    };
    use tauri::Manager;
    use tauri_plugin_clipboard_manager::ClipboardExt;

    fn pasteboard_change_count() -> Option<isize> {
        let class = AnyClass::get(c"NSPasteboard")?;
        // This runs on the main thread; the general pasteboard is owned by AppKit.
        let pasteboard: *mut AnyObject = unsafe { msg_send![class, generalPasteboard] };
        if pasteboard.is_null() {
            return None;
        }
        Some(unsafe { msg_send![pasteboard, changeCount] })
    }

    async fn clipboard_change_count(app: &tauri::AppHandle) -> Option<isize> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        app.run_on_main_thread(move || {
            let _ = tx.send(pasteboard_change_count());
        })
        .ok()?;
        rx.await.ok().flatten()
    }

    async fn output_path(app: &tauri::AppHandle) -> Result<PathBuf> {
        let paths = app.path();
        let desktop = paths.desktop_dir().ok();
        let directory = match desktop {
            Some(path)
                if tokio::fs::metadata(&path)
                    .await
                    .is_ok_and(|meta| meta.is_dir()) =>
            {
                path
            }
            _ => paths.home_dir().context("Home folder is unavailable")?,
        };
        let timestamp = chrono::Local::now().format("%Y%m%d-%H%M%S");
        let stem = format!("AgentWechat-Screenshot-{timestamp}");
        for index in 0.. {
            let name = if index == 0 {
                format!("{stem}.png")
            } else {
                format!("{stem}-{index}.png")
            };
            let path = directory.join(name);
            match tokio::fs::symlink_metadata(&path).await {
                Ok(_) => continue,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(path),
                Err(error) => return Err(error).context("Cannot choose a screenshot path"),
            }
        }
        unreachable!()
    }

    pub(super) async fn capture(
        app: &tauri::AppHandle,
        mode: &str,
        clipboard_only: bool,
    ) -> Result<ScreenshotResult> {
        let (path, before_count) = if clipboard_only {
            (None, clipboard_change_count(app).await)
        } else {
            (Some(output_path(app).await?), None)
        };
        let status = tokio::process::Command::new("/usr/sbin/screencapture")
            .args(screencapture_args(mode, path.as_deref()))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .status()
            .await
            .context("Cannot run macOS screenshot capture")?;
        let mut result = ScreenshotResult {
            status: "cancelled".into(),
            mode: mode.into(),
            clipboard_only,
            saved_path: None,
        };
        if !status.success() {
            return Ok(result);
        }
        if let Some(path) = path {
            if !tokio::fs::metadata(&path)
                .await
                .is_ok_and(|meta| meta.is_file())
            {
                return Ok(result);
            }
            result.saved_path = Some(path.display().to_string());
            let app = app.clone();
            let _ = tokio::task::spawn_blocking(move || {
                if let Ok(image) = tauri::image::Image::from_path(&path) {
                    let _ = app.clipboard().write_image(&image);
                }
            })
            .await;
        } else if before_count.is_some() && clipboard_change_count(app).await == before_count {
            return Ok(result);
        }
        result.status = "captured".into();
        Ok(result)
    }

    const K_EVENT_CLASS_KEYBOARD: u32 = u32::from_be_bytes(*b"keyb");
    const K_EVENT_HOT_KEY_PRESSED: u32 = 5;
    const K_EVENT_PARAM_DIRECT_OBJECT: u32 = u32::from_be_bytes(*b"----");
    const TYPE_EVENT_HOT_KEY_ID: u32 = u32::from_be_bytes(*b"hkid");
    const K_VK_ANSI_Z: u32 = 6;
    const CONTROL_KEY: u32 = 0x1000;
    const HOTKEY_SIGNATURE: u32 = u32::from_be_bytes(*b"AWSC");
    const HOTKEY_ID: u32 = 1;
    const EVENT_NOT_HANDLED: i32 = -9874;

    #[repr(C)]
    struct EventTypeSpec {
        event_class: u32,
        event_kind: u32,
    }

    #[repr(C)]
    struct EventHotKeyID {
        signature: u32,
        id: u32,
    }

    #[link(name = "Carbon", kind = "framework")]
    unsafe extern "C" {
        fn GetApplicationEventTarget() -> *mut c_void;
        fn InstallEventHandler(
            target: *mut c_void,
            handler: extern "C" fn(*mut c_void, *mut c_void, *mut c_void) -> i32,
            count: c_ulong,
            events: *const EventTypeSpec,
            user_data: *mut c_void,
            out_ref: *mut *mut c_void,
        ) -> i32;
        fn RegisterEventHotKey(
            code: u32,
            modifiers: u32,
            id: EventHotKeyID,
            target: *mut c_void,
            options: u32,
            out_ref: *mut *mut c_void,
        ) -> i32;
        fn UnregisterEventHotKey(hotkey: *mut c_void) -> i32;
        fn GetEventParameter(
            event: *mut c_void,
            name: u32,
            desired_type: u32,
            actual_type: *mut u32,
            size: c_ulong,
            actual_size: *mut c_ulong,
            data: *mut c_void,
        ) -> i32;
    }

    static HOTKEY_APP: OnceLock<tauri::AppHandle> = OnceLock::new();
    // The Carbon handler and registration are installed and removed only on
    // the main thread (setup/settings dispatch and Tauri's exit event).
    static HOTKEY_REF: Mutex<usize> = Mutex::new(0);
    static HANDLER_INSTALLED: AtomicBool = AtomicBool::new(false);

    extern "C" fn hotkey_callback(
        _next: *mut c_void,
        event: *mut c_void,
        _user_data: *mut c_void,
    ) -> i32 {
        let mut id = EventHotKeyID {
            signature: 0,
            id: 0,
        };
        let status = unsafe {
            GetEventParameter(
                event,
                K_EVENT_PARAM_DIRECT_OBJECT,
                TYPE_EVENT_HOT_KEY_ID,
                ptr::null_mut(),
                size_of::<EventHotKeyID>() as c_ulong,
                ptr::null_mut(),
                (&mut id as *mut EventHotKeyID).cast(),
            )
        };
        if status != 0 || id.signature != HOTKEY_SIGNATURE || id.id != HOTKEY_ID {
            return EVENT_NOT_HANDLED;
        }
        if let Some(app) = HOTKEY_APP.get().cloned() {
            tauri::async_runtime::spawn(trigger_configured_capture(app));
        }
        0
    }

    pub fn sync_hotkey(app: &tauri::AppHandle, enabled: bool) {
        let handle = app.clone();
        let _ = app.run_on_main_thread(move || {
            if !enabled {
                unregister_hotkey();
                return;
            }
            let Ok(mut hotkey) = HOTKEY_REF.lock() else {
                return;
            };
            if *hotkey != 0 {
                return;
            }
            let _ = HOTKEY_APP.set(handle);
            let target = unsafe { GetApplicationEventTarget() };
            if !HANDLER_INSTALLED.load(Ordering::Relaxed) {
                let event = EventTypeSpec {
                    event_class: K_EVENT_CLASS_KEYBOARD,
                    event_kind: K_EVENT_HOT_KEY_PRESSED,
                };
                let status = unsafe {
                    InstallEventHandler(
                        target,
                        hotkey_callback,
                        1,
                        &event,
                        ptr::null_mut(),
                        ptr::null_mut(),
                    )
                };
                if status != 0 {
                    return;
                }
                HANDLER_INSTALLED.store(true, Ordering::Relaxed);
            }
            let mut registration = ptr::null_mut();
            let id = EventHotKeyID {
                signature: HOTKEY_SIGNATURE,
                id: HOTKEY_ID,
            };
            let status = unsafe {
                RegisterEventHotKey(K_VK_ANSI_Z, CONTROL_KEY, id, target, 0, &mut registration)
            };
            if status == 0 {
                *hotkey = registration as usize;
            }
        });
    }

    pub fn unregister_hotkey() {
        if let Ok(mut hotkey) = HOTKEY_REF.lock() {
            if *hotkey != 0 && unsafe { UnregisterEventHotKey(*hotkey as *mut c_void) } == 0 {
                *hotkey = 0;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    #[test]
    fn builds_all_screencapture_argument_combinations() {
        let path = Path::new("Screenshot.png");
        assert_eq!(screencapture_args("region", None), ["-i", "-c"]);
        assert_eq!(screencapture_args("fullscreen", None), ["-c"]);
        assert_eq!(
            screencapture_args("region", Some(path)),
            ["-i", "Screenshot.png"]
        );
        assert_eq!(
            screencapture_args("fullscreen", Some(path)),
            ["Screenshot.png"]
        );
    }

    #[test]
    fn capture_guard_prevents_reentry_and_releases_on_drop() {
        let controller = ScreenshotController::default();
        let guard = controller.try_acquire().unwrap();
        assert!(controller.try_acquire().is_err());
        drop(guard);
        assert!(controller.try_acquire().is_ok());
    }
}
