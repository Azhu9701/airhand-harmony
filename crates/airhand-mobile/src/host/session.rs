//! 被控端的单个远控会话：手机的 [`Platform`]（对应桌面版的 `client/src-tauri/src/host/session.rs`）。
//!
//! 协议层的事（Pong、失联检测、踢人时发 Bye、画质设置的校验）和桌面版一样在 [`airhand_link::host::serve`]。
//! 让不让这个控制端进来和桌面版一样看配对（[`Shared`] 的 `Gate`）：配对过的直接连上，控制端确认了握手之后
//! Kotlin 提醒手机前的人有人连上来了（[`Platform::confirmed`]）。
//!
//! 采集、编码、注入输入都在 Kotlin 那边：画面、声音由 [`Shared`] 的分发器交给会话，控制端的输入和剪贴板变成给 Kotlin 的事件，
//! 显示器、编码器、权限这些变化经广播（[`Shared::broadcast`]）发给所有会话。

use std::sync::Arc;

use airhand_link::host::{
    Acks, Admitted, Encoded, HostEvents, Outbox, Platform, Request, SendError, Senders, Start,
    serve,
};
use airhand_proto::SessionLane;
use airhand_proto::session::{ByeReason, HostHello, HostMsg, InputEvent, Notice, QualitySettings};
use anyhow::{Result, bail};
use bytes::Bytes;
use serde_json::json;
use std::time::Duration;
use tokio::sync::{broadcast, mpsc, watch};
use tokio::time::{Instant, sleep_until};
use tracing::warn;

use super::{ScreenShareRequest, Shared, audio, video};
use airhand_link::host::Incoming;

const SCREEN_SHARE_TIMEOUT: Duration = Duration::from_secs(60);
const SCREEN_SHARE_WAITING: &str =
    "Waiting for screen sharing confirmation on the HarmonyOS device";

pub async fn run(mut inc: Incoming, shared: Arc<Shared>) -> Result<()> {
    let id = inc.session_id;
    let ip = inc.peer.ip;
    let sh = shared.clone();
    let mut forward = None;
    let screen_share = shared.confirm_screen_share.then(|| {
        // 仍由 serve 发送 Bye 并关闭会话。单个会话可以被拒绝，同时仍接收全局的踢人通知。
        let (kick, local) = watch::channel(ByeReason::Kicked);
        let host_kick = std::mem::replace(&mut inc.kick, local);
        forward = Some((host_kick.clone(), kick.clone()));
        ScreenShare {
            host_kick,
            kick,
            settings: QualitySettings::default(),
            deadline: None,
        }
    });
    let session = serve(
        inc,
        &*shared,
        video::QUEUE,
        audio::QUEUE,
        move |admitted, senders| {
            let mut phone = Phone::new(sh, id, senders);
            phone.publish = Some((ip, admitted.clone()));
            phone.screen_share = screen_share;
            phone
        },
    );
    let Some((mut host_kick, kick)) = forward else {
        return session.await;
    };
    let forward = async move {
        while host_kick.changed().await.is_ok() {
            kick.send_replace(*host_kick.borrow_and_update());
        }
    };
    tokio::select! {
        biased;
        () = forward => bail!("the host connection closed"),
        result = session => result,
    }
}

struct ScreenShare {
    host_kick: watch::Receiver<ByeReason>,
    kick: watch::Sender<ByeReason>,
    settings: QualitySettings,
    deadline: Option<Instant>,
}

pub(crate) enum Event {
    Broadcast(Result<Encoded, broadcast::error::RecvError>),
    ScreenShareExpired,
}

/// 手机上的一个会话
pub(crate) struct Phone {
    shared: Arc<Shared>,
    id: u64,
    out: Outbox,
    video: mpsc::Sender<Bytes>,
    audio: mpsc::Sender<Bytes>,
    /// 发给所有会话的消息：会话开始时订阅（Hello 里带着那时的状态，之后的变化从这里来）
    broadcasts: Option<broadcast::Receiver<Encoded>>,
    /// 控制端确认了握手时在列表里显示的（[`Platform::confirmed`]）
    publish: Option<(std::net::IpAddr, Admitted)>,
    screen_share: Option<ScreenShare>,
}

