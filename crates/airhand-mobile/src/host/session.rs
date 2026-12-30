//! 被控端的单个远控会话：手机的 [`Platform`]（对应桌面版的 `desktop/host/src/runtime/session.rs`）。
//!
//! 协议层的事（Pong、失联检测、踢人时发 Bye、画质设置的校验）和桌面版一样在 [`airhand_link::host::serve`]。
//! 让不让这个控制端进来和桌面版一样看对应中转的配对：配对过的直接连上，控制端确认了握手之后
//! Kotlin 提醒手机前的人有人连上来了（[`Platform::confirmed`]）。
//!
//! 采集、编码、注入输入都在 Kotlin 那边：画面、声音由 [`Shared`] 的分发器交给会话，控制端的输入和剪贴板变成给 Kotlin 的事件，
//! 显示器、编码器、权限这些变化经广播发给所有会话。

use std::sync::Arc;
use std::time::Duration;

use airhand_link::host::{
    Acks, Admitted, Encoded, Outbox, Platform, Request, SendError, Senders, Start, serve,
};
use airhand_proto::SessionLane;
use airhand_proto::handshake::{DeviceAction, SessionMode};
use airhand_proto::session::{
    ByeReason, DeviceActionStatus, HostHello, HostMsg, InputEvent, Notice, QualitySettings,
    SystemAction,
};
use anyhow::{Result, bail};
use bytes::Bytes;
use serde_json::json;
use tokio::sync::{broadcast, mpsc, watch};
use tokio::time::Instant;
use tracing::warn;

use super::{Shared, audio, registration::Session, video};
use airhand_link::host::Incoming;

/// 等本机用户确认共享的最长时间。超过了就结束会话：一直挂着一个"等确认"的会话，
/// 控制端会一直看到等待提示，而本机用户可能已经不在这个页面上了。
pub(super) const SCREEN_SHARE_TIMEOUT: Duration = Duration::from_secs(60);

/// 等确认期间发给这个会话的提示。控制端按这个英文串显示"等对方在鸿蒙设备上确认"
/// （`harmony/entry/src/main/ets/pages/Index.ets` 的 `updateNotice`）。
const WAITING_FOR_CONFIRM: &str = "Waiting for screen sharing confirmation on the HarmonyOS device";

pub(super) async fn run(inc: Incoming, local: Arc<Session>) -> Result<()> {
    let ip = inc.peer.ip;
    serve(
        inc,
        &*local.relay,
        video::QUEUE,
        audio::QUEUE,
        |admitted, action| {
            local.admitted(ip, admitted, None);
            std::future::ready(device_action(&local, action))
        },
        |admitted, senders| {
            // 控制端确认了握手才在列表里显示它、提醒本机用户（Platform::confirmed）
            let view_only = admitted.mode == airhand_proto::handshake::SessionMode::ViewOnly;
            let mut phone = Phone::new(local.clone(), senders, view_only);
            phone.publish = Some((ip, admitted.clone()));
            phone
        },
    )
    .await
}

/// 只提交 Android 无障碍服务已经声明可用的操作。手机不能直接重启、关机。
fn device_action(local: &Session, action: DeviceAction) -> DeviceActionStatus {
    use airhand_proto::session::Platform;
    let action = match action {
        DeviceAction::LockScreen => SystemAction::LockScreen,
        DeviceAction::PowerMenu => SystemAction::PowerMenu,
        DeviceAction::Restart | DeviceAction::Shutdown => return DeviceActionStatus::Unavailable,
    };
    let shared = &local.relay.shared;
    let info = shared.info.lock().unwrap();
    if *shared.view_only.borrow()
        || info.platform != Platform::Android
        || !info.input
        || !info.actions.contains(&action)
    {
        return DeviceActionStatus::Unavailable;
    }
    drop(info);
    let event = json!({ "type": "input", "events": [InputEvent::System { action }] });
    if local.event(event) {
        DeviceActionStatus::Accepted
    } else {
        DeviceActionStatus::Failed
    }
}

