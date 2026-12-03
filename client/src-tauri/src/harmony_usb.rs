//! Gestures over the authorized HDC connection for a HarmonyOS development session.

use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use tauri::WebviewWindow;

/// 开发期把控制台的配置指到别处（`config::path` 和开发期单实例名会用；跟控制手机的转正无关）。
pub(super) fn debug_config() -> Option<PathBuf> {
    #[cfg(all(target_os = "macos", debug_assertions))]
    {
        std::env::var_os("AIRHAND_DEV_CONTROLLER")?;
        dev::connection_configured()?;
        let path = PathBuf::from(std::env::var_os("AIRHAND_DEV_HARMONY_CONFIG")?);
        return (path.is_absolute() && path.is_file()).then_some(path);
    }
    #[cfg(not(all(target_os = "macos", debug_assertions)))]
    None
}

/// 开发期（仅 debug 构建）保持原 AIRHAND_DEV_* 被控端配置判断，给 `debug_config` 用。
#[cfg(all(target_os = "macos", debug_assertions))]
mod dev {
    use std::net::SocketAddr;

    pub(super) fn connection_configured() -> Option<()> {
        match (
            std::env::var_os("AIRHAND_DEV_HARMONY_USB"),
            std::env::var_os("AIRHAND_DEV_HARMONY_TCP"),
        ) {
            (Some(value), None) => {
                let key = value.into_string().ok()?;
                (!key.is_empty() && key.bytes().all(|byte| byte.is_ascii_alphanumeric()))
                    .then_some(())
            }
            (None, Some(value)) => {
                let key = value.into_string().ok()?;
                let address: SocketAddr = key.parse().ok()?;
                (address.port() != 0).then_some(())
            }
            _ => None,
        }
    }
}

/// 控制通道状态：`transport` 有值表示可以开控制；`error` 是给前端引导用的机器错误码。
#[derive(Serialize)]
pub(super) struct PhoneStatus {
    transport: Option<&'static str>,
    error: Option<&'static str>,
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
pub(super) async fn harmony_debug_transport() -> PhoneStatus {
    #[cfg(target_os = "macos")]
    {
        return local::status().await;
    }
    #[cfg(not(target_os = "macos"))]
    {
        unsupported()
    }
}

/// 连接指定的无线地址（IP:端口，来自手机「无线调试」界面）；留空就只重新枚举一遍。
#[tauri::command]
pub(super) async fn harmony_debug_connect(endpoint: Option<String>) -> PhoneStatus {
    #[cfg(target_os = "macos")]
    {
        return local::connect(endpoint).await;
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = endpoint;
        unsupported()
    }
}

#[tauri::command]
pub(super) async fn harmony_debug_gesture(
    window: WebviewWindow,
    width: u32,
    height: u32,
    gesture: PhoneGesture,
) -> Result<(), String> {
    #[cfg(target_os = "macos")]
    {
        return local::gesture(window, (width, height), gesture).await;
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (
            window,
            width,
            height,
            gesture.from.x,
            gesture.from.y,
            gesture.to,
            gesture.duration_ms,
        );
        Err("Phone debug control requires macOS".into())
    }
}

#[cfg_attr(target_os = "macos", allow(dead_code))]
fn unsupported() -> PhoneStatus {
    PhoneStatus {
        transport: None,
        error: Some("unsupported"),
    }
}

#[cfg(target_os = "macos")]
mod local {
    use super::{GesturePoint, PhoneGesture, PhoneStatus, WebviewWindow};
    use std::{
        env,
        net::SocketAddr,
        path::{Path, PathBuf},
        process::Stdio,
        sync::Mutex as SyncMutex,
        time::Duration,
    };
    use tokio::{process::Command, sync::Mutex, time::timeout};

    static INPUT: Mutex<()> = Mutex::const_new(());
    /// 自动找到的 hdc 绝对路径：找到一次就记住，下次直接用
    static HDC: SyncMutex<Option<PathBuf>> = SyncMutex::new(None);

