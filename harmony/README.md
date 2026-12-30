# Airhand for HarmonyOS
![Airhand 首页](../docs/screenshots/phone-home.png)

[Airhand](https://github.com/sqlpxc/airhand) 的 HarmonyOS 原生应用，用于远程操控电脑和共享手机屏幕。手机操控电脑时，支持折叠屏布局、触控板和直触、系统输入法、长按离线听写、远端声音和双向文字剪贴板。两台设备需要运行 Airhand 并连接同一台中继。

## 连接电脑

1. [部署 Airhand 中继](../docs/deploy.zh-CN.md)，让被控电脑连接这台中继。
2. 在手机的「中继设置」中填写服务器地址和证书 SHA-256 指纹。地址格式为 `relay.example.com:4433`，IPv6 地址用方括号括起，例如 `[2001:db8::1]:4433`。证书指纹可从中继启动日志复制。
3. 连接中继后，输入电脑显示的六位控制码。首次连接还需要电脑显示的配对码。

中继配置保存在手机上，设备与配对记录按中继保存。使用旧版客户端配对过的用户，可在填写原中继时勾选「沿用旧版配对」。

## 在电脑上观看手机屏幕

1. 在两台设备上打开 Airhand，连接同一台中继。
2. 在电脑上连接手机首页的「本机控制码」。首次连接时，在手机上点「查看配对码」。
3. 手机收到请求后会显示对方的设备名和安全校验码。核对后点「共享屏幕」，再在鸿蒙系统窗口选择屏幕并确认。
4. 手机上的「停止共享」和系统共享提示都能结束共享。折叠、展开或旋转造成屏幕变化后，电脑可以重新发起连接。

屏幕共享需要 API 24 或更高的鸿蒙手机或平板，以及系统屏幕采集和 H.264 硬件编码支持。打开 Airhand 时可以收到请求，每次只与手机用户本次确认的设备共享屏幕。

手机按中继保存控制码、配对码和已配对设备。需要更新配对码时，可在首页点「查看配对码」，再点「更换配对码」。


### 在 macOS 调试控制台操作手机

在自己的鸿蒙设备上开启开发者模式，通过 USB 或同一局域网内的无线调试连接 Mac，并在手机上确认调试授权。从手机首页读取本机控制码，并在电脑发起连接后在手机上确认共享。Mac 调试构建使用华为 UITest 发送点按和滑动。

在仓库的 `client` 目录执行以下命令，填入本地调试配置文件、DevEco 的 `hdc` 路径、`hdc list targets -v` 中的 USB 序列号和当前控制码。配置文件至少包含与手机相同的 `server` 和 `server_fp`。

```sh
npm ci
AIRHAND_DEV_CONTROLLER=1 \
  AIRHAND_DEV_HARMONY_CONFIG="/absolute/path/to/debug-config.toml" \
  AIRHAND_DEV_HARMONY_HDC="/absolute/path/to/hdc" \
  AIRHAND_DEV_HARMONY_USB="YOUR_USB_DEVICE_SERIAL" \
  AIRHAND_DEV_HARMONY_CODE="YOUR_CONTROL_CODE" \
  npm run tauri dev
```

使用无线调试时，先用 `hdc tconn` 连接手机在「无线调试」页面显示的 IP 和端口。把命令中的 `AIRHAND_DEV_HARMONY_USB` 那一行改成 `AIRHAND_DEV_HARMONY_TCP="手机显示的IP:端口"`。

在 Mac 控制台按正常流程与手机配对，开启工具栏的「USB 调试操控」或「无线调试操控」。在画面中点按，或拖动后松开鼠标发送滑动。改变折叠姿态或屏幕方向后，需在手机上重新确认共享。

[HOScrcpy](https://gitcode.com/OpenHarmonyToolkitsPlaza/HOScrcpy) 提供了鸿蒙调试操作的参考。手势通过 [华为 UITest](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides-V13/arkxtest-guidelines-V13) 发送。

## 构建和安装

需要 DevEco Studio、含 OpenHarmony Native 工具链的鸿蒙 SDK，以及装有 `aarch64-unknown-linux-ohos` 目标的 Rust。屏幕采集使用较新的 SDK 接口，构建已在 Apple 芯片 Mac 和 API 26 SDK 上验证。控制端最低支持 HarmonyOS 6.0（API 20）。

保留完整仓库目录。应用构建时复用 [`ios/native`](../ios/native) 的 Rust 接口，并通过 CMake 下载和校验 Opus 源码。

从仓库根目录执行以下命令，然后用 DevEco Studio 打开 `harmony`。

```sh
rustup target add aarch64-unknown-linux-ohos
cp harmony/build-profile.example.json5 harmony/build-profile.json5
```

在 DevEco Studio 中同步项目并构建 HAP。用命令行构建时，在已配置 DevEco SDK、JDK 和工具路径的环境中执行以下命令。

```sh
cd harmony
ohpm install --all
hvigorw assembleHap --mode module -p product=default -p buildMode=debug --no-daemon
```

模板生成的是未签名 HAP。要安装到真机，请在 DevEco Studio 的项目签名设置中配置自己的调试签名，再构建或直接运行。签名配置由 Git 忽略。

长按听写需要设备支持鸿蒙端侧语音识别，并在首次使用时允许麦克风权限。目前听写语言为简体中文。

## 许可证

项目沿用 [Airhand 的 MIT 许可证](../LICENSE)。内置 Opus 的许可证见 [Opus COPYING](entry/src/main/resources/rawfile/opus-COPYING.txt)。