/// 手机上的一个会话
struct Phone {
    local: Arc<Session>,
    files: Option<airhand_link::files::Files>,
    view_only: bool,
    out: Outbox,
    video: mpsc::Sender<Bytes>,
    audio: mpsc::Sender<Bytes>,
    /// 发给所有会话的消息：会话开始时订阅（Hello 里带着那时的状态，之后的变化从这里来）
    broadcasts: Option<broadcast::Receiver<Encoded>>,
    /// 控制端确认了握手时在列表里显示的（[`Platform::confirmed`]）
    publish: Option<(std::net::IpAddr, Admitted)>,
    /// 等本机用户确认共享：回答 `Some(true)` 才开始发画面，`Some(false)` 结束会话
    decision: Option<watch::Receiver<Option<bool>>>,
    /// 等确认的期限（见 [`SCREEN_SHARE_TIMEOUT`]）
    deadline: Option<Instant>,
    /// 确认之前不注册画面和声音，开始时的画质和要不要声音先留在这里
    pending: Option<(QualitySettings, bool)>,
}

impl Phone {
    fn new(local: Arc<Session>, senders: Senders, view_only: bool) -> Self {
        Self {
            local,
            files: senders.files,
            view_only,
            out: senders.out,
            // 手机只有一块屏幕：只有第 0 路画面
            video: senders
                .video
                .into_iter()
                .next()
                .expect("at least one video stream"),
            audio: senders.audio,
            broadcasts: None,
            publish: None,
            decision: None,
            deadline: None,
            pending: None,
        }
    }

    /// 本机用户同意了（或者本来就不需要确认）：按会话开始时要的画质注册画面、按需订阅声音。
    fn begin_media(&mut self) {
        let Some((settings, audio)) = self.pending.take() else {
            return;
        };
        let id = self.local.id;
        let video = self.video.clone();
        let audio_tx = self.audio.clone();
        let out = self.out.clone();
        self.local.while_active(|sh| {
            sh.video.set_settings(id, &video, settings);
            if audio {
                sh.audio.subscribe(id, audio_tx, out);
            }
        });
    }
}

/// 会话随时可能在某个 await 处被取消（断网、更换控制码、停止共享）：清理工作放在 Drop 里
impl Drop for Phone {
    fn drop(&mut self) {
        // 观看者没有按下任何键，退出时也不能打断别的会话的手势。
        if !self.view_only {
            self.local
                .event(json!({ "type": "input", "events": [InputEvent::ReleaseAll] }));
        }
        self.local.finish();
    }
}

/// 这个会话的画面确认交给画面分发（读任务里调用）
struct VideoAcks {
    shared: Arc<Shared>,
    id: u64,
}

/// 手机只有一块屏幕，只发第 0 路画面：别的路的不管
impl Acks for VideoAcks {
    fn ack(&self, stream: u8, seq: u32, arrived: u64) {
        if stream == 0 {
            self.shared.video.ack(self.id, seq, Some(arrived));
        }
    }

    /// 画面换了路（中转 ⇄ 直连）：这个会话的码率控制从头量时延；直连断了的话从关键帧重新加入
    fn path_changed(&self, lost: bool) {
        self.shared.video.path_changed(self.id, lost);
    }

    /// 控制端等不到帧了（帧流）：MediaCodec 不能控制长期参考帧，这个会话从关键帧重新加入（同一处报告第二次才这样做）
    fn lost(&self, stream: u8, decoded: u32) -> bool {
        stream == 0 && self.shared.video.lost(self.id, decoded)
    }

    /// 该观看者的帧流停顿报告交给自己的码率控制。
    fn feedback(&self, stream: u8, fb: airhand_proto::session::VideoReport) {
        if stream == 0 {
            self.shared.video.feedback(self.id, fb);
        }
    }
}

/// 会话等到的、平台自己的事
enum PhoneEvent {
    /// 中转的广播（显示器、编码器、提示、剪贴板……）
    Broadcast(Result<Encoded, broadcast::error::RecvError>),
    /// 本机用户没同意共享，或者一直没人回答（[`SCREEN_SHARE_TIMEOUT`]）：发 Bye 正常结束
    Declined,
}

impl Platform for Phone {
    type Event = PhoneEvent;

    fn acks(&self) -> Arc<dyn Acks> {
        Arc::new(VideoAcks {
            shared: self.local.relay.shared.clone(),
            id: self.local.id,
        })
    }

    /// 控制端确认了握手：这时才在列表里显示它（Kotlin 随之提醒本机用户）。会话这时已经开始了（看得到画面）
    fn confirmed(&mut self) {
        if let Some((ip, admitted)) = self.publish.take() {
            self.local.admitted(ip, &admitted, self.files.take());
        }
    }