    /// hdc 发现顺序：配置里记的路径 → PATH → DevEco Studio 自带 → ~/Library/Huawei 下的 toolchains
    fn discover_hdc() -> Option<PathBuf> {
        if let Some(found) = HDC.lock().ok().and_then(|found| found.clone()) {
            if found.is_file() {
                return Some(found);
            }
        }
        let found = hdc_candidates()
            .into_iter()
            .find(|candidate| candidate.is_file())?;
        if let Ok(mut cache) = HDC.lock() {
            *cache = Some(found.clone());
        }
        let _ = crate::config::save_harmony_hdc_path(&found.to_string_lossy());
        tracing::info!(path = %found.display(), "found the HarmonyOS hdc tool");
        Some(found)
    }

    fn hdc_candidates() -> Vec<PathBuf> {
        let mut candidates = Vec::new();
        if let Some(configured) = crate::config::settings().harmony_hdc_path.clone() {
            candidates.push(PathBuf::from(configured));
        }
        if let Some(path) = env::var_os("PATH") {
            candidates.extend(env::split_paths(&path).map(|dir| dir.join("hdc")));
        }
        let sdk = Path::new("/Applications/DevEco-Studio.app/Contents/sdk");
        if let Ok(entries) = std::fs::read_dir(sdk) {
            for entry in entries.flatten() {
                candidates.push(entry.path().join("openharmony/toolchains/hdc"));
            }
        }
        if let Some(home) = env::var_os("HOME").map(PathBuf::from) {
            let huawei = home.join("Library/Huawei");
            if huawei.is_dir() {
                find_hdc(&huawei, 0, &mut candidates);
            }
        }
        candidates
    }

