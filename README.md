# ProCamera

ProCamera 是一款用 SwiftUI、AVFoundation、Vision 和 Core Image 构建的 iPhone 相机。它支持 AI 构图、拍照时的手动曝光控制，以及拍完后的本地调色。当前源码版本为 **0.4.1**。

## 功能

- 按设备能力切换物理镜头，拍摄 HEIF 或 Apple ProRAW（DNG）。
- 点击对焦、滑动调曝光、电子水平仪和拍摄诊断。
- AI 建议人像站位和镜头，用户确认后切换。Vision 在设备端判断人像是否对齐。
- 本地精修支持自然通透、日系胶片和电影感，提供原图对照和强度调节。精修以完整分辨率另存到相册，保留原片。
- 可选 AI 调参会显示曝光、色温和对比度等数值，支持还原默认。

## 运行

工程的最低部署目标为 iOS 17。本版本使用 Xcode 27.2 验证，建议使用支持目标设备系统版本的 Xcode。

用 Xcode 打开 `ProCamera.xcodeproj`，在 **Signing & Capabilities** 中选择自己的 Apple 开发团队并设置唯一的 Bundle Identifier，再选择连接的 iPhone 运行。详细步骤见[真机运行指南](README_运行指南.md)。

也可以创建本机文件 `ProCamera/Resources/LocalSigning.xcconfig`，为命令行和 Xcode 配置签名。示例中的两项需要替换为自己的值。

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
PRODUCT_BUNDLE_IDENTIFIER = com.example.procamera
```

如需在无签名环境中检查编译，可运行以下命令。

```sh
xcodebuild -project ProCamera.xcodeproj -scheme ProCamera \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

## AI 配置与照片处理

在 App 设置中填写兼容 OpenAI Chat Completions 的 Base URL、API Key 和视觉模型名称。开启本地 Mock 模式即可离线测试构图和调参流程。API Key 保存在设备的 Keychain 中。

拍照、人物对齐和精修渲染在设备上完成。使用在线模式时，「找位置」会发送取景画面的压缩图，「AI 智能调参」会发送所选照片的压缩图。两者都使用你配置的 API 服务。

## 许可证

本项目采用 [MIT 许可证](LICENSE)。
