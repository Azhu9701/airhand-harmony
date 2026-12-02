//! Gestures over the authorized HDC connection for a HarmonyOS development session.

use serde::Deserialize;
use std::path::PathBuf;
use tauri::WebviewWindow;

pub(super) fn debug_config() -> Option<PathBuf> {
    #[cfg(all(target_os = "macos", debug_assertions))]
    {
        std::env::var_os("AIRHAND_DEV_CONTROLLER")?;
        local::Connection::configured()?;
        let path = PathBuf::from(std::env::var_os("AIRHAND_DEV_HARMONY_CONFIG")?);
        return (path.is_absolute() && path.is_file()).then_some(path);
    }
    #[cfg(not(all(target_os = "macos", debug_assertions)))]
    None
}

#[derive(Deserialize)]
pub(super) struct GesturePoint {
    x: f64,
    y: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct PhoneGesture {
    from: GesturePoint,
    to: Option<GesturePoint>,
    duration_ms: u32,
}

#[tauri::command]
pub(super) fn harmony_debug_transport(code: &str) -> Option<&'static str> {
    #[cfg(all(target_os = "macos", debug_assertions))]
    {
        return local::Target::for_code(code).map(|target| target.transport());
    }
    #[cfg(not(all(target_os = "macos", debug_assertions)))]
    {
        let _ = code;
        None
    }
}

#[tauri::command]
pub(super) async fn harmony_debug_gesture(
    window: WebviewWindow,
    code: String,
    width: u32,
    height: u32,
    gesture: PhoneGesture,
) -> Result<(), String> {
    #[cfg(all(target_os = "macos", debug_assertions))]
    {
        let target = local::Target::for_code(&code).ok_or("Phone debug control is unavailable")?;
        return target.gesture(window, (width, height), gesture).await;
    }
    #[cfg(not(all(target_os = "macos", debug_assertions)))]
    {
        let _ = (
            window,
            code,
            width,
            height,
            gesture.from.x,
            gesture.from.y,
            gesture.to,
            gesture.duration_ms,
        );
        Err("Phone debug control requires the macOS debug build".into())
    }
}

#[cfg(all(target_os = "macos", debug_assertions))]
mod local {
    use super::{GesturePoint, PhoneGesture, WebviewWindow};
    use std::{env, net::SocketAddr, path::PathBuf, process::Stdio, time::Duration};
    use tokio::{process::Command, sync::Mutex, time::timeout};

    static INPUT: Mutex<()> = Mutex::const_new(());

    pub(super) struct Connection {
        key: String,
        kind: &'static str,
    }

    impl Connection {
        pub(super) fn configured() -> Option<Self> {
            match (
                env::var_os("AIRHAND_DEV_HARMONY_USB"),
                env::var_os("AIRHAND_DEV_HARMONY_TCP"),
            ) {
                (Some(value), None) => {
                    let key = value.into_string().ok()?;
                    (!key.is_empty() && key.bytes().all(|byte| byte.is_ascii_alphanumeric()))
                        .then_some(Self { key, kind: "USB" })
                }
                (None, Some(value)) => {
                    let key = value.into_string().ok()?;
                    let address: SocketAddr = key.parse().ok()?;
                    (address.port() != 0).then_some(Self { key, kind: "TCP" })
                }
                _ => None,
            }
        }

        fn is_connected(&self, targets: &str) -> bool {
            targets.lines().any(|line| {
                let mut fields = line.split_whitespace();
                fields.next() == Some(self.key.as_str())
                    && fields.next() == Some(self.kind)
                    && fields.next() == Some("Connected")
            })
        }
    }

    pub(super) struct Target {
        hdc: PathBuf,
        connection: Connection,
    }

    impl Target {
        pub(super) fn for_code(code: &str) -> Option<Self> {
            env::var_os("AIRHAND_DEV_CONTROLLER")?;
            let code = code.replace(' ', "");
            let configured = env::var("AIRHAND_DEV_HARMONY_CODE").ok()?;
            let connection = Connection::configured()?;
            let hdc = PathBuf::from(env::var_os("AIRHAND_DEV_HARMONY_HDC")?);
            if code.len() != 6
                || !code.bytes().all(|n| n.is_ascii_digit())
                || code != configured
                || !hdc.is_absolute()
                || !hdc.is_file()
            {
                return None;
            }
            Some(Self { hdc, connection })
        }

        pub(super) fn transport(&self) -> &'static str {
            if self.connection.kind == "USB" {
                "usb"
            } else {
                "wireless"
            }
        }

