# 自定义封面 zoom 转场验证（2026-11-28）

## 结果

独立候选 `CustomZoom.swift` 已在 **iOS 27.2.1 和 27.3** 验证通过核心场景，保留封面从列表展开、返回时缩回同一封面的效果，同时消除了原生 zoom 在变速释放时的横移／封面缩回失步和标题栏交叠。

这不是 `ZoomNavigationTransition` 的修补，而是 `UINavigationController`＋`UIViewControllerAnimatedTransitioning`＋`UIPercentDrivenInteractiveTransition` 的替代实现。它证明自定义转场路线可行，但生产集成范围明显大于此前的配置候选，**尚未修改生产 App**。

## 最终实现

- 根据真实源封面在 container 中的 frame 计算详情 transform，push 展开、pop 缩回。
- 源封面留在下层，详情在进出时透明交接，避免黑块和露底。
- 根页大标题与详情标题／返回／分享栏各自属于页面，不再由系统导航栏单独执行另一套时序。
- 返回开始时隐藏详情栏，避免与大号列表标题交叠。
- 自定义左侧 30 pt `UIPanGestureRecognizer` 驱动 `UIPercentDrivenInteractiveTransition`；系统 `interactivePopGestureRecognizer` 不参与。
- `completionCurve = .easeInOut`、`completionSpeed = 1`，完成阶段不再由释放速度决定，减速→停顿→突然加速和极快释放都完整缩回。
- 返回途中允许列表交互；另一项点击记录为 `pendingItem`，当前转场结束后再 push，避免嵌套转场。脚本实际命中第 3 项。
- 取消返回时恢复详情 transform、alpha 和标题栏。

迭代记录保留：v1/v2 的系统 edge recognizer 未接受 HID；v3 改用公开 pan 后可触发，但仍有黑块和标题残留；v4–v7 逐项修正导航栏、源封面及透明交接；v8 增加返回途中点击排队。最终 v8 与 v7 的视觉路径相同，仅连续操作状态处理不同。

## 自动真机结果

两台均关闭 Reduce Motion，使用独立 Release 候选和合成封面。所有样本 RTP 0 缺包，实际命令、脚本及哈希保存在 ignored `native/dist/build252-custom-zoom-01/`。

| 场景 | iOS 27.3 | iOS 27.2.1 |
| --- | --- | --- |
| 封面展开＋连续变速缩回 | 通过，`custom-decel-v6-01` | 通过，`custom-enter-decel-ios2721-01` |
| 封面展开＋极快释放 | 通过，`custom-enter-fast-v7-01` | 通过，`custom-enter-fast-ios2721-01` |
| 交互返回中途取消 | 通过，`custom-cancel-v7-01` | 通过，`custom-cancel-ios2721-01` |
| 返回途中点击另一项 | 排队后打开第 3 项，`custom-return-tap-second-v8-02` | 排队后打开第 3 项，`custom-return-tap-ios2721-01` |
| 返回后立即滚动列表 | 通过，`custom-return-scroll-v8-01` | 通过，`custom-return-scroll-ios2721-01` |
| 进场中反向并点击另一项 | 最终打开第 3 项，`custom-enter-reverse-v8-01` | 最终打开第 3 项，`custom-enter-reverse-ios2721-01` |

**27.2.1 的全部场景均由自动 HID 完成，无需人工补触。** 自定义 pan 路径解决了此前系统专用 edge recognizer 不接受该设备快速 HID 注入的问题。27.3 同样使用自动 HID。

27.3 的关键 `custom-decel-v6-01` 为 550 帧，`custom-enter-fast-v7-01` 为 654 帧；27.2.1 的 `custom-enter-decel-ios2721-01` 为 670 帧，`custom-enter-fast-ios2721-01` 为 672 帧。取消、排队、滚动和反向样本的最终帧也逐一读回确认。

## 构建与证据

- 最终 unsigned：`88f3d9316baaad48490a03c87b17fb61ace6e8d79726d5b701c9c24722124880`
- 最终 signed：`7cedf4f4c19acba08b0cd835bfa0aa2b3637e67ed4071e042d85f240f2915637`
- `CustomZoom.swift` SHA-256：`e11a43f691072e98440fb90ed149346d4d48eaac7e2f1b9517c41ac286f9cf7b`
- `ZoomIsolationApp.swift` SHA-256：`0efc2a202a5488126f1cd92e5a5e258c0b233bd03f0f98f6111167132f2a3c30`
- 未签名 IPA 结构核验 PASS，独立 Bundle ID 和描述文件匹配两台设备。
- 源码：`native/Prototypes/ZoomIsolation/Sources/ZoomIsolation/CustomZoom.swift`
- 原始 RTP、全部帧、拼图、脚本和实际命令：`native/dist/build252-custom-zoom-01/`

27.2.1 的 RTP SHA-256：

- `custom-enter-decel-ios2721-01`：`841051b75e4742c5f78b34e7516a7fdfaafbb03f2e68f74d1ad66021f61faf51`
- `custom-enter-fast-ios2721-01`：`d58d173302c5f88e955ffd5bc67aee05a7fa4c7c2a09f8daa47bc169c1adb906`
- `custom-cancel-ios2721-01`：`48728f867b97dfd4bd548c057fa7b686e4a0534fe7aa282b289cc954fee6e733`
- `custom-return-tap-ios2721-01`：`af8330fa106e5060bc5c1848ef3e7924e87659e24b0a979877852bfcef1caa5d`
- `custom-return-scroll-ios2721-01`：`ed954d52c43da91c3be521336a02c310a787f88de9f10d72320baebda8d4ee7d`
- `custom-enter-reverse-ios2721-01`：`fa158c0ddd283d77a75bf5b27efce62a12de5e0da6c173780179ede66840fd1e`

## 生产集成边界与风险

候选可行不等于可以小补丁合入。生产目前由 SwiftUI `NavigationStack`、多种 `OnlineRoute`、原生 matched source、`NativeReturnObserver`、`BoundNavigationReturn` 和 tab 导航共同组成。将候选接入资料库至少需要：

1. 一个保留 SwiftUI 页面和真实封面 UIView 的导航适配层，不能直接复制合成 UIKit 页面替代业务。
2. 保留所有路由、深链、列表位置、返回代次和迟回回调归属，不能只保留 `pendingItem` 的最后一次点击。
3. 单独验证当前资料库 tab 返回、回顶／双击刷新、其他详情入口、阅读页、弹窗和进程恢复。
4. Reduce Motion、取消后再次进入、连续反向、源封面离屏及动态内容更新时的降级行为。

这些项目本轮均为 **NOT_RUN**。因此不能把当前候选描述为生产修复完成，也不应直接替换整个 `NavigationStack`。后续完成了资料库范围的独立适配。实际进入生产的全局自定义转场经用户反馈后整体撤回。 [SwiftUI hosting 探针](hosting-zoom.md) · [真实表格探针](real-library.md) · [生产候选撤回](production-build266.md)

27.2.1 已切回原 Eros Native 前台。生产 Build252、数据和源码未改，未提交或推送。
