# Airhand for HarmonyOS

用鸿蒙手机远程控制运行 Airhand 的电脑，也可以在电脑上观看手机共享的屏幕。原生应用适配折叠屏内外屏，支持触控、系统键盘、远端声音和文字剪贴板。

**设备要求**　ARM64。手机控制电脑需要 HarmonyOS API 20 或更高版本，手机共享屏幕需要 API 24 或更高版本。手机和电脑都需能访问同一台自建 Airhand 中继。

[上手与构建](#上手与构建) · [问题反馈](https://github.com/Azhu9701/airhand-harmony/issues/new/choose) · [上游 Airhand](https://github.com/sqlpxc/airhand) · [English](#english)

## 支持的功能

- 在触控板和直触之间切换，用双指缩放桌面，通过小地图移动视区。支持右键操作和折叠屏内外屏布局。
- 在远程桌面中使用鸿蒙系统输入法。在支持端侧语音识别并授予麦克风权限的设备上，可长按话筒听写简体中文。
- 使用鸿蒙硬件视频解码显示远程桌面，播放被控电脑共享的声音，并在手机和电脑之间传送剪贴板里的文字。
- 在手机确认后共享屏幕，电脑可通过 Airhand 观看。重开共享时会沿用同一中继上的控制码、配对码和已配对电脑。 [手机屏幕共享](harmony/README.md#在电脑上观看手机屏幕)
- macOS 调试构建可通过手机已授权的 USB 或同一局域网内的无线调试发送点按和滑动。 [macOS 调试操作](harmony/README.md#在-macos-调试控制台操作手机)

## 上手与构建

1. 部署自建 Airhand 中继，让被控电脑上的 Airhand 连接这台中继。默认端口为 UDP 4433，中继和被控端需兼容本项目使用的信令 v10。 [中继部署](docs/deploy.zh-CN.md#中转服务器) · [桌面端构建](docs/building.zh-CN.md#桌面客户端)
2. 克隆完整仓库，在 DevEco Studio 打开 `harmony`。按构建文档准备 HarmonyOS SDK 和 Rust 工具链，配置自己的调试签名后构建 HAP 并安装到真机。 [鸿蒙端构建和安装](harmony/README.md#构建和安装)
3. 在手机的「中继设置」中填写服务器地址，例如 `relay.example.com:4433`，以及中继启动日志中的证书 SHA-256 指纹。连上中继后输入电脑显示的六位控制码，首次连接还需输入电脑显示的配对码。

## 上游与维护

本仓库基于 Airhand，鸿蒙端沿用上游的 Rust 移动端核心。上游 PR 记录了 Pura X Max 连接 macOS 被控端的实测。 [鸿蒙端上游 PR #120](https://github.com/sqlpxc/airhand/pull/120)

[版本记录](CHANGELOG.md) · [反馈与贡献指南](CONTRIBUTING.md) · [MIT 许可证](LICENSE)

## English

Airhand for HarmonyOS is a native remote desktop controller for ARM64 devices running HarmonyOS 6.0 (API 20) or later. It supports foldable displays, trackpad and direct touch modes, zoom and a minimap, the system keyboard, remote audio, and two-way text clipboard transfer. On-device dictation in Simplified Chinese requires a compatible device and microphone permission.

On API 24 or later, the phone can share its screen for viewing in Airhand after the user confirms on the phone. Control and pairing codes are saved per relay. The macOS debug build can send taps and swipes over an authorized USB or local wireless debugging connection. [Screen sharing and debugging guide (Chinese)](harmony/README.md#在电脑上观看手机屏幕)

Clone the full repository and open `harmony` in DevEco Studio. Follow the build guide to set up your own debug signing for device installation. Connect the host and phone to the same self-hosted Airhand relay. Enter the relay address and its SHA-256 certificate fingerprint in the app, then enter the host’s six-digit control code and its pairing code on first connection. [HarmonyOS build guide (Chinese)](harmony/README.md#构建和安装) · [Relay setup](docs/deploy.md#relay-server)
