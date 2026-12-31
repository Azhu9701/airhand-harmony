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

### 已做（被控端：手机共享屏）

上游把 host 模块重写了（多中继 `Registration`、`view_only` watch、`VideoHub`），分支 `harmonyos`
上的旧实现 merge 不进来，所以是**按新结构重做**的，语义和旧版一致：

* `HostConfig` 加 `confirmScreenShare`（`crates/airhand-mobile/src/host/mod.rs`）；
* 开着它时 `Phone::start` 不注册画面和声音，只把开始时的画质记在 `pending` 里，并给这个会话发
  `Notice::CaptureFailed { detail: "Waiting for screen sharing confirmation on the HarmonyOS device" }`；
  控制端的 `Index.ets` 按这句英文显示"等待对方在鸿蒙设备上确认共享屏幕"；
* `Op::ScreenShareDecision { server, token, sessionId, allow }` 经 `Host::decide_share`
  → `Relay::decide_share` 回答会话；`allow=false` 或者 60 秒没人回答（`session::SCREEN_SHARE_TIMEOUT`）
  都会发 `ByeReason::Kicked` 结束会话；
* 等确认期间的 `settings` / `audio` 请求只改 `pending`，**不会**绕过确认把画面注册进去；
* `HostShare.ets` 换成 `relays: [{ server, token, lanPort, fingerprint, trust, identity, reclaim,
  pairing }]`，token 存在共享凭据文件里（`HostCredentials.token`）稳定复用；`input:false` /
  `viewOnly:true`；`newPairingCode` / `screenShareDecision` 都带上 `server` + `token`。

`crates/airhand-mobile/src/host/session.rs` 的 `screen_sharing_waits_for_the_local_user` 是这条
路径的测试（确认之前收不到画面、同意之后开始收、拒绝时发 Bye）。

### 已做（RIV 无损桌面）

上游默认编码是 `Codec::Riv`（编号 4）：外层是无损桌面（只发变化的区域），视频层单独协商。手机端
不需要视频层也能看，所以鸿蒙端声明 `rivVideoMask: 0`（空集 = 只要无损桌面），换来文字在任何分辨率
下都清晰，而且不用 HEVC/AV1 解码器。

* `harmony/entry/src/main/cpp/riv_renderer.{h,cpp}`：EGL + GLES3 建在同一个 XComponent Surface 上，
  一张 `w×h` RGBA 纹理，每帧只用 `glTexSubImage2D` 上传 `update[0..4]` 那块脏矩形，然后整屏画一次
  四边形（`GL_NEAREST`，放大不糊）。`mask = 0`，遇到视频层就当失败处理。
* `napi_init.cpp` 的 `RunMedia`：按包头第 2 字节分派——4 走 RIV，0/1 走原来的 `VideoDecoder`；两代
  之间的过滤、`ack`、要关键帧（RIV 里是"刷新"）都共用。连续 3 帧画不出来就推一条
  `{"type":"rivFailed"}` 事件并销毁 GL 上下文，让界面退回 H.264。
* `Index.ets`：预设编码改成 `riv` + `rivVideoMask: 0`；收到 `rivFailed` 就把 `video_codec` 记成
  `h264`（存进设置，下次不再先试一遍）并发一次 `settings`。
* `crates/airhand-mobile/tests/harmony_riv.rs`：用真的 RIV 编码器生成流，钉住鸿蒙端依赖的三条契约
  ——`mask = 0` 能解、`pixels` 长度正好是脏矩形面积 ×4 且矩形落在画布内、没变化不发帧、新会话的
  刷新帧能让解码器重新开始。

**没在真机上验证的是 GL 这一半**（EGL 建面、纹理上传、呈现）：本机只能做到 OHOS NDK
`clang++ -fsyntax-only` 通过。真机上如果黑屏，看 `AirhandRiv` 这个 hilog tag；连续 3 帧失败会自动
退回 H.264，所以最坏情况是画质降级、不是连不上。

### 没做

1. **RIV 的视频层**：现在只要无损桌面。运动画面（视频、滚动）靠无损桌面会占更多带宽，要更好的
   帧率就得把视频层接进来（`mask` 声明 HEVC/AV1、`update[10..12]` 交给 `OH_VideoDecoder`，再合成
   到纹理上）。
2. **P1 功能**：多中继（同时往几台中继共享/保存多台服务器）、剪贴板文件（`ah_files_*`/`remoteFiles`）、
   修饰键与快捷键面板、远程终端（`ah_screen_*`）、局域网扫码直连、手柄。
3. **桌面侧鸿蒙集成**：`harmony_usb.rs`（hdc 手势）、`local_host.rs`、前端 `LocalHostPanel` 原来
   落在旧 Tauri `client/` 上，上游已把 `client/` 删掉换成 `desktop/`。要迁到
   `desktop/host/src/harmony_usb.rs`（去掉 tauri 依赖）+ `desktop/src/`（GPUI 重画面板）。

### 已做（P1 里先做的两项）

* **设备在线状态**：连上中继（以及设备列表变化）之后发
  `{"cmd":"watchDevices","generation":N,"devices":[{code,resume}]}`，只带**存着重连凭证**的设备
  ——核心要求 16 字节，没有凭证的设备问不出来；收 `{"type":"devicePresence","generation","online",
  "offline"}` 快照，只认最近一次的 `generation`，中继断开就清空（不拿旧快照说谁在线）。设备卡片
  的圆点和文字显示 在线/离线/已配对。
* **传输分辨率 Auto / Native**：`resolution_mode` 存在设置里。`auto` 按画面在手机上占的物理像素
  （`短边 vp × densityPixels × 缩放`，240–4096）算 `StreamView.maxShort`，`native` 是 0（不限，
  同时把画质设置里的 `maxShort` 也设成 0）。画面大小变化（旋转、折叠、分屏）、缩放变化、换显示器
  之后 400 ms 稳定再发一次 `view`；被控端和画质设置里的上限取较严的。

## 真机/本机构建验证的命令

本机有 DevEco 时，这两步能把 ArkTS 和 native 都真编一遍（比 `-fsyntax-only` 强得多）：

```sh
cd harmony
cp build-profile.example.json5 build-profile.json5   # 首次；签名在 DevEco 里配
export PATH=/Applications/DevEco-Studio.app/Contents/tools/node/bin:$PATH
export DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk
/Applications/DevEco-Studio.app/Contents/tools/ohpm/bin/ohpm install --all   # 链上 libairhand.so 的类型
/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin/hvigorw --mode module \
    -p module=entry@default -p product=default assembleHap --no-daemon
```

不跑 `ohpm install --all` 的话 `entry/oh_modules/libairhand.so` 这个软链不存在，`airhand` 就退化成
`any`，编译器会报一堆 `arkts-no-any-unknown`（看起来像语法错，其实是类型没链上）。

## 上游结构变更的跟进清单

上游动这些地方时，鸿蒙端要跟着看：

* `ios/native/include/airhand.h`（C ABI，只增不减最好，签名变了就要改 `napi_init.cpp`）；
* `crates/airhand-mobile/src/ctl.rs` 的 `Cmd` 与 `crates/airhand-link/src/controller/mod.rs` 的
  `Command` / `ConnectOptions`（界面能发的每一句话）；
* `crates/airhand-link/src/controller/session.rs` 的 `SessionEvent`（界面能收到的每个事件）；
* `crates/airhand-proto/src/media.rs` 的包头（TLV 扩展）；
* `crates/airhand-mobile/src/host/mod.rs` 的 `HostConfig` / `Op`（被控端）；
* 顶层目录（`client/` → `desktop/` 这种事）。
