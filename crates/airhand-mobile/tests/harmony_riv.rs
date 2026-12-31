//! RIV 无损桌面的解包契约：鸿蒙端的 `RivRenderer`（`riv_renderer.cpp`）按这条路径画屏。
//!
//! 它依赖三件事，全都在这里钉住：
//! 1. `mask = 0`（只要无损桌面）能解——不需要 HEVC/AV1 解码器；
//! 2. `update[0..4]` 是画布内的脏矩形，`pixels` 的长度**正好**是 `宽 * 高 * 4`，行距 = 宽 * 4
//!    （`glTexSubImage2D` 直接吃这块内存）；
//! 3. 画面没变的时候没有脏矩形（不白白重画一屏）。

use airhand_mobile::riv::Decoder;
use riv_hybrid::{Budget, NoVideo, Sender, Session, Size};

const ROOM: Budget = Budget {
    refresh: 1_000_000,
    delta: 500_000,
};

fn session(width: usize, height: usize) -> Size {
    Size::new(width, height).unwrap()
}

#[test]
fn lossless_desktop_gives_an_uploadable_dirty_rect() {
    let size = session(64, 48);
    let mut tx = Sender::new(Session::new(1, size, 30, None).unwrap());
    let mut rx = Decoder::default();
    let mut rgb = vec![0x20u8; size.bytes()];

    // 第一帧是刷新：整屏都要画
    let packet = tx
        .submit_framed(&rgb, ROOM, false, &mut NoVideo)
        .unwrap()
        .expect("第一帧要发出来");
    assert!(packet.key);
    let u = rx.decode(packet.key, 64, 48, 0, &packet.data).unwrap();
    assert_eq!((u[0], u[1], u[2], u[3]), (0, 0, 64, 48), "刷新帧是整屏");
    assert_eq!(u[8], -1, "没有视频层（mask = 0）");
    assert_eq!(rx.pixels().len(), 64 * 48 * 4, "行距 = 宽 * 4，紧排");
    assert!(
        rx.pixels().chunks_exact(4).all(|px| px[0] == 0x20),
        "解出来的像素就是送进去的画面"
    );

    // 改一小块：脏矩形只覆盖那一块，长度正好是它的面积 * 4
    for row in 10..14 {
        let start = (row * 64 + 20) * 3;
        rgb[start..start + 6 * 3].fill(0xf0);
    }
    let packet = tx
        .submit_framed(&rgb, ROOM, false, &mut NoVideo)
        .unwrap()
        .expect("改了画面就要发增量");
    let u = rx.decode(packet.key, 64, 48, 0, &packet.data).unwrap();
    let (left, top, width, height) = (u[0], u[1], u[2], u[3]);
    assert!(width > 0 && height > 0, "有变化就有脏矩形");
    assert!(
        left >= 0 && top >= 0 && left + width <= 64 && top + height <= 48,
        "脏矩形必须落在画布内：{left},{top} {width}x{height}"
    );
    assert!(width < 64 || height < 48, "增量不该是整屏");
    assert_eq!(
        rx.pixels().len() as i32,
        width * height * 4,
        "pixels 只给脏矩形那一块"
    );

    // 画面没变：没有要发的
    assert!(
        tx.submit_framed(&rgb, ROOM, false, &mut NoVideo)
            .unwrap()
            .is_none(),
        "没变化就不发帧"
    );
}

#[test]
fn a_new_refresh_restarts_the_decoder() {
    // 被控端重开编码器（换源、断线后重来）之后发的是新会话的刷新帧：
    // 解码器要从这一帧重新开始，不能一直等上一段的参考画面
    let size = session(32, 24);
    let mut tx = Sender::new(Session::new(2, size, 30, None).unwrap());
    let mut rx = Decoder::default();
    let first = tx
        .submit_framed(&vec![0u8; size.bytes()], ROOM, false, &mut NoVideo)
        .unwrap()
        .unwrap();
    rx.decode(first.key, 32, 24, 0, &first.data).unwrap();

    let mut restarted = Sender::new(Session::new(3, size, 30, None).unwrap());
    let refresh = restarted
        .submit_framed(&vec![0xffu8; size.bytes()], ROOM, false, &mut NoVideo)
        .unwrap()
        .expect("新会话的第一帧是刷新");
    assert!(refresh.key, "刷新帧带关键帧标记");
    let u = rx.decode(refresh.key, 32, 24, 0, &refresh.data).unwrap();
    assert_eq!((u[2], u[3]), (32, 24), "刷新帧整屏重画");
    assert_eq!(rx.pixels().len(), 32 * 24 * 4);
    assert!(rx.pixels().chunks_exact(4).all(|px| px[0] == 0xff));
}