        async fn run(&self, args: &[&str]) -> Result<String, String> {
            let mut command = Command::new(&self.hdc);
            command.args(args).stdin(Stdio::null()).kill_on_drop(true);
            let output = timeout(Duration::from_secs(3), command.output())
                .await
                .map_err(|_| "HDC request timed out")?
                .map_err(|_| "Could not start HDC")?;
            let text = String::from_utf8_lossy(&output.stdout);
            if !output.status.success() || text.lines().any(|line| line.starts_with("[Fail]")) {
                return Err("HDC request failed".into());
            }
            Ok(text.into_owned())
        }

        async fn shell(&self, args: &[&str]) -> Result<String, String> {
            let mut command = vec!["-t", self.connection.key.as_str(), "shell"];
            command.extend_from_slice(args);
            self.run(&command).await
        }

        pub(super) async fn gesture(
            &self,
            window: WebviewWindow,
            size: (u32, u32),
            gesture: PhoneGesture,
        ) -> Result<(), String> {
            let _input = INPUT
                .try_lock()
                .map_err(|_| "A phone gesture is still running")?;
            if !(1..=8192).contains(&size.0) || !(1..=8192).contains(&size.1) {
                return Err("Invalid phone screen dimensions".into());
            }
            check_focus(&window)?;
            let from = pixel(gesture.from, size)?;
            let to = gesture.to.map(|p| pixel(p, size)).transpose()?;
            let targets = self.run(&["list", "targets", "-v"]).await?;
            if !self.connection.is_connected(&targets) {
                return Err("The configured HDC target is offline. Check the phone’s debugging authorization.".into());
            }
            let display = self
                .shell(&["hidumper", "-s", "DisplayManagerService", "-a", "-a"])
                .await?;
            if display_size(&display) != Some(size) {
                return Err("Phone screen size changed; start a new share".into());
            }
            check_focus(&window)?;
            let (x, y) = (from.0.to_string(), from.1.to_string());
            let result = if let Some((end_x, end_y)) = to {
                let distance = f64::hypot(
                    f64::from(end_x) - f64::from(from.0),
                    f64::from(end_y) - f64::from(from.1),
                );
                let duration = f64::from(gesture.duration_ms.clamp(140, 800));
                let speed = ((distance * 1000.0 / duration).round() as u32)
                    .clamp(600, 12000)
                    .to_string();
                self.shell(&[
                    "uitest",
                    "uiInput",
                    "swipe",
                    &x,
                    &y,
                    &end_x.to_string(),
                    &end_y.to_string(),
                    &speed,
                ])
                .await?
            } else {
                self.shell(&["uitest", "uiInput", "click", &x, &y]).await?
            };
            if !result.lines().any(|line| line.trim() == "No Error") {
                return Err("Phone rejected the debug gesture".into());
            }
            tracing::info!(
                transport = self.transport(),
                swipe = to.is_some(),
                "sent a debug phone gesture"
            );
            Ok(())
        }
    }

    fn check_focus(window: &WebviewWindow) -> Result<(), String> {
        if window.label() != "main" || !window.is_focused().unwrap_or(false) {
            return Err("Focus the Airhand console before using phone debug control".into());
        }
        Ok(())
    }

    fn pixel(point: GesturePoint, size: (u32, u32)) -> Result<(u32, u32), String> {
        if !(0.0..=1.0).contains(&point.x) || !(0.0..=1.0).contains(&point.y) {
            return Err("The gesture must stay inside the phone image".into());
        }
        Ok((
            (point.x * f64::from(size.0 - 1)).round() as u32,
            (point.y * f64::from(size.1 - 1)).round() as u32,
        ))
    }

    fn display_size(dump: &str) -> Option<(u32, u32)> {
        let (_, display) = dump.split_once("[DISPLAY INFO]")?;
        let mut lines = display
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty());
        let width = lines.next()?.strip_prefix("Width:")?.trim().parse().ok()?;
        let height = lines.next()?.strip_prefix("Height:")?.trim().parse().ok()?;
        Some((width, height))
    }

    #[cfg(test)]
    mod tests {
        use super::Connection;

        #[test]
        fn connects_only_to_the_configured_debug_transport() {
            let wireless = Connection {
                key: "192.0.2.10:10178".into(),
                kind: "TCP",
            };
            let usb = Connection {
                key: "TestSerial".into(),
                kind: "USB",
            };
            let targets = "TestSerial	USB	Connected
192.0.2.10:10178	TCP	Connected
";

            assert!(wireless.is_connected(targets));
            assert!(usb.is_connected(targets));
            assert!(!wireless.is_connected(
                "192.0.2.10:10178 TCP Offline
OtherPhone USB Connected"
            ));
            assert!(!wireless.is_connected("192.0.2.10:10178 USB Connected"));
            assert!(!wireless.is_connected("192.0.2.10:10179 TCP Connected"));
            assert!(!usb.is_connected("TestSerial TCP Connected"));
        }
    }
}