    /// 递归找 `toolchains/hdc`（深度限制防止目录挂得太深）
    fn find_hdc(dir: &Path, depth: usize, candidates: &mut Vec<PathBuf>) {
        if depth > 6 {
            return;
        }
        let candidate = dir.join("toolchains/hdc");
        if candidate.is_file() {
            candidates.push(candidate);
        }
        let Ok(entries) = std::fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                find_hdc(&path, depth + 1, candidates);
            }
        }
    }

    /// 无线地址必须是 IP:端口，端口不能是 0
    fn parse_endpoint(endpoint: &str) -> Result<SocketAddr, ()> {
        let address: SocketAddr = endpoint.parse().map_err(|_| ())?;
        (address.port() != 0).then_some(address).ok_or(())
    }

    /// 当前控制通道状态（没有就给前端一个引导用的错误码）
    pub(super) async fn status() -> PhoneStatus {
        let Some(hdc) = discover_hdc() else {
            return PhoneStatus {
                transport: None,
                error: Some("hdcUnavailable"),
            };
        };
        let targets = match run(&hdc, &["list", "targets", "-v"]).await {
            Ok(targets) => targets,
            Err(_) => {
                return PhoneStatus {
                    transport: None,
                    error: Some("hdcFailed"),
                };
            }
        };
        let connections = Connection::parse_all(&targets);
        match connections.len() {
            0 => PhoneStatus {
                transport: None,
                error: Some("noTarget"),
            },
            1 => PhoneStatus {
                transport: Some(connections[0].transport()),
                error: None,
            },
            _ => PhoneStatus {
                transport: None,
                error: Some("multipleTargets"),
            },
        }
    }

    /// 连上指定的无线地址（要的话先 `hdc tconn`），然后重新枚举一遍返回最新状态
    pub(super) async fn connect(endpoint: Option<String>) -> PhoneStatus {
        let Some(hdc) = discover_hdc() else {
            return PhoneStatus {
                transport: None,
                error: Some("hdcUnavailable"),
            };
        };
        if let Some(endpoint) = endpoint.as_deref().map(str::trim).filter(|e| !e.is_empty()) {
            match parse_endpoint(endpoint) {
                Ok(address) => {
                    if let Err(error) = run(&hdc, &["tconn", &address.to_string()]).await {
                        tracing::warn!("hdc tconn {endpoint} failed: {error}");
                    }
                }
                Err(_) => {
                    return PhoneStatus {
                        transport: None,
                        error: Some("invalidEndpoint"),
                    };
                }
            }
        }
        status().await
    }

    /// 用当前唯一的连接执行一次手势
    pub(super) async fn gesture(
        window: WebviewWindow,
        size: (u32, u32),
        gesture: PhoneGesture,
    ) -> Result<(), String> {
        let Some(hdc) = discover_hdc() else {
            return Err("No HDC tool found; install DevEco Studio or add hdc to PATH".into());
        };
        let targets = run(&hdc, &["list", "targets", "-v"]).await?;
        let connections = Connection::parse_all(&targets);
        let connection = match connections.as_slice() {
            [only] => only,
            [] => {
                return Err(
                    "No phone is connected over HDC. Connect one and allow debugging.".into(),
                );
            }
            _ => {
                return Err(
                    "More than one phone is connected; disconnect the others and try again".into(),
                );
            }
        };
        Target {
            hdc,
            connection: connection.clone(),
        }
        .gesture(window, size, gesture)
        .await
    }

    #[derive(Clone)]
    struct Connection {
        key: String,
        kind: &'static str,
    }

    impl Connection {
        /// 解析 `hdc list targets -v`，只要 Connected 的行（列：key kind 状态……）
        fn parse_all(targets: &str) -> Vec<Self> {
            let mut connections = Vec::new();
            for line in targets.lines() {
                let mut fields = line.split_whitespace();
                let (Some(key), Some(kind), Some("Connected")) =
                    (fields.next(), fields.next(), fields.next())
                else {
                    continue;
                };
                let kind = match kind {
                    "USB" => "USB",
                    "TCP" => "TCP",
                    _ => continue,
                };
                connections.push(Self {
                    key: key.into(),
                    kind,
                });
            }
            connections
        }

        fn transport(&self) -> &'static str {
            if self.kind == "USB" {
                "usb"
            } else {
                "wireless"
            }
        }
    }

    struct Target {
        hdc: PathBuf,
        connection: Connection,
    }

    impl Target {
        fn transport(&self) -> &'static str {
            self.connection.transport()
        }

        async fn run(&self, args: &[&str]) -> Result<String, String> {
            run(&self.hdc, args).await
        }

        async fn shell(&self, args: &[&str]) -> Result<String, String> {
            let mut command = vec!["-t", self.connection.key.as_str(), "shell"];
            command.extend_from_slice(args);
            self.run(&command).await
        }

        async fn gesture(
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

    async fn run(hdc: &Path, args: &[&str]) -> Result<String, String> {
        let mut command = Command::new(hdc);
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
        fn parses_only_connected_usb_and_tcp_targets() {
            let targets = "TestSerial	USB	Connected
192.0.2.10:10178	TCP	Connected
";
            let parsed = Connection::parse_all(targets);
            assert_eq!(parsed.len(), 2);
            assert_eq!(parsed[0].key, "TestSerial");
            assert_eq!(parsed[0].kind, "USB");
            assert_eq!(parsed[1].key, "192.0.2.10:10178");
            assert_eq!(parsed[1].kind, "TCP");

            // 离线、未知 kind 和空行都不算
            let parsed = Connection::parse_all(
                "192.0.2.10:10178 TCP Offline
OtherPhone USB Connected

UnknownKind Foo Connected",
            );
            assert_eq!(parsed.len(), 1);
            assert_eq!(parsed[0].key, "OtherPhone");

            assert!(Connection::parse_all("").is_empty());
        }

        #[test]
        fn wireless_endpoints_must_have_a_port() {
            let address = super::parse_endpoint("192.0.2.10:10178").unwrap();
            assert_eq!(address.to_string(), "192.0.2.10:10178");
            assert!(super::parse_endpoint("192.0.2.10:0").is_err());
            assert!(super::parse_endpoint("192.0.2.10").is_err());
            assert!(super::parse_endpoint("").is_err());
        }
    }
}
