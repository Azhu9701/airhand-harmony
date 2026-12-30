# 鸿蒙客户端（`harmony/`）

鸿蒙是这套协议的**第四套前端**（桌面 `desktop/`、网页 `web/ui/`、Android、iOS 之外），而且完全
out-of-tree：上游 `sqlpxc/airhand` 里没有任何 `harmony` / `hdc` / `UITest` 相关的代码。所以上游每次
动客户端结构，我们都要跟一次。这份文档记的就是"要跟什么、跟到哪了"。

## 目录

| 路径 | 作用 | 上游对应 |
|---|---|---|
| `harmony/entry/src/main/ets/**` | ArkTS 界面：连接、设备、会话、触控/手势、输入法、听写、被控端共享页 | `android/app/.../ui/`、`ios/Airhand/` |
| `harmony/entry/src/main/cpp/napi_init.cpp` | NAPI 桥 + 媒体线程（收包、确认、关键帧请求、代次过滤） | `android/native/src/lib.rs`、`ios/native/src/lib.rs` |
| `harmony/entry/src/main/cpp/video_decoder.cpp` | 硬解 H.264 / HEVC → XComponent Surface | `android/.../controller/VideoDecoder.kt` |
| `harmony/entry/src/main/cpp/audio_renderer.cpp` | Opus 48 kHz 立体声 → OHAudio | `android/.../controller/AudioPlayer.kt` |
| `harmony/entry/src/main/cpp/host_bridge.cpp`、`host_capture.cpp` | 被控端：注册、采集、H.264 硬编 | `android/.../host/*` |
| `crates/airhand-mobile/tests/harmony_json.rs` | 鸿蒙端 JSON 契约测试 | 无（这是我们自己的护栏） |

鸿蒙端不直接依赖 `crates/airhand-mobile`，而是链 `ios/native` 编出来的 `libairhand_ios.a`
（`harmony/entry/src/main/cpp/CMakeLists.txt`）。C ABI 在 `ios/native/include/airhand.h`。

## 契约测试是唯一的下限

界面对核心说的每句话都是 JSON，而核心给 `Cmd` / `ConnectOptions` / `Command` 都加了
`deny_unknown_fields`，`ConnectOptions::mode` 还是必填的——**字段少一个、多一个、大小写错一个字母，
整条命令被拒**，真机上的表现是"点了没反应"。所以发命令的地方改了就要跑：

```sh
GIT_CONFIG_GLOBAL=/dev/null CARGO_NET_GIT_FETCH_WITH_CLI=true \
  cargo test -p airhand-mobile --test harmony_json
```

`riv-hybrid` 是 git 依赖；本机若有 `url.git@github.com:.insteadOf=https://github.com/` 的全局
配置，cargo 会走 SSH 然后失败，所以上面清了 git 配置、强制用 CLI 走 HTTPS。

## 2026-12-30 同步（基线 `3c437fc` → `4fc6834`，0.6.0-rc.2 之后）

### 已做（控制端）

* `connect` 带 `mode: { kind: 'desktop' }`；
* 切显示器由 `display` 改成 `view`（`streams: [{display, maxShort}]`），映射变化后回 `viewReady`；
* `hello` / `displays` 改读 `shown: [{display, generation}]`（`current` 已删）；
* `closed` / 连接失败按 `recovery`（`stop` / `whenOnline` / `after{delayMs, failures}`）重连，
  `failures` 带回下一次 `connect`；
* 媒体线程按包头扩展（TLV 类型 2）过滤旧代次的帧，`attach` 多一个 `generation` 参数；
* `crates/airhand-mobile/tests/harmony_json.rs` 覆盖以上全部命令与两个事件形状。

### 没做

1. **被控端（手机共享屏）**：新版 `HostConfig` 是 `relays: [{server, token, fingerprint, trust,
   identity, reclaim, pairing, lanPort}]`，`Op` 的每个变体都带 `server`/`token`；我们现在传的还是
   顶层 `server`/`fingerprint`，`hostStart` 会失败（界面提示"无法获取本机控制码"）。
   更要紧的是：**上游没有我们的"每次共享需本机确认"**（fork 的 `confirm_screen_share` /
   `Op::ScreenShareDecision` / `SCREEN_SHARE_TIMEOUT`，见 `crates/airhand-mobile/src/host/session.rs`
   在分支 `harmonyos` 上的改动）。上游把 host 模块重写了（多中继 `Registration`、`view_only`
   watch、`VideoHub`），确认流程要在新结构上重做，不能 merge 过来。**在那之前不要只是把配置
   改成 `relays` 就放行**——那会变成"注册上就一直共享"，是隐私回退。
2. **RIV**：上游默认编码已经是 `Codec::Riv`（编号 4），移动端自动顺序 RIV → AV1 → HEVC → H.264。
   我们显式请求 `h264`，并且 `video_decoder.cpp` 会拒掉编号 > 1 的包，所以现在能跑但要靠被控端
   回退。要"文字清晰"就得接 `ah_riv_new` / `ah_riv_decode` 做双层合成。
3. **P1 功能**：设备在线状态（`watchDevices`）、传输分辨率 Auto/Native 分离、多中继、剪贴板文件、
   修饰键/快捷键面板。
4. **桌面侧鸿蒙集成**：`harmony_usb.rs`（hdc 手势）、`local_host.rs`、前端 `LocalHostPanel` 原来
   落在旧 Tauri `client/` 上，上游已把 `client/` 删掉换成 `desktop/`。要迁到
   `desktop/host/src/harmony_usb.rs`（去掉 tauri 依赖）+ `desktop/src/`（GPUI 重画面板）。

## 上游结构变更的跟进清单

上游动这些地方时，鸿蒙端要跟着看：

* `ios/native/include/airhand.h`（C ABI，只增不减最好，签名变了就要改 `napi_init.cpp`）；
* `crates/airhand-mobile/src/ctl.rs` 的 `Cmd` 与 `crates/airhand-link/src/controller/mod.rs` 的
  `Command` / `ConnectOptions`（界面能发的每一句话）；
* `crates/airhand-link/src/controller/session.rs` 的 `SessionEvent`（界面能收到的每个事件）；
* `crates/airhand-proto/src/media.rs` 的包头（TLV 扩展）；
* `crates/airhand-mobile/src/host/mod.rs` 的 `HostConfig` / `Op`（被控端）；
* 顶层目录（`client/` → `desktop/` 这种事）。
