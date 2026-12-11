# 在自己的 iPhone 上安装 Agents

项目要求 iOS 15 或更高版本。使用能支持手机当前 iOS 版本的 Xcode，以及本项目的 Flutter 3.50.1。AgentsHost 仍运行在 Windows 或 Ubuntu 主机上。

1. 在 Mac 上解压源码。终端进入 `client`，运行 `flutter pub get`，再运行 `open ios/Runner.xcworkspace`。
2. 用数据线连接 iPhone 并确认信任电脑。在 Xcode 的 **Settings → Accounts** 登录自己的 Apple Account。
3. 打开 **Runner → Signing & Capabilities**，勾选 **Automatically manage signing**，选择自己的 **Personal Team**。如果 Xcode 提示 Bundle Identifier 不可用，给它加一个自己的后缀并在以后更新时保持一致。
4. 在 Xcode 选择自己的 iPhone。按设备提示开启 **设置 → 隐私与安全性 → 开发者模式**。在 **Product → Scheme → Edit Scheme → Run** 将 **Build Configuration** 设为 **Release**，再点运行。也可以签名配置完成后用 `flutter run --release -d <设备 ID>` 安装。
5. 打开手机上的 Agents，选择「经转发服务器」，连接已有主机并输入配对码。已为主机配置 HTTPS 时也可以直连。

免费的 Personal Team 开发签名需要每 7 天重新构建并覆盖安装。更新时使用同一个签名团队和 Bundle Identifier。使用付费开发者账号时，可以对已登记设备导出 Ad Hoc IPA，仍可个人安装。

- [Apple 的 Personal Team 和签名有效期说明](https://developer.apple.com/help/account/basics/about-your-developer-account/)
- [Apple 的开发者模式说明](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)
- [Flutter 的 iOS 开发环境说明](https://docs.flutter.dev/platform-integration/ios/setup)