    async fn start(&mut self, start: Start) -> Result<()> {
        let sh = &self.local.relay.shared;
        // 先订阅再读现在的状态：之后的变化都会收到，之前的都在 Hello 里
        self.broadcasts = Some(self.local.relay.broadcast.subscribe());
        {
            let info = sh.info.lock().unwrap();
            self.out.send(&HostMsg::Hello(HostHello {
                hostname: info.hostname.clone(),
                os: info.os.clone(),
                version: info.version.clone(),
                displays: info.displays.clone(),
                codecs: info.codecs.clone(),
                platform: info.platform,
                // 设备能力不随观看模式变化；实际权限由 ViewOnly 消息控制。
                touch: info.touch,
                actions: info.actions.clone(),
                // 只有一块屏幕：一路画面
                shown: info.shown(),
                streams: 1,
            }))?;
            // iOS 本来就只能看（系统不允许注入触摸），不是缺了什么权限
            if !self.view_only
                && !info.input
                && info.platform != airhand_proto::session::Platform::Ios
            {
                self.out
                    .send(&HostMsg::Notice(Some(Notice::MissingPermissions {
                        screen: false,
                        input: true,
                    })))?;
            }
            if let Some(e) = &info.encoder {
                self.out.send(&HostMsg::Encoder(e.clone()))?;
            }
            if let Some(detail) = &info.capture_failure {
                self.out.send(&HostMsg::Notice(Some(Notice::CaptureFailed {
                    detail: detail.clone(),
                })))?;
            }
        }
        let local = self.local.clone();
        let confirm = local.relay.shared.confirm_screen_share;
        let id = local.id;
        anyhow::ensure!(
            local.while_active(|sh| {
                if confirm {
                    // 确认之前不发画面：画面只在注册了设置之后才会分发到这个会话。
                    let (answer, rx) = watch::channel(None);
                    self.decision = Some(rx);
                    self.deadline = Some(Instant::now() + SCREEN_SHARE_TIMEOUT);
                    self.pending = Some((start.settings, start.audio));
                    sh.shares.lock().unwrap().insert(id, answer);
                } else {
                    sh.video.set_settings(id, &self.video, start.settings);
                    if start.audio {
                        sh.audio.subscribe(id, self.audio.clone(), self.out.clone());
                    }
                }
            }),
            "relay no longer active"
        );
        if confirm {
            self.out.send(&HostMsg::Notice(Some(Notice::CaptureFailed {
                detail: WAITING_FOR_CONFIRM.into(),
            })))?;
        }
        Ok(())
    }

    async fn request(&mut self, req: Request) -> Result<()> {
        let sh = &self.local.relay.shared;
        let id = self.local.id;
        match req {
            Request::ViewOnly(on) => {
                self.view_only = on;
                if let Some((_, a)) = &mut self.publish {
                    a.mode = if on {
                        SessionMode::ViewOnly
                    } else {
                        SessionMode::Desktop
                    };
                } else {
                    self.local.set_view_only(on);
                }
                if on {
                    self.local
                        .event(json!({ "type": "input", "events": [InputEvent::ReleaseAll] }));
                } else if !sh.info.lock().unwrap().input {
                    self.out
                        .send(&HostMsg::Notice(Some(Notice::MissingPermissions {
                            screen: false,
                            input: true,
                        })))?;
                }
            }
            // 晚到太久的输入已经换成了"释放所有按键"
            Request::Input(events) => {
                self.local
                    .event(json!({ "type": "input", "events": events }));
            }
            Request::Settings(s) => {
                // 还在等确认：只记下用户挑的画质，确认之后再注册
                if let Some((settings, _)) = &mut self.pending {
                    *settings = s;
                } else {
                    self.local
                        .while_active(|sh| sh.video.set_settings(id, &self.video, s));
                }
            }
            Request::Keyframe(Some((0, after))) => sh.video.request_keyframe(id, Some(after)),
            Request::Keyframe(None) => sh.video.request_keyframe(id, None),
            // 手机只有一块屏幕、一路画面
            Request::Keyframe(Some(_))
            | Request::View(_)
            | Request::ViewReady(_)
            | Request::Application(_)
            | Request::ResizeApplication { .. } => {}
            Request::Clipboard(text) => {
                self.local
                    .event(json!({ "type": "clipboard", "text": text }));
            }
            // 控制端复制了文件：交给 Kotlin 放进手机的剪贴板（content URI，别的应用读的时候才取，见 crate::files）
            Request::ClipboardFiles(offer) => {
                let key = crate::files::register(offer.clone());
                if !self
                    .local
                    .event(json!({ "type": "clipboardFiles", "key": key, "items": offer.items() }))
                {
                    offer.ready();
                }
            }
            Request::Audio(true) => {
                if let Some((_, audio)) = &mut self.pending {
                    *audio = true;
                } else {
                    self.local.while_active(|sh| {
                        sh.audio.subscribe(id, self.audio.clone(), self.out.clone())
                    });
                }
            }
            Request::Audio(false) => {
                if let Some((_, audio)) = &mut self.pending {
                    *audio = false;
                } else {
                    sh.audio.unsubscribe(id);
                }
            }
            // 手机不接控制端的麦克风：没有 Platform::mic，也不发 HostMsg::Mic，控制端不会显示麦克风
            Request::Mic(_) | Request::Camera(_) | Request::CameraFrame { .. } => {}
            // 手机被控端不提供防窥模式、独立扩展屏或虚拟显示器设置。
            Request::Privacy(_)
            | Request::OrientExtension(_)
            | Request::PositionExtension(_)
            | Request::VirtualDisplay(_)
            | Request::VirtualLayout(_)
            | Request::HostMute(_)
            | Request::Annotate { .. } => {}
            // 手机开不了终端（Gate::terminal 默认不提供，终端会话进不来；终端的请求也不会到平台）
            Request::Terminal(_) => {}
        }
        Ok(())
    }

