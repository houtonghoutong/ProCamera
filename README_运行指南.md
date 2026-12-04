# ProCamera — 零基础运行指南

> 目标设备：iPhone 16 Pro Max（iOS 17 或更新）
>
> 开发环境：Mac + 支持目标设备系统版本的 Xcode。项目概览见 [README](README.md)。

---

## 第一步：打开工程

1. 在 Finder 里进入 `ProCamera/` 文件夹。
2. 双击 **`ProCamera.xcodeproj`**，Xcode 会自动打开工程。

---

## 第二步：配置签名（必须做，否则无法装到真机）

> 只需做一次，之后每次运行不用重复。

1. Xcode 左侧文件列表顶部，点击蓝色图标 **ProCamera**（工程根节点）。
2. 中间区域点击 **TARGETS → ProCamera**。
3. 点击顶部标签 **Signing & Capabilities**。
4. **Team** 一栏：点击下拉菜单，选择你的 Apple ID（如果没有，点 "Add an Account…" 登录你的 Apple ID，免费账号即可）。
5. **Bundle Identifier** 建议改成 `com.你的名字.procamera`（防止和别人冲突），直接点击修改即可。
6. 确认 **Automatically manage signing** 已勾选（默认已勾选）。

---

## 第三步：连接 iPhone 并运行

1. 用数据线把 iPhone 16 Pro Max 连接到 Mac。
2. iPhone 上弹出"信任此电脑？"→ 点**信任**，输入 iPhone 密码。
3. Xcode 顶部中间的设备选择栏：点击，选择你的 **iPhone 16 Pro Max**。
4. 点击左上角 **▶ 运行按钮**（或按 `⌘R`）。
5. Xcode 会编译并自动安装到 iPhone，首次大约等 1–2 分钟。

> **首次运行提示"无法打开，因为开发者未受信任"**
>
> 在 iPhone 上：设置 → 通用 → VPN 与设备管理 → 找到你的 Apple ID → 点"信任"→ 再重新打开 App。

---

## 第四步：授权相机和相册

App 首次启动会弹出两个权限请求：
- **相机**：点"允许"
- **相册**：点"允许"

如果不小心点了"不允许"，请前往：设置 → ProCamera → 分别开启相机和照片权限。

---

## 功能快速上手

| 功能 | 操作 |
|------|------|
| 切换镜头 | 点屏幕底部 **0.5× / 1× / 2× / 5×** 按钮 |
| 拍照 | 点中间大圆白色快门按钮 |
| 切换 HEIF / ProRAW | 点右上角齿轮 ⚙️ → 开关 |
| 查看诊断（ISO/焦距等） | 点左上角"诊断 ▶"展开面板 |
| 寻找人像站位 | 点快门右侧的**找位置**按钮，AI 会在画面上绘制人形剪影 |
| 回看与精修 | 点快门左侧的缩略图。选择风格和强度后，可将精修图另存到相册 |
| 点击对焦与曝光 | 点取景画面选择对焦点，再上下滑动调整曝光 |
| 调整剪影位置 | 单指拖动，双指捏合缩放 |
| 锁定剪影 | 点**锁定位置**按钮；人走进来时剪影变绿 + 轻震提示拍照 |
| 配置 AI API | 设置页 → 填入 API Base URL / Key / Model Name |
| 无 API Key 测试 | 设置页 → 开启"使用本地 Mock 模式" |

---

## 电脑端构图测试脚本（可选）

```bash
# 安装依赖
pip3 install openai pillow

# 用 Mock 模式测试（无需 Key）
python3 scripts/test_placement.py 你的风景照.jpg --mock

# 用真实 API 测试
export OPENAI_API_KEY=sk-...
python3 scripts/test_placement.py 你的风景照.jpg
```

输出会在同目录生成 `*_result.jpg`，框出建议的人像站位。

---

## 常见问题

**Q: 编译失败，提示 Signing 错误**

A: 确认第二步的 Team 已选择你的 Apple ID，Bundle Identifier 已修改为唯一值。

**Q: App 装上去秒退**

A: 检查相机权限是否已授权（设置 → ProCamera → 相机）。

**Q: 点"找位置"没有剪影出现**

A: 检查网络，或在设置里开启"使用本地 Mock 模式"。

**Q: 5× 拍照没有反应**

A: 确认 iPhone 已对准被拍物体（长焦最近对焦距离约 60cm）。

---

## 工程结构说明

```
ProCamera/
├── ProCamera.xcodeproj/         ← 双击打开
├── ProCamera/
│   ├── Sources/
│   │   ├── Camera/
│   │   │   ├── CameraManager.swift      ← 相机会话、镜头切换、拍照管线
│   │   │   └── CameraPreviewView.swift  ← AVCaptureVideoPreviewLayer
│   │   ├── Silhouette/
│   │   │   ├── SilhouetteModels.swift   ← 数据模型
│   │   │   ├── SilhouetteOverlayView.swift ← 人形剪影绘制
│   │   │   └── VisionTracker.swift      ← 端侧人体检测 + IoU 计算
│   │   ├── API/
│   │   │   └── PlacementAPIClient.swift ← 多模态 API 调用 + Mock
│   │   ├── Settings/
│   │   │   └── SettingsView.swift       ← 设置页
│   │   ├── Retouch/                     ← 端侧精修渲染与调参
│   │   └── Views/
│   │       ├── ProCameraApp.swift       ← App 入口
│   │       ├── ContentView.swift        ← 权限门卫
│   │       ├── CameraView.swift         ← 主界面
│   │       ├── PhotoGalleryView.swift   ← 看图与精修界面
│   │       └── DiagnosticsPanel.swift   ← 诊断面板
│   └── Resources/
│       ├── Info.plist                   ← 权限描述（中文）
│       └── ProCamera.entitlements
└── scripts/
    └── test_placement.py                ← 电脑端构图 Prompt 测试脚本
```
