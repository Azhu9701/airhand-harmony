//! 鸿蒙端（`harmony/entry/src/main/ets` + `cpp`）和移动核心之间的 JSON 契约。
//!
//! 新版核心给 `Cmd` / `ConnectOptions` / `Command` 都加了 `deny_unknown_fields`，缺字段、多字段、
//! 拼错大小写都会被拒，而且 `mode` 是必填的。所以把鸿蒙端**实际发出去的那些字符串**原样拿进来解析一遍，
//! 比读协议文档可靠：这里红了，说明真机上也连不上。
//!
//! 事件方向只有 `Serialize`，所以反过来检查字段名和形状（界面按这些名字取值）。

use airhand_link::Problem;
use airhand_link::controller::{Command, SessionEvent};
use airhand_mobile::ctl::Cmd;
use airhand_mobile::host::{HostConfig, Op};
use airhand_proto::session::{Codec, DisplayInfo, DisplayStream};
use serde_json::json;

fn accepted(json: &str) -> Cmd {
    match serde_json::from_str::<Cmd>(json) {
        Ok(cmd) => cmd,
        Err(e) => panic!("鸿蒙端发的命令被核心拒绝: {e}\n{json}"),
    }
}

fn event(value: SessionEvent) -> serde_json::Value {
    serde_json::to_value(value).expect("会话事件要能序列化成 JSON")
}

fn display(index: u8) -> DisplayInfo {
    DisplayInfo {
        index,
        name: format!("显示器 {index}"),
        x: 0,
        y: 0,
        width: 1920,
        height: 1080,
        primary: index == 0,
    }
}

// ── 命令：鸿蒙端发出去的原文 ──────────────────────────────────────────────

#[test]
fn connect_carries_a_session_mode() {
    // `Index.ets` 的 connect()：mode 缺了会被直接拒绝，不许退回桌面控制。
    accepted(
        r#"{"cmd":"connect","code":"123456","resume":null,"hostKey":null,"pairing":null,
            "mode":{"kind":"desktop"},"failures":0,"audio":true,
            "settings":{"fps":30,"bitrateKbps":4000,"maxShort":1080,"adaptive":true,
                        "codec":"h264","drawCursor":true}}"#,
    );
}

#[test]
fn connect_without_mode_is_rejected() {
    // 这是 P0 修之前的形状：留着当负控，证明那个修复不是可选的。
    let old = r#"{"cmd":"connect","code":"123456","resume":null,"hostKey":null,"pairing":null,
                  "audio":true,"settings":{"fps":30,"bitrateKbps":4000,"maxShort":1080,
                  "adaptive":true,"codec":"h264","drawCursor":true}}"#;
    assert!(serde_json::from_str::<Cmd>(old).is_err());
}