    /// 等确认期间先等本机用户的回答（或者超时）；确认之后才和平时一样等广播。
    /// 这个等待必须能被随时取消（`serve` 会把它和控制端的消息放在 `select!` 里），
    /// 所以接收端留在 `self` 上，不取出来。
    async fn next_event(&mut self) -> Self::Event {
        loop {
            if let Some(decision) = self.decision.as_mut() {
                let deadline = self.deadline.unwrap_or_else(Instant::now);
                let mut approved = false;
                tokio::select! {
                    answer = decision.changed() => {
                        approved = answer.is_ok() && *decision.borrow_and_update() == Some(true);
                    }
                    _ = tokio::time::sleep_until(deadline) => {}
                }
                self.decision = None;
                self.deadline = None;
                if approved {
                    self.begin_media();
                    continue;
                }
                return PhoneEvent::Declined;
            }
            return match self.broadcasts.as_mut() {
                Some(rx) => PhoneEvent::Broadcast(rx.recv().await),
                None => std::future::pending().await,
            };
        }
    }

    async fn event(&mut self, event: Self::Event) -> Result<Option<ByeReason>> {
        match event {
            PhoneEvent::Broadcast(Ok(msg)) => {
                let lane = msg.lane();
                // 手机的广播中只有剪贴板走大块通道。
                if (self.view_only || *self.local.relay.shared.view_only.borrow())
                    && lane == SessionLane::Bulk
                {
                    return Ok(None);
                }
                match self.out.send_encoded(msg) {
                    Ok(()) => {}
                    // 剪贴板：网络慢、前面排满了就丢掉这一次
                    Err(SendError::Full) if lane == SessionLane::Bulk => {
                        warn!(session_id = self.local.id, "dropped a clipboard update");
                    }
                    Err(e) => return Err(e.into()),
                }
            }
            PhoneEvent::Broadcast(Err(broadcast::error::RecvError::Lagged(n))) => {
                warn!(session_id = self.local.id, n, "missed broadcast messages");
            }
            // 会话持有中转的广播发送端。
            PhoneEvent::Broadcast(Err(broadcast::error::RecvError::Closed)) => {
                bail!("the broadcast channel closed")
            }
            // 本机用户没同意（或者没回答）：发 Bye 结束，控制端不会自动重连
            PhoneEvent::Declined => return Ok(Some(ByeReason::Kicked)),
        }
        Ok(None)
    }

    fn video_stalled(&self) -> bool {
        self.local.relay.shared.video.ack_stalled(self.local.id)
    }

    /// 清理在 Drop 里（会话被取消时也要做）
    async fn stop(self) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{
        Host,
        tests::{test_confirming_session, test_session},
    };
    use airhand_link::host::queue;
    use airhand_proto::session::Codec;
    use std::time::Duration;

