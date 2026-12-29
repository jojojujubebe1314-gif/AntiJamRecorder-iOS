# 清音录音 iOS 2.3

基于 Android 2.3 的录音与保全流程移植，使用 SwiftUI、AVFoundation 和 CryptoKit。工程包含 iPhone、iPad App 和 XCTest 单元测试，最低系统为 iOS 16。源码使用 Swift 5.9 工具链可支持的语言特性，建议使用 Xcode 15 或更新版本。

## 打开并运行

1. 在 Mac 上克隆仓库，打开根目录中的 `AntiJamRecorder.xcodeproj`。首次使用 Xcode 时，按提示完成初始化并安装 iOS 模拟器运行时。
2. 选择共享方案 `AntiJamRecorder` 和一个 iPhone 模拟器，按 ⌘R 构建和运行，按 ⌘U 运行测试。工程只使用系统框架，首次构建无需下载第三方依赖。
3. 真机运行时，在 App target 的 **Signing & Capabilities** 保持 **Automatically manage signing** 开启，选择你的 Team。预填标识符为 `com.clearvoice.recorder.iospreview`。若 Team 无法注册该标识符，修改 App 的标识符，并将测试 target 的标识符设为相应的 `.tests` 后缀。
4. 连接 iPhone 或 iPad，在 Xcode 中选择设备。按系统提示启用开发者模式、完成配对，再按 ⌘R。首次点击录音时，允许应用访问麦克风。

也可以在 Mac 终端从项目根目录运行以下命令。脚本会列出工程方案，在可用 iPhone 模拟器中运行单元测试，并清理自己的临时构建目录。指定模拟器时可在命令末尾传入 UUID。

```bash
bash Tools/check-mac.sh
```

[Xcode 系统要求](https://developer.apple.com/xcode/system-requirements/) · [在设备上启用开发者模式](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)

## GitHub Actions

仓库包含手动触发的 Xcode 构建与 XCTest 工作流。具备仓库写入权限的维护者可以从 **Actions → iOS 模拟器编译与测试 → Run workflow** 启动。通过后可下载 iOS 模拟器 App，操作见[云端编译说明](云端编译.md)。

## 录音、恢复和核验

- 支持录音、暂停、继续、标记、结束和分段回放。录音记录中可查看音频线路变化、中断和保存事件。人声试听使用临时语音频带滤波，分享和存证使用原始音频。
- 录音已启动且设备允许时，应用能在锁屏或退到后台后保持录音。iOS 来电、音频线路变化、音频服务重置或终止应用可能中断录制。重新打开时应用检查未完成会话，保留原始残件并尝试恢复完整 PCM 帧。未从麦克风收到的音频无法恢复。
- 录音及存证保存在应用容器。录音详情提供本地 SHA-256 核对和 ZIP 导出，可用系统分享菜单保存到「文件」。独立验证脚本为 `Tools/verify_export.py`，见[证据说明](Docs/证据说明.md)。
- 存证时间为设备时钟提供的 UTC 时间。该版本的范围包括本地录音与保全、人声频带试听和内容核对。Android 版的 AI 降噪全套功能、在线 RFC 3161 可信时间戳及旧数据导入待后续移植。

## 真机验收

- 录制一小段口播，暂停、继续并标记。停止后核对实际回放、分段、时长和事件。导出证据 ZIP，再用电脑上的脚本核验。
- 录音中锁屏和解锁，确认前后声音。用来电或外部音频设备切换验证中断与恢复行为。模拟器用于界面及单测，麦克风线路、后台行为和录音声音在真机验收。
- 使用测试录音，在录音过程中终止应用并重新打开，确认已写入的音频是否可播放、恢复状态是否合理，以及原始录音残件仍在。

## 提交到仓库前

XCTest 使用测试代码生成样本。提交前检查暂存清单，发布所需的工程、源码、图标、测试、工具和文档即可。个人 Xcode 设置、签名凭据、令牌、真实录音和存证包应保存在仓库之外。

## 许可证

本项目采用 [MIT 许可证](LICENSE)。