impl Phone {
    pub(crate) fn new(shared: Arc<Shared>, id: u64, senders: Senders) -> Self {
        // 剪贴板里的文件（控制端也支持时）：手机分享给 Airhand 的文件公告给这个会话的控制端（见 crate::files）
        if !shared.confirm_screen_share
            && let Some(f) = &senders.files
        {
            shared.files.lock().unwrap().insert(id, f.clone());
        }
        Self {
            shared,
            id,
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
            screen_share: None,
        }
    }
}

/// 会话随时可能在某个 await 处被取消（断网、更换控制码、停止共享）：清理工作放在 Drop 里
impl Drop for Phone {
    fn drop(&mut self) {
        if self.shared.confirm_screen_share {
            self.shared.ended(self.id);
            return;
        }
        self.shared.files.lock().unwrap().remove(&self.id);
        self.shared.video.remove(self.id);
        self.shared.audio.unsubscribe(self.id);
        self.shared
            .event(json!({ "type": "input", "events": [InputEvent::ReleaseAll] }));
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

impl Platform for Phone {
    type Event = Event;

    fn acks(&self) -> Arc<dyn Acks> {
        Arc::new(VideoAcks {
            shared: self.shared.clone(),
            id: self.id,
        })
    }

    /// 控制端确认了握手才显示在列表。开启确认时，只有本机用户同意后才订阅画面。
    fn confirmed(&mut self) {
        if let Some((ip, admitted)) = self.publish.take() {
            let request = self.screen_share.as_mut().map(|screen_share| {
                let deadline = Instant::now() + SCREEN_SHARE_TIMEOUT;
                screen_share.deadline = Some(deadline);
                ScreenShareRequest {
                    deadline,
                    host_kick: screen_share.host_kick.clone(),
                    kick: screen_share.kick.clone(),
                    out: self.out.clone(),
                    video: self.video.clone(),
                    settings: screen_share.settings,
                }
            });
            self.shared.admitted(self.id, ip, &admitted, request);
        }
    }

    async fn start(&mut self, start: Start) -> Result<()> {
        let sh = &self.shared;
        // 先订阅再读现在的状态：之后的变化都会收到，之前的都在 Hello 里
        self.broadcasts = Some(sh.broadcast.subscribe());
        {
            let info = sh.info.lock().unwrap();
            self.out.send(&HostMsg::Hello(HostHello {
                hostname: info.hostname.clone(),
                os: info.os.clone(),
                version: info.version.clone(),
                displays: info.displays.clone(),
                current_display: 0,
                codecs: info.codecs.clone(),
                platform: info.platform,
                touch: info.touch,
                actions: info.actions.clone(),
                // 只有一块屏幕：一路画面
                shown: vec![0],
                streams: 1,
            }))?;
            // iOS 本来就只能看（系统不允许注入触摸），不是缺了什么权限
            if !sh.confirm_screen_share
                && !info.input
                && info.platform != airhand_proto::session::Platform::Ios
            {
                self.out
                    .send(&HostMsg::Notice(Some(Notice::MissingPermissions {
                        screen: false,
                        input: true,
                    })))?;
            }
            if !sh.confirm_screen_share
                && let Some(e) = &info.encoder
            {
                self.out.send(&HostMsg::Encoder(e.clone()))?;
            }
            if !sh.confirm_screen_share
                && let Some(detail) = &info.capture_failure
            {
                self.out.send(&HostMsg::Notice(Some(Notice::CaptureFailed {
                    detail: detail.clone(),
                })))?;
            }
        }
        if sh.confirm_screen_share {
            if let Some(screen_share) = &mut self.screen_share {
                screen_share.settings = start.settings;
            }
            self.out.send(&HostMsg::Notice(Some(Notice::CaptureFailed {
                detail: SCREEN_SHARE_WAITING.into(),
            })))?;
            return Ok(());
        }
        sh.video
            .subscribe(self.id, self.video.clone(), start.settings);
        if start.audio {
            sh.audio
                .subscribe(self.id, self.audio.clone(), self.out.clone());
        }
        Ok(())
    }

    async fn request(&mut self, req: Request) -> Result<()> {
        let sh = &self.shared;
        if sh.confirm_screen_share {
            match req {
                Request::Settings(settings) => {
                    if let Some(screen_share) = &mut self.screen_share {
                        screen_share.settings = settings;
                    }
                    sh.screen_share_settings(self.id, settings);
                }
                Request::Keyframe(Some((0, after))) => {
                    sh.screen_share_keyframe(self.id, Some(after))
                }
                Request::Keyframe(None) => sh.screen_share_keyframe(self.id, None),
                Request::ClipboardFiles(offer) => offer.ready(),
                _ => {}
            }
            return Ok(());
        }
        match req {
            // 晚到太久的输入已经换成了"释放所有按键"
            Request::Input(events) => sh.event(json!({ "type": "input", "events": events })),
            Request::Settings(s) => sh.video.set_settings(self.id, s),
            Request::Keyframe(Some((0, after))) => sh.video.request_keyframe(self.id, Some(after)),
            Request::Keyframe(None) => sh.video.request_keyframe(self.id, None),
            // 手机只有一块屏幕、一路画面
            Request::Keyframe(Some(_)) | Request::View(_) => {}
            Request::Clipboard(text) => sh.event(json!({ "type": "clipboard", "text": text })),
            // 控制端复制了文件：交给 Kotlin 放进手机的剪贴板（content URI，别的应用读的时候才取，见 crate::files）
            Request::ClipboardFiles(offer) => {
                let key = crate::files::register(offer.clone());
                sh.events.push(crate::files::event(key, &offer));
            }
            Request::Audio(true) => {
                sh.audio
                    .subscribe(self.id, self.audio.clone(), self.out.clone())
            }
            Request::Audio(false) => sh.audio.unsubscribe(self.id),
            // 手机不接控制端的麦克风：没有 Platform::mic，也不发 HostMsg::Mic，控制端不会显示麦克风
            Request::Mic(_) => {}
            // 手机没有防窥模式：不发 HostMsg::Privacy，控制端不会显示这个开关
            Request::Privacy(_) => {}
        }
        Ok(())
    }

    async fn next_event(&mut self) -> Self::Event {
        let broadcast = async {
            match &mut self.broadcasts {
                Some(rx) => Event::Broadcast(rx.recv().await),
                None => std::future::pending().await,
            }
        };
        if let Some(deadline) = self.screen_share.as_ref().and_then(|share| share.deadline) {
            tokio::select! {
                biased;
                () = sleep_until(deadline) => Event::ScreenShareExpired,
                event = broadcast => event,
            }
        } else {
            broadcast.await
        }
    }

    async fn event(&mut self, event: Self::Event) -> Result<()> {
        let msg = match event {
            Event::Broadcast(msg) => msg,
            Event::ScreenShareExpired => {
                if let Some(share) = &mut self.screen_share {
                    share.deadline = None;
                }
                self.shared.expire_screen_share(self.id);
                return Ok(());
            }
        };
        match msg {
            Ok(msg) => {
                let lane = msg.lane();
                match self.out.send_encoded(msg) {
                    Ok(()) => {}
                    // 剪贴板：网络慢、前面排满了就丢掉这一次
                    Err(SendError::Full) if lane == SessionLane::Bulk => {
                        warn!(session_id = self.id, "dropped a clipboard update");
                    }
                    Err(e) => return Err(e.into()),
                }
            }
            Err(broadcast::error::RecvError::Lagged(n)) => {
                warn!(session_id = self.id, n, "missed broadcast messages");
            }
            // 发送端在 Shared 里，会话拿着 Shared：不会发生
            Err(broadcast::error::RecvError::Closed) => bail!("the broadcast channel closed"),
        }
        Ok(())
    }

    fn video_stalled(&self) -> bool {
        self.shared.video.ack_stalled(self.id)
    }

    /// 清理在 Drop 里（会话被取消时也要做）
    async fn stop(self) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{Host, HostConfig};
    use airhand_link::host::queue;
    use std::time::Duration;

    #[tokio::test]
    async fn cancellation_releases_subscriptions() {
        let cfg: HostConfig = serde_json::from_value(json!({
            "server": "127.0.0.1:1", "fingerprint": "", "name": "test", "os": "test",
            "version": "test", "reclaim": null, "displays": [], "codecs": ["h264"],
            "input": false
        }))
        .unwrap();
        let host = Host::start(cfg).unwrap();
        let sh = host.shared.clone();
        let (video_tx, _video_rx) = mpsc::channel(video::QUEUE);
        let (audio_tx, _audio_rx) = mpsc::channel(audio::QUEUE);
        let (out, _control, _bulk) = queue::channel();
        let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
        let task = tokio::spawn(async move {
            let mut phone = Phone::new(
                sh.clone(),
                7,
                Senders {
                    out,
                    video: vec![video_tx],
                    audio: audio_tx,
                    files: None,
                },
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

    /// 控制端确认了握手才出现在列表里（Kotlin 这时提醒本机用户），带着安全码，刚配对的标出来
    #[tokio::test]
    async fn confirmed_controllers_are_listed() {
        let cfg: HostConfig = serde_json::from_value(json!({
            "server": "127.0.0.1:1", "fingerprint": "", "name": "test", "os": "test",
            "version": "test", "reclaim": null, "displays": [], "codecs": ["h264"],
            "input": false
        }))
        .unwrap();
        let host = Host::start(cfg).unwrap();
        let (video_tx, _video_rx) = mpsc::channel(video::QUEUE);
        let (audio_tx, _audio_rx) = mpsc::channel(audio::QUEUE);
        let (out, _control, _bulk) = queue::channel();
        let mut phone = Phone::new(
            host.shared.clone(),
            9,
            Senders {
                out,
                video: vec![video_tx],
                audio: audio_tx,
                files: None,
            },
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
            json!([{ "id": "9", "key": "00".repeat(32), "name": "PC", "ip": "10.0.0.2", "safety": "482-913", "justPaired": true }])
        );
        // 只发布一次
        phone.confirmed();
        assert!(lists(&host).is_empty());
    }

    struct Viewer {
        phone: Phone,
        closed: watch::Receiver<ByeReason>,
        video: mpsc::Receiver<Bytes>,
        audio: mpsc::Receiver<Bytes>,
        control: queue::LaneReceiver,
        _bulk: queue::LaneReceiver,
    }

    impl Viewer {
        fn next_message(&mut self) -> HostMsg {
            use airhand_proto::framing::{PREFIX, decode_known};

            let frame = self.control.try_recv().unwrap();
            decode_known(&frame[PREFIX..]).unwrap()
        }
    }

    async fn confirmation_host() -> Host {
        let cfg = serde_json::from_value(json!({
            "server": "127.0.0.1:1", "fingerprint": "", "name": "test", "os": "HarmonyOS",
            "version": "test", "reclaim": null, "displays": [], "codecs": ["h264"],
            "input": true, "touch": true, "confirmScreenShare": true
        }))
        .unwrap();
        let mut host = Arc::into_inner(Host::start(cfg).unwrap()).unwrap();
        host.task.abort();
        let _ = (&mut host.task).await;
        host
    }

    async fn pending_viewer(host: &Host, id: u64, host_kick: &watch::Sender<ByeReason>) -> Viewer {
        let (video_tx, video) = mpsc::channel(video::QUEUE);
        let (audio_tx, audio) = mpsc::channel(audio::QUEUE);
        let (out, control, bulk) = queue::channel();
        let (kick, closed) = watch::channel(ByeReason::Kicked);
        let mut phone = Phone::new(
            host.shared.clone(),
            id,
            Senders {
                out,
                video: vec![video_tx],
                audio: audio_tx,
                files: None,
            },
        );
        phone.screen_share = Some(ScreenShare {
            host_kick: host_kick.subscribe(),
            kick,
            settings: QualitySettings::default(),
            deadline: None,
        });
        phone.publish = Some((
            "10.0.0.2".parse().unwrap(),
            Admitted {
                key: [0; 32],
                name: "Desktop".into(),
                os: "Mac".into(),
                safety: "482-913".into(),
                admission: airhand_link::host::Admission::Known,
                settings: QualitySettings::default(),
                audio: true,
                view: Vec::new(),
                privacy: false,
            },
        ));
        phone
            .start(Start {
                settings: QualitySettings::default(),
                audio: true,
                view: Vec::new(),
                privacy: false,
            })
            .await
            .unwrap();
        Viewer {
            phone,
            closed,
            video,
            audio,
            control,
            _bulk: bulk,
        }
    }

    fn decide(host: &Host, id: u64, allow: bool) -> Result<()> {
        host.call(
            &json!({
                "op": "screenShareDecision", "sessionId": id.to_string(), "allow": allow
            })
            .to_string(),
        )
    }

    #[tokio::test]
    async fn screen_share_requires_confirmation_and_revokes_before_replacement() {
        let host = confirmation_host().await;
        let (kick, _) = watch::channel(ByeReason::Kicked);
        let mut first = pending_viewer(&host, u64::MAX, &kick).await;
        let mut second = pending_viewer(&host, 2, &kick).await;
        assert!(matches!(
            first.next_message(),
            HostMsg::Hello(HostHello { touch: false, .. })
        ));
        assert!(
            matches!(first.next_message(), HostMsg::Notice(Some(Notice::CaptureFailed { detail }))
            if detail == "Waiting for screen sharing confirmation on the HarmonyOS device")
        );
        assert!(decide(&host, u64::MAX, true).is_err());
        first.phone.confirmed();
        second.phone.confirmed();

        let push = || {
            host.shared.video.push(
                &[1],
                true,
                false,
                0,
                airhand_proto::session::Codec::AV1,
                8,
                8,
            )
        };
        push();
        assert!(first.video.try_recv().is_err());
        assert!(second.video.try_recv().is_err());
        decide(&host, u64::MAX, true).unwrap();
        assert!(matches!(
            first.next_message(),
            HostMsg::Notice(Some(Notice::CaptureRecovered))
        ));
        assert!(matches!(
            first.next_message(),
            HostMsg::Notice(Some(Notice::MissingPermissions {
                screen: false,
                input: true
            }))
        ));
        assert!(decide(&host, 2, true).is_err());
        assert!(!second.closed.has_changed().unwrap());
        push();
        assert!(first.video.try_recv().is_ok());
        assert!(second.video.try_recv().is_err());

        first.phone.request(Request::Audio(true)).await.unwrap();
        host.shared.audio.push(&[1], 0);
        assert!(first.audio.try_recv().is_err());
        first
            .phone
            .request(Request::Input(vec![InputEvent::ReleaseAll]))
            .await
            .unwrap();
        first
            .phone
            .request(Request::Clipboard("test".into()))
            .await
            .unwrap();
        while let Some(event) = host.poll_event(Duration::ZERO) {
            let event: serde_json::Value = serde_json::from_str(&event).unwrap();
            assert!(!matches!(
                event["type"].as_str(),
                Some("audio" | "input" | "clipboard")
            ));
        }

        decide(&host, u64::MAX, false).unwrap();
        assert!(first.closed.has_changed().unwrap());
        assert!(decide(&host, u64::MAX, true).is_err());
        decide(&host, 2, true).unwrap();
        push();
        assert!(first.video.try_recv().is_err());
        assert!(second.video.try_recv().is_ok());
        drop(first);
        drop(second);
        assert!(decide(&host, 2, true).is_err());
    }

    #[tokio::test]
    async fn expired_or_undeliverable_consent_cannot_start_video() {
        let host = confirmation_host().await;
        let (kick, _) = watch::channel(ByeReason::Kicked);
        let mut expired = pending_viewer(&host, 1, &kick).await;
        expired.phone.confirmed();
        let deadline = Instant::now();
        expired.phone.screen_share.as_mut().unwrap().deadline = Some(deadline);
        host.shared
            .controllers
            .lock()
            .unwrap()
            .screen_share(1)
            .unwrap()
            .deadline = deadline;
        assert!(decide(&host, 1, true).is_err());
        let event = tokio::time::timeout(Duration::from_secs(1), expired.phone.next_event())
            .await
            .unwrap();
        expired.phone.event(event).await.unwrap();
        assert!(expired.closed.has_changed().unwrap());

        let mut slow = pending_viewer(&host, 2, &kick).await;
        slow.phone.confirmed();
        // Leave room for CaptureRecovered, but none for the view-only notice.
        while slow
            .phone
            .out
            .send(&HostMsg::Notice(Some(Notice::CaptureRecovered)))
            .is_ok()
        {}
        slow.control.try_recv().unwrap();
        assert!(decide(&host, 2, true).is_err());
        assert!(slow.closed.has_changed().unwrap());
        host.shared.video.push(
            &[1],
            true,
            false,
            0,
            airhand_proto::session::Codec::AV1,
            8,
            8,
        );
        assert!(slow.video.try_recv().is_err());
    }
}