    #[test]
    fn phone_actions_require_input_permission_and_platform_support() {
        let (host, local) = test_session();
        let sh = &host.shared;
        assert_eq!(
            device_action(&local, DeviceAction::LockScreen),
            DeviceActionStatus::Unavailable
        );
        sh.info.lock().unwrap().input = true;
        host.call(r#"{"op":"viewOnly","on":true}"#).unwrap();
        assert_eq!(
            device_action(&local, DeviceAction::LockScreen),
            DeviceActionStatus::Unavailable
        );
        host.call(r#"{"op":"viewOnly","on":false}"#).unwrap();
        for action in [
            DeviceAction::Restart,
            DeviceAction::Shutdown,
            DeviceAction::PowerMenu,
        ] {
            assert_eq!(
                device_action(&local, action),
                DeviceActionStatus::Unavailable
            );
        }
        assert_eq!(
            device_action(&local, DeviceAction::LockScreen),
            DeviceActionStatus::Accepted
        );
        sh.info.lock().unwrap().platform = airhand_proto::session::Platform::Ios;
        assert_eq!(
            device_action(&local, DeviceAction::LockScreen),
            DeviceActionStatus::Unavailable
        );
        let input: Vec<_> = std::iter::from_fn(|| host.poll_event(Duration::ZERO))
            .map(|s| serde_json::from_str::<serde_json::Value>(&s).unwrap())
            .filter(|e| e["type"] == "input")
            .collect();
        assert_eq!(
            input,
            [
                json!({"type": "input", "server":"home:1", "token":"home", "session":local.id.to_string(), "events": [{"type":"system", "action":"lockScreen"}]})
            ]
        );
    }

    #[tokio::test]
    async fn cancellation_releases_subscriptions() {
        let (host, local) = test_session();
        let sh = host.shared.clone();
        let (video_tx, _video_rx) = mpsc::channel(video::QUEUE);
        let (audio_tx, _audio_rx) = mpsc::channel(audio::QUEUE);
        let (out, _control, _bulk) = queue::channel();
        let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
        let task = tokio::spawn(async move {
            let mut phone = Phone::new(
                local,
                Senders {
                    out,
                    video: vec![video_tx],
                    audio: audio_tx,
                    files: None,
                },
                false,
            );
            phone
                .start(Start {
                    settings: Default::default(),
                    audio: true,
                    view: Vec::new(),
                    privacy: false,
                })
                .await
                .unwrap();
            // 一帧占在途字节上限的 2/5：发了两帧之后就放不下了
            let big = vec![0; airhand_link::flow::FlowState::default().window_bytes() * 2 / 5];
            for i in 0..3 {
                sh.video.push(
                    &big,
                    i == 0,
                    false,
                    0,
                    airhand_proto::session::Codec::AV1,
                    8,
                    8,
                );
            }
            ready_tx.send(()).unwrap();
            std::future::pending::<()>().await;
        });
        ready_rx.await.unwrap();
        assert!(!host.shared.video.wait_window(Duration::ZERO));
        task.abort();
        let _ = task.await;
        assert!(host.shared.video.wait_window(Duration::ZERO));
        let mut video_off = false;
        let mut audio_off = false;
        let mut released = false;
        while let Some(event) = host.poll_event(Duration::ZERO) {
            let v: serde_json::Value = serde_json::from_str(&event).unwrap();
            if v["active"] == false {
                video_off |= v["type"] == "video";
                audio_off |= v["type"] == "audio";
            }
            released |= v["type"] == "input" && v["events"][0]["type"] == "releaseAll";
        }
        assert!(video_off && audio_off && released);
    }

    /// 仅观看也要正常通知本机用户，但不转发剪贴板，退出时也不释放其他控制端的输入。
    #[tokio::test]
    async fn confirmed_viewers_are_listed_without_clipboard_or_input() {
        let (host, local) = test_session();
        let id = local.id.to_string();
        let (video_tx, _video_rx) = mpsc::channel(video::QUEUE);
        let (audio_tx, _audio_rx) = mpsc::channel(audio::QUEUE);
        let (out, _control, mut bulk) = queue::channel();
        let mut phone = Phone::new(
            local,
            Senders {
                out,
                video: vec![video_tx],
                audio: audio_tx,
                files: None,
            },
            true,
        );
        phone.publish = Some((
            "10.0.0.2".parse().unwrap(),
            Admitted {
                key: [0; 32],
                name: "PC".into(),
                os: "Windows".into(),
                safety: "482-913".into(),
                admission: airhand_link::host::Admission::Paired,
                settings: Default::default(),
                audio: false,
                view: Vec::new(),
                privacy: false,
                mode: airhand_proto::handshake::SessionMode::ViewOnly,
            },
        ));
        let lists = |host: &Host| -> Vec<serde_json::Value> {
            std::iter::from_fn(|| host.poll_event(Duration::ZERO))
                .map(|e| serde_json::from_str::<serde_json::Value>(&e).unwrap())
                .filter(|v| v["type"] == "controllers")
                .collect()
        };
        assert!(lists(&host).is_empty());
        phone.confirmed();
        let got = lists(&host);
        assert_eq!(
            got[0]["list"],
            json!([{ "id": id, "key": "00".repeat(32), "name": "PC", "ip": "10.0.0.2", "safety": "482-913", "justPaired": true, "viewOnly": true }])
        );
        // 只发布一次
        phone.confirmed();
        assert!(lists(&host).is_empty());
        phone
            .event(PhoneEvent::Broadcast(Ok(Outbox::encode(&HostMsg::Clipboard {
                text: "hi".into(),
            }))))
            .await
            .unwrap();
        assert!(bulk.try_recv().is_none());
        phone.request(Request::ViewOnly(false)).await.unwrap();
        assert_eq!(lists(&host)[0]["list"][0]["viewOnly"], false);
        phone.request(Request::ViewOnly(true)).await.unwrap();
        assert_eq!(lists(&host)[0]["list"][0]["viewOnly"], true);
        drop(phone);
        while let Some(event) = host.poll_event(Duration::ZERO) {
            let v: serde_json::Value = serde_json::from_str(&event).unwrap();
            assert_ne!(v["type"], "input");
        }
    }

    /// 要求确认的被控端：确认之前一条画面都收不到，同意之后才开始收；拒绝就让会话发 Bye 结束。
    #[tokio::test]
    async fn screen_sharing_waits_for_the_local_user() {
        let (host, local) = test_confirming_session();
        let (video_tx, mut video_rx) = mpsc::channel(video::QUEUE);
        let (audio_tx, _audio_rx) = mpsc::channel(audio::QUEUE);
        let (out, mut control, _bulk) = queue::channel();
        let mut phone = Phone::new(
            local.clone(),
            Senders {
                out,
                video: vec![video_tx],
                audio: audio_tx,
                files: None,
            },
            // 鸿蒙被控端是仅观看：这样 start 只会发"等确认"那一条提示
            true,
        );
        phone
            .start(Start {
                settings: Default::default(),
                audio: true,
                view: Vec::new(),
                privacy: false,
            })
            .await
            .unwrap();
        // 控制端先收到 Hello，再收到一条"等本机确认"的提示（走控制通道，不进被控端的事件队列）
        assert!(control.try_recv().is_some(), "先有 Hello");
        let waiting = control.try_recv().expect("控制端要先收到等待确认的提示");
        assert!(
            String::from_utf8_lossy(&waiting)
                .contains("Waiting for screen sharing confirmation on the HarmonyOS device"),
            "等待提示里要带鸿蒙端按它显示的那句话"
        );
        assert!(control.try_recv().is_none());

        // 确认之前：画面分发不给这个会话
        host.shared
            .video
            .push(&[0; 64], true, false, 0, Codec::H264, 8, 8);
        assert!(video_rx.try_recv().is_err());

        // 本机用户点了"共享"（`Op::ScreenShareDecision` 经 `Host::decide_share` 走到这里；
        // 假的中转没有登记进 `Host::registrations`，所以直接回答这个会话）
        local.relay.decide_share(local.id, true).unwrap();
        local
            .relay
            .broadcast
            .send(Outbox::encode(&HostMsg::Notice(None)))
            .unwrap();
        // 醒来时先注册画面，再把这条广播交出来
        assert!(matches!(
            phone.next_event().await,
            PhoneEvent::Broadcast(Ok(_))
        ));
        host.shared
            .video
            .push(&[0; 64], true, false, 0, Codec::H264, 8, 8);
        assert!(video_rx.try_recv().is_ok());

        // 另一个会话被拒绝：发 Bye 结束，控制端不会自动重连
        let (_other_host, other) = test_confirming_session();
        let (video_tx, _video_rx) = mpsc::channel(video::QUEUE);
        let (audio_tx, _audio_rx) = mpsc::channel(audio::QUEUE);
        let (out, _control, _bulk) = queue::channel();
        let mut phone = Phone::new(
            other.clone(),
            Senders {
                out,
                video: vec![video_tx],
                audio: audio_tx,
                files: None,
            },
            false,
        );
        phone
            .start(Start {
                settings: Default::default(),
                audio: false,
                view: Vec::new(),
                privacy: false,
            })
            .await
            .unwrap();
        other.relay.decide_share(other.id, false).unwrap();
        let event = phone.next_event().await;
        assert!(matches!(event, PhoneEvent::Declined));
        assert_eq!(phone.event(event).await.unwrap(), Some(ByeReason::Kicked));
    }
}
