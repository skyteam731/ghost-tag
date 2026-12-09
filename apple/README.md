# 鬼抓人 · Apple 客户端

## macOS 13 或更新版本

运行已经打包的 `GhostTagGM.app`，或在本目录执行 `./build-macos.sh` 后打开 `.build/GhostTagGM.app`。本地构建依赖 Swift 6 的 Apple Command Line Tools。命令默认构建本机架构。使用 `ARCHS="arm64 x86_64" ./build-macos.sh` 可构建通用包。

填写游戏服务器的 HTTPS 根地址和服务器配置的主持密钥。创建房间后，将服务器地址和房间码提供给玩家。选择「打开已有房间」可重新进入房间。应用会在钥匙串保存主持密钥。任务牌、审核及公告可从侧边栏切换。

## iOS 16 或更新版本

用 Xcode 16 或更新版本打开 `iOS/GhostTagPlayer.xcodeproj`，选择 `GhostTagPlayer` scheme 和 iPhone 模拟器。要运行在自己的 iPhone 上，在目标的 Signing & Capabilities 中选定开发团队，再构建并运行。项目是 SwiftUI 原生客户端，不依赖第三方包。

在加入页填写相同的服务器 HTTPS 根地址、房间码和昵称。玩家登录凭据存在钥匙串中，未提交的回答和压缩照片保存在当前玩家的本机草稿中。通过系统选图器附加照片只是可选步骤。

## 本机调试

Mac 用 `CONFIGURATION=Debug ./build-macos.sh` 生成 `.build/GhostTagGM-Debug.app`。Xcode 的 Run 默认为 Debug。Debug 可使用 `http://localhost`、`http://127.0.0.1` 或 `http://[::1]` 加端口。Release 使用受系统信任的 HTTPS。
