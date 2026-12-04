# ProCamera

ProCamera 是一款用 SwiftUI、AVFoundation、Vision 和 Core Image 构建的 iPhone 相机。它支持 AI 构图、拍照时的手动曝光控制，以及拍完后的本地调色。当前源码版本为 **0.6.0**。

## 功能

- 按设备能力切换物理镜头，拍摄 HEIF 或 Apple ProRAW（DNG）。
- 点击对焦、滑动调曝光、电子水平仪和拍摄诊断。
- 取景界面可切换「人像 | 风景」模式。人像模式下，AI 建议站位和镜头，取景角标与人形剪影在对齐时变为翡翠绿并轻震，Vision 在设备端判断是否对齐。
- 剪影未锁定时，双指在屏幕任意位置都能缩放（0.25x ~ 1.8x），单指拖动并磁吸到中轴线和三分线，双击复位。底部毛玻璃浮条整合姿态切换、锁定、复位和清除，锁定后收起。
- 风景模式下，「AI 风景取景」会推荐焦段（0.5× / 1× / 2× / 5×）并自动切换物理镜头，可一键撤销，同时显示三分法、中心或对角线构图线和机位建议。手动选择的焦段始终优先。
- 本地精修支持自然通透、日系胶片和电影感，提供原图对照和强度调节。精修以完整分辨率另存到相册，保留原片。
- 精修页可在「风格」与「微调」之间切换。微调页用精密刻度尺和图标滚轮调整曝光、高光、阴影、对比度、黑点、色温、色调、自然饱和度、饱和度、锐度、清晰度、暗角和颗粒；识别到人像时增加人像提亮和背景压暗，ProRAW 照片再解锁 RAW 亮度降噪、色彩降噪和局部动态范围。微调实时预览，长按画面对比原图，双击图标单项归零。
- AI 调参返回的风格和参数会直接填进微调滑块，可以在此基础上继续调整，「还原」恢复默认。照片会带入拍摄时的人像或风景模式，精修页也可手动切换。
- 设置页可分别填写人像和风景/静物的审美偏好。每次保存精修图，App 都会在本机记下场景、是否 ProRAW、风格和最终保留的全部非零微调参数（最多 30 条）。AI 调参会参考对应偏好和同场景最近 3 条记录，记忆可在设置中清空。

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

拍照、人物对齐和精修渲染在设备上完成。使用在线模式时，「找位置」会发送取景画面的压缩图，「AI 智能调参」会发送所选照片的压缩图。「AI 风景取景」同样发送取景画面的压缩图。AI 调参还会附带当前场景模式、你填写的审美偏好，以及同场景最近 3 条成片的完整微调参数。这些请求都使用你配置的 API 服务。审美偏好和修图记忆只保存在本机。

## 许可证

本项目采用 [MIT 许可证](LICENSE)。
