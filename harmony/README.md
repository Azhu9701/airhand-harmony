# Airhand for HarmonyOS

[Airhand](https://github.com/sqlpxc/airhand) 的 HarmonyOS 原生控制端。支持折叠屏布局、触控板和直触、系统输入法、长按离线听写、远端声音和双向文字剪贴板。需要一台 Airhand 中继和已运行 Airhand 的被控设备。

## 连接电脑

1. [部署 Airhand 中继](../docs/deploy.zh-CN.md)，让被控电脑连接这台中继。
2. 在手机的「中继设置」中填写服务器地址和证书 SHA-256 指纹。地址格式为 `relay.example.com:4433`，IPv6 地址用方括号括起，例如 `[2001:db8::1]:4433`。证书指纹可从中继启动日志复制。
3. 连接中继后，输入电脑显示的六位控制码。首次连接还需要电脑显示的配对码。

中继配置保存在手机上，设备与配对记录按中继保存。使用旧版客户端配对过的用户，可在填写原中继时勾选「沿用旧版配对」。

## 构建和安装

需要 DevEco Studio、HarmonyOS 6.0（API 20）SDK（含 OpenHarmony Native 工具链），以及装有 `aarch64-unknown-linux-ohos` 目标的 Rust。已在 Apple 芯片的 Mac 上验证构建。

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
