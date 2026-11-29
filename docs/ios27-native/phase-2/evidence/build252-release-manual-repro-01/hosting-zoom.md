# 资料库 SwiftUI hosting 适配探针（Build253–263，2026-11-28）

## 原生产恢复确认

- iOS 27.3 设备已读回生产 **Eros Native 0.20 Build252**，Bundle ID 与开发签名身份匹配，并已切回生产 App 前台。
- 隔离 App 为独立 `org.erosnative.zoomprobe`，不是生产覆盖安装。
- 后续探针按文档逐版递增 `CFBundleVersion`，未复用旧构建号。

## 最终结果

**Build263 的资料库 SwiftUI hosting 适配探针在 iOS 27.2.1 上通过核心场景及 Reduce Motion 附加组。**

列表和详情仍由 SwiftUI／`UIHostingController` 承载。封面直接由 `UIViewRepresentable` 复用 UIKit `CoverView`，自定义 UIKit 导航据此取得真实封面 frame，再执行 percent-driven 展开／缩回。没有改成 UIKit 业务列表，也没有依赖 representable 外观回调或 accessibility 查询来猜测封面位置。

最终视觉结果：封面完整展开和缩回、无横移末段、无封面交接黑块、无标题栏交叠。开启 Reduce Motion 后仅做透明度转场，不执行缩放。

## 核心自动验收

核心样本位于 ignored `native/dist/build262-library-hosting-01/runtime/`，全部 RTP 0 缺包，全部操作由自动 HID 完成。

| 场景 | 样本 | 帧数 | 结果 |
| --- | --- | ---: | --- |
| 连续变速返回 | `hosting-decel-01` | 582 | 完整缩回真实封面 |
| 展开＋极快释放 | `hosting-enter-fast-01` | 638 | 通过，末段时序稳定 |
| 交互返回中途取消 | `hosting-cancel-01` | 648 | 详情与标题栏完整恢复 |
| 返回途中点击另一项 | `hosting-return-tap-01` | 581 | 排队后打开第 3 项 |
| 返回后立即滚动 | `hosting-return-scroll-01` | 582 | 立即可滚动，列表结构未重置 |
| 进场中反向并点击另一项 | `hosting-enter-reverse-01` | 624 | 最终打开第 3 项，无嵌套转场错误 |

Reduce Motion 附加样本位于 `native/dist/build263-library-hosting-01/runtime/hosting-reduce-motion-decel-02`，682 帧、RTP 0 缺包。设置进程在录像期间保持运行，读回 `REDUCE_MOTION = True` 后采样，画面为透明度交接。完成后显式恢复并读回 `False`。

实际命令、脚本和每个样本的 SHA-256 均保存在各自 `runtime/`。最终设备读回：探针 **0.20 Build263**，生产仍为 **0.20 Build252**，并已切回生产前台。

## 逐版修正链

| Build | 修正与结果 |
| --- | --- |
| 253 | 初版 hosting；源封面标记未注入，push 被 animator 拒绝。 |
| 254 | 按生产 `LibraryFeedHostedRow` 方式转发完整 `EnvironmentValues`。 |
| 255–256 | 增加 open／注册诊断；确认按钮正常，源封面标记未注册。 |
| 257 | 创建时立即注册，仍受 representable 外观回调限制。 |
| 258 | 改用公开 `accessibilityIdentifier` 查找，未解决普通 UIView 映射。 |
| 259 | 改用 `UIAccessibilityElement` 几何，仍不足以稳定取得源封面。 |
| 260 | **封面本身改为 `UIViewRepresentable` 直接桥接，首次成功展开／缩回。** |
| 261 | 尝试在 `viewDidAppear` 恢复详情栏透明度，仍缺布局高度。 |
| 262 | 显式 44pt 标题栏高度，核心场景全部通过。 |
| 263 | 增加 Reduce Motion 透明度路径，附加组通过。 |

失败版本保留原始日志，不将未触发或接线错误样本计作通过。`transitionLogger` 的诊断输出仅存在于独立探针。

## 最终构建与源码

- unsigned：`0de428a6d7b8440df2e1dd67c8866eb58446c0cf9d8452227ec83a3a562099f7`
- signed：`03f607dbf5d4fcfe406f01acecf2304e3e55f7e03046eae890938bf3cd8062de`
- `ZoomIsolationApp.swift`：`3850c1e173b31dbfe6515fbe87c9f3564fb1a3ce5d889a218688d1e6db58e161`
- `CustomZoom.swift`：`3f76eafde69dabf9a268ea20ec7a1a3e183881c483e6c94702b0578e203bac9d`
- `HostedZoom.swift`：`cac0875caebd658aee191490d8bf646270497a68e8936b3c5027f3ff7008bc30`
- 未签名 IPA 结构核验 PASS，独立 Bundle ID、签名身份和描述文件匹配。

## 生产集成边界

本轮验证的是资料库范围的 SwiftUI hosting 适配，不是生产修复完成。以下仍为 **NOT_RUN**：

- 真实 `LibraryFeedTable`、CompactGalleryRow 和业务封面加载／离屏更新。
- 全部 `OnlineRoute`、深链、其他详情入口和进程恢复。
- 当前资料库 tab 返回、回顶、双击刷新、阅读页及弹窗。
- `NativeReturnObserver`、`BoundNavigationReturn` 和迟回回调的代次保护。
- 生产 Debug／Release 构建、签名安装、数据读回和用户交互验收。

下一步若继续，应只把真实资料库封面接入同类 `UIViewRepresentable` 锚点，同时保留生产路由、列表位置和返回代次保护。不能用本轮合成列表直接替换生产 `NavigationStack`。

生产源码、数据和原 Build252 未改，未提交或推送。
