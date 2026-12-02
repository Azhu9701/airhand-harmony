//! 主控制台读取本机被控端的状态，沿用托盘的操作。

use airhand_link::{Problem, ServerState};
use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter, EventTarget, Manager, State, WebviewWindow};

use crate::host::HostCmd;
use crate::status::{AppStatus, Controller, HostStatus};
use crate::{AppState, CONSOLE, PairingCmd, clipboard};

#[derive(Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
enum LocalHostState {
    Offline,
    Connecting,
    Ready,
}

#[derive(Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct LocalHostStatus {
    state: LocalHostState,
    code: Option<String>,
    pairing_available: bool,
    pairing_locked: bool,
    controllers: Vec<LocalController>,
}

#[derive(Clone, PartialEq, Eq, Serialize)]
struct LocalController {
    id: String,
    name: String,
    safety: Option<String>,
}

struct LocalHostView<'a> {
    state: LocalHostState,
    host: Option<&'a HostStatus>,
}

impl<'a> LocalHostView<'a> {
    fn new(status: &'a AppStatus, enabled: bool) -> Self {
        use LocalHostState::{Connecting, Offline, Ready};
        let host = (enabled && status.service.is_none_or(|service| service.connected))
            .then_some(&status.host);
        let state = match host {
            Some(HostStatus {
                server: ServerState::Connected,
                code: Some(_),
                ..
            }) => Ready,
            Some(HostStatus {
                server: ServerState::Disconnected { .. },
                ..
            }) => Offline,
            Some(_) => Connecting,
            None if enabled
                && status
                    .service
                    .is_some_and(|service| service.running && !service.elsewhere) =>
            {
                Connecting
            }
            None => Offline,
        };
        Self { state, host }
    }

    fn ready_host(&self) -> Option<&'a HostStatus> {
        self.host.filter(|_| self.state == LocalHostState::Ready)
    }

    fn control_code(&self) -> Option<String> {
        self.ready_host()
            .and_then(|host| host.code)
            .map(|code| format!("{code:06}"))
    }

    fn pairing_code(&self) -> Option<&'a str> {
        self.ready_host().and_then(|host| host.pairing.as_deref())
    }

    fn pairing_locked(&self) -> bool {
        self.ready_host().is_some_and(|host| host.pairing_locked)
    }

    fn reveal_pairing_code(&self) -> Option<&'a str> {
        self.ready_host()
            .filter(|host| !host.pairing_locked)
            .and_then(|host| host.pairing.as_deref())
    }

    fn controllers(&self) -> impl Iterator<Item = &'a Controller> {
        self.host
            .into_iter()
            .flat_map(|host| &host.controllers)
            .filter(|controller| controller.safety.is_some())
    }

    fn snapshot(&self) -> LocalHostStatus {
        LocalHostStatus {
            state: self.state,
            code: self.control_code(),
            pairing_available: self.pairing_code().is_some(),
            pairing_locked: self.pairing_locked(),
            controllers: self
                .controllers()
                .map(|controller| LocalController {
                    id: controller.session_id.to_string(),
                    name: controller.peer.name.clone(),
                    safety: controller.safety.clone(),
                })
                .collect(),
        }
    }
}

#[derive(PartialEq, Eq)]
pub(super) struct LocalHostChange {
    snapshot: LocalHostStatus,
    // 托盘更换配对码时也要通知控制台刷新已显示的配对码。事件只发送 snapshot。
    pairing_code: Option<String>,
}

impl From<LocalHostView<'_>> for LocalHostChange {
    fn from(view: LocalHostView<'_>) -> Self {
        Self {
            snapshot: view.snapshot(),
            pairing_code: view.host.and_then(|host| host.pairing.clone()),
        }
    }
}

pub(super) fn emit_change(
    app: &AppHandle,
    status: &AppStatus,
    previous: &mut Option<LocalHostChange>,
) {
    if !status.console {
        *previous = None;
        return;
    }
    let enabled = app
        .state::<AppState>()
        .services
        .lock()
        .unwrap()
        .host
        .is_some();
    let next = LocalHostChange::from(LocalHostView::new(status, enabled));
    if previous.as_ref() != Some(&next) {
        let _ = app.emit_to(
            EventTarget::webview_window(CONSOLE),
            "local-host-changed",
            &next.snapshot,
        );
        *previous = Some(next);
    }
}

fn require_console(window: &WebviewWindow) -> Result<(), Problem> {
    if window.label() == CONSOLE {
        Ok(())
    } else {
        Err(Problem::failed(
            "local host commands require the main console",
        ))
    }
}

#[tauri::command]
pub(super) fn local_host_status(
    window: WebviewWindow,
    state: State<'_, AppState>,
) -> Result<LocalHostStatus, Problem> {
    require_console(&window)?;
    let services = state.services.lock().unwrap();
    Ok(LocalHostView::new(&state.hub.borrow(), services.host.is_some()).snapshot())
}