#[test]
fn display_switch_uses_view_with_a_short_side_limit() {
    // `changeDisplay()`：新版没有 `display` 命令。
    accepted(r#"{"cmd":"view","sid":1,"streams":[{"display":1,"maxShort":0}]}"#);
    // 负控：旧命令已经不存在了。
    assert!(serde_json::from_str::<Cmd>(r#"{"cmd":"display","sid":1,"index":1}"#).is_err());
}

#[test]
fn view_ready_echoes_the_full_mapping() {
    // `confirmView()`：被控端在收到它之前不发新代次的画面。
    accepted(r#"{"cmd":"viewReady","sid":1,"shown":[{"display":0,"generation":0}]}"#);
}

#[test]
fn session_commands_match_the_core() {
    for json in [
        r#"{"cmd":"settings","sid":1,"settings":{"fps":60,"bitrateKbps":6500,"maxShort":1080,"adaptive":true,"codec":"h264","drawCursor":false}}"#,
        r#"{"cmd":"audio","sid":1,"enabled":true}"#,
        r#"{"cmd":"keyframe","sid":1}"#,
        r#"{"cmd":"clipboard","sid":1,"text":"hello"}"#,
        r#"{"cmd":"disconnect","sid":1}"#,
        // 注意 `wheel` 的 `dx` 和 `dy` 都是必填的（`i16`，没有默认值）：只发 `dy` 会被整条命令拒掉，
        // 界面上表现为"滚轮没反应"。鸿蒙端两处发滚轮的地方都带了 `dx`。
        r#"{"cmd":"input","sid":1,"events":[{"type":"mouseMove","x":0.5,"y":0.5},{"type":"wheel","dx":-120,"dy":120},{"type":"touch","id":1,"phase":"down","x":0.2,"y":0.2},{"type":"releaseAll"}]}"#,
    ] {
        accepted(json);
    }
}

/// 鸿蒙端默认请求 RIV，并声明自己只解无损桌面（`rivVideoMask: 0`）：被控端就只发变化的
/// 桌面区域，不用视频层，本机也就不需要 HEVC/AV1 解码器。
#[test]
fn riv_settings_ask_for_lossless_only() {
    let json = r#"{"cmd":"settings","sid":1,"settings":{"fps":60,"bitrateKbps":6500,"maxShort":1080,"adaptive":true,"codec":"riv","drawCursor":false,"rivVideoMask":0}}"#;
    match accepted(json) {
        Cmd::Session(Command::Settings { settings, .. }) => {
            assert_eq!(settings.codec, Codec::Riv);
            assert_eq!(settings.riv_video_mask, 0, "空集：只要无损桌面");
        }
        _ => panic!("settings 命令没有解析成 Command::Settings"),
    }
}

/// 设备列表的在线状态：`watchDevices` 要带每台设备上次连接拿到的重连凭证（16 字节），
/// 回执是 `{"type":"devicePresence","generation":N,"online":[码],"offline":[码]}`。
#[test]
fn presence_subscription_matches_the_core() {
    accepted(
        r#"{"cmd":"watchDevices","generation":3,"devices":[{"code":123456,"resume":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16]}]}"#,
    );
    // 没有重连凭证的设备问不出状态：核心要求 16 字节，`null` 会被拒（界面就别发）
    assert!(
        serde_json::from_str::<Cmd>(
            r#"{"cmd":"watchDevices","generation":3,"devices":[{"code":123456,"resume":null}]}"#
        )
        .is_err()
    );
}

// ── 事件：界面按这些字段名取值 ─────────────────────────────────────────────

#[test]
fn displays_event_reports_display_and_generation() {
    let v = event(SessionEvent::Displays {
        displays: vec![display(0), display(1)],
        shown: vec![DisplayStream {
            display: 1,
            generation: 7,
        }],
    });
    assert_eq!(v["type"], "displays");
    assert_eq!(v["shown"], json!([{"display": 1, "generation": 7}]));
    assert_eq!(v["displays"][1]["index"], 1);
    // 旧字段已经不在事件里了：界面不能再去读 `current`。
    assert!(v.get("current").is_none());
}

#[test]
fn closed_event_carries_the_recovery_decision() {
    let v = event(SessionEvent::closed(Problem::SessionEnded));
    assert_eq!(v["type"], "closed");
    assert!(v["recovery"]["action"].is_string(), "{v}");
    // 旧字段 `retry` 已经没了。
    assert!(v.get("retry").is_none());
}

// ── 被控端（手机共享屏）：`HostShare.ets` 发出去的原文 ────────────────────────

fn host_config() -> serde_json::Value {
    // `HostShare.ets` 的 listen()：新版是 `relays` 列表，每项带自己的 token / 身份 / 配对。
    json!({
        "relays": [{
            "server": "relay.example.com:4433",
            "token": "aabbccdd",
            "lanPort": null,
            "fingerprint": "",
            "trust": null,
            "identity": null,
            "reclaim": null,
            "pairing": null
        }],
        "name": "Airhand 鸿蒙手机",
        "os": "HarmonyOS",
        "version": "1.0.0",
        "displays": [{"index": 0, "name": "手机屏幕", "x": 0, "y": 0, "width": 1080, "height": 2400, "primary": true}],
        "codecs": ["h264"],
        "input": false,
        "viewOnly": true,
        "touch": false,
        "actions": [],
        "confirmScreenShare": true
    })
}

#[test]
fn host_config_is_accepted_and_asks_for_confirmation() {
    let cfg: HostConfig =
        serde_json::from_value(host_config()).expect("鸿蒙端发的 HostConfig 被核心拒绝");
    assert!(cfg.confirm_screen_share);
    assert!(cfg.view_only);
    assert_eq!(cfg.relays.len(), 1);
    assert_eq!(cfg.relays[0].token, "aabbccdd");
}

#[test]
fn old_host_config_shape_is_rejected() {
    // 这也是 P0 修之前的形状（顶层 server/fingerprint/confirmScreenShare）：
    // `ah_host_start` 会失败，界面提示"无法获取本机控制码"。
    let old = json!({
        "server": "relay.example.com:4433",
        "fingerprint": "",
        "name": "Airhand 鸿蒙手机",
        "os": "HarmonyOS",
        "version": "1.0.0",
        "displays": [],
        "codecs": ["h264"],
        "input": false,
        "confirmScreenShare": true
    });
    assert!(serde_json::from_value::<HostConfig>(old).is_err());
}

#[test]
fn host_ops_match_the_core() {
    for json in [
        r#"{"op":"displays","displays":[{"index":0,"name":"手机屏幕","x":0,"y":0,"width":1080,"height":2400,"primary":true}]}"#,
        r#"{"op":"newPairingCode","server":"relay.example.com:4433","token":"aabbccdd"}"#,
        r#"{"op":"screenShareDecision","server":"relay.example.com:4433","token":"aabbccdd","sessionId":"7","allow":true}"#,
        r#"{"op":"screenShareDecision","server":"relay.example.com:4433","token":"aabbccdd","sessionId":"7","allow":false}"#,
    ] {
        match serde_json::from_str::<Op>(json) {
            Ok(_) => {}
            Err(e) => panic!("鸿蒙端发的被控端操作被核心拒绝: {e}\n{json}"),
        }
    }
    // 新版每个操作都要指明是哪一台（server + token）；旧的一条都不带，必须被拒。
    assert!(serde_json::from_str::<Op>(r#"{"op":"newPairingCode"}"#).is_err());
}