#[tauri::command]
pub(super) fn local_host_pairing_code(
    window: WebviewWindow,
    state: State<'_, AppState>,
) -> Result<Option<String>, Problem> {
    require_console(&window)?;
    let services = state.services.lock().unwrap();
    Ok(
        LocalHostView::new(&state.hub.borrow(), services.host.is_some())
            .reveal_pairing_code()
            .map(str::to_owned),
    )
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum LocalHostAction {
    CopyCode,
    RenewPairing,
    DisconnectAll,
}

#[tauri::command]
pub(super) fn local_host_action(
    window: WebviewWindow,
    state: State<'_, AppState>,
    action: LocalHostAction,
) -> Result<(), Problem> {
    require_console(&window)?;
    let text = {
        let services = state.services.lock().unwrap();
        let host = services.host.as_ref().ok_or(Problem::HostOffline)?;
        let status = state.hub.borrow();
        let view = LocalHostView::new(&status, true);
        match action {
            LocalHostAction::CopyCode => view.control_code().ok_or(Problem::HostOffline)?,
            LocalHostAction::RenewPairing => {
                view.pairing_code().ok_or(Problem::PairingUnavailable)?;
                host.pairing(PairingCmd::NewCode);
                return Ok(());
            }
            LocalHostAction::DisconnectAll => {
                view.controllers().next().ok_or(Problem::NoSession)?;
                host.send(HostCmd::KickAll);
                return Ok(());
            }
        }
    };
    clipboard::set_text(&text).map_err(Problem::failed)
}

#[cfg(test)]
mod tests {
    use airhand_proto::signal::Peer;
    use serde_json::json;

    use super::*;
    use crate::status::ServiceStatus;

    fn ready_status() -> AppStatus {
        AppStatus {
            host: HostStatus {
                server: ServerState::Connected,
                code: Some(123),
                pairing: Some("654321".into()),
                ..Default::default()
            },
            ..Default::default()
        }
    }

    #[test]
    fn snapshot_contains_only_public_authenticated_details() {
        let mut status = ready_status();
        let peer = Peer {
            name: "Paired phone".into(),
            ip: std::net::Ipv4Addr::LOCALHOST.into(),
        };
        status.host.controllers = vec![
            Controller {
                session_id: 123,
                peer: peer.clone(),
                safety: None,
            },
            Controller {
                session_id: u64::MAX,
                peer,
                safety: Some("123-456".into()),
            },
        ];
        let snapshot = LocalHostView::new(&status, true).snapshot();
        assert_eq!(
            serde_json::to_value(snapshot).unwrap(),
            json!({
                "state": "ready",
                "code": "000123",
                "pairingAvailable": true,
                "pairingLocked": false,
                "controllers": [{ "id": "18446744073709551615", "name": "Paired phone", "safety": "123-456" }],
            })
        );
    }

    #[test]
    fn pairing_rotation_invalidates_an_otherwise_equal_snapshot() {
        let mut status = ready_status();
        let previous = LocalHostChange::from(LocalHostView::new(&status, true));
        status.host.pairing = Some("456789".into());
        let view = LocalHostView::new(&status, true);
        let next = LocalHostChange::from(LocalHostView::new(&status, true));
        assert!(previous.snapshot == next.snapshot);
        assert!(previous != next);
        assert_eq!(view.reveal_pairing_code(), Some("456789"));

        status.host.pairing_locked = true;
        let view = LocalHostView::new(&status, true);
        assert!(view.snapshot().pairing_locked);
        assert!(view.snapshot().pairing_available);
        assert_eq!(view.reveal_pairing_code(), None);
    }

    #[test]
    fn reachable_host_keeps_authenticated_controllers_when_relay_is_offline() {
        let mut status = ready_status();
        status.host.server = ServerState::Disconnected {
            reason: Problem::NotConnected,
        };
        status.host.controllers.push(Controller {
            session_id: 1,
            peer: Peer {
                name: "Paired phone".into(),
                ip: std::net::Ipv4Addr::LOCALHOST.into(),
            },
            safety: Some("123-456".into()),
        });

        let local = LocalHostView::new(&status, true);
        let snapshot = local.snapshot();
        assert!(snapshot.state == LocalHostState::Offline);
        assert_eq!(snapshot.code, None);
        assert!(!snapshot.pairing_available);
        assert_eq!(snapshot.controllers.len(), 1);
        assert_eq!(local.controllers().next().map(|c| c.session_id), Some(1));

        status.service = Some(ServiceStatus {
            connected: true,
            running: true,
            elsewhere: false,
            autostart: true,
        });
        assert_eq!(LocalHostView::new(&status, true).controllers().count(), 1);
        status.service.as_mut().unwrap().connected = false;
        assert_eq!(LocalHostView::new(&status, true).controllers().count(), 0);
    }

    #[test]
    fn unavailable_host_never_exposes_cached_codes() {
        let mut status = ready_status();
        let disabled = LocalHostView::new(&status, false);
        assert!(disabled.state == LocalHostState::Offline);
        assert_eq!(disabled.control_code(), None);

        status.service = Some(ServiceStatus {
            connected: false,
            running: true,
            elsewhere: false,
            autostart: true,
        });
        let starting = LocalHostView::new(&status, true);
        assert!(starting.state == LocalHostState::Connecting);
        assert_eq!(starting.control_code(), None);
        assert_eq!(starting.reveal_pairing_code(), None);

        status.service.as_mut().unwrap().elsewhere = true;
        let elsewhere = LocalHostView::new(&status, true);
        assert!(elsewhere.state == LocalHostState::Offline);
        assert_eq!(elsewhere.control_code(), None);
        assert_eq!(elsewhere.reveal_pairing_code(), None);
    }
}
