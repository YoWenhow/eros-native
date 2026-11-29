# 交接回原项目主线模型：Build252 冻结与调查修复记录

**归档说明（2026-11-30）。** 下文保留 Build271 撤回后冻结 Build252 时的交接。随后用户仅恢复列表拖动修复，Build272 已在 iOS 27.3 通过该项真机验收。封面缩回和标题交叠继续挂起。 [当前交接](../../06-model-handoff.md#phase2-build252-return-scroll-mainline-handoff) · [Build272 验收](../build252-release-manual-repro-01/mainline-return-scroll.md#phase2-build272-device-acceptance)

你是 Eros Native 原项目主线模型。先只读本文、根目录 AGENTS.md 和下列证据，不要修改源码、连接设备、构建、签装或恢复数据。用户已经决定：**暂停画廊详情返回问题的进一步调查和修复，保持 Build252。**

## 一、权威环境与当前基线

- 权威仓库：WSL Debian `./`
- 分支：`codex/ios27-native`
- HEAD：`4508be0dbc35cdf8488b7caed43c20a972acff1f`
- Windows 交付镜像：`./`
- 生产源码已恢复 Build252，746 项冻结输入已逐文件 SHA-256 核对一致。Build270–271 的 DEBUG 遥测和 Build271 功能候选均已从当前生产源码撤回；**Build271 修复没有合入主线，不能认为 Build252 已包含“返回后立即滑动”修复。**
- 原签名 Release252 IPA SHA-256：`49819371c78922207956f732e0b282c97110ac1ba7d41584921dab109aa8cac5`
- 用户声明两台设备均保持/回归 Build252。iOS 27.2.1 暂不再作为测试库，禁止联系、安装或诊断；iOS 27.3 已回归 Build252。不要根据最后一次代理读回的 DEBUG271 推断当前设备，也不要为复核而连接设备。
- 工作树还有其他任务的文档修改、未跟踪 `native/Prototypes/ZoomIsolation/` 和历史证据，全部保留。禁止 reset、checkout、批量覆盖、提交或推送。

## 二、开工必读

按顺序阅读：

1. 根目录 `AGENTS.md`
2. `docs/ios27-native/phase-2/06-model-handoff.md` 顶部最新交接
3. `docs/ios27-native/phase-2/STATUS.md`
4. 本文
5. `docs/ios27-native/phase-2/evidence/build252-release-manual-repro-01/production-build266.md`
6. 同目录 `reacceleration.md`、`zoom-isolation.md`
7. ignored `native/dist/build270-return-scroll-diagnosis-01/runtime/FORMAL.md`
8. ignored `native/dist/build271-viewport-drag-release-01/VERIFICATION.md`
9. 同目录 `final-readback/runtime-review.json`

ignored 原始 RTP、PNG、HID 时钟、NativeUITrace、命令、退出码和哈希均保留，不得清理或复制到 Git。

## 三、从接手至今的调查和修复时间线

### 1. Build252 两项问题与 Build266–269 否决

原 Build252 有两项独立问题：

- 快速/变速右滑返回时，系统封面 zoom 异常加速、末段未完整缩回封面，顶部标题区露底/交叠。
- 正常返回资料库后，列表不能立即滑动。

Build266–269 曾用全局自定义导航 animator、percent-driven 手势和 transform 调整尝试修复。用户否决：返回过快、缩放不完整，而且文件夹返回根页动画及右滑手势丢失。该全局方案已整体撤回。不得重新接入 CoverZoomTransition、全局 UINavigationController.delegate、自定义全栈 pan/animator、crossFade、横移、遮罩或固定等待。

### 2. 第一处 zoom 问题的证据边界

独立 `native/Prototypes/ZoomIsolation` 只用公开 SwiftUI NavigationStack、matchedTransitionSource、原生 `.zoom` 和系统导航标题，在 iOS 27.2.1 和 27.3 均复现同类异常；最小 UIKit 表格也复现。Eros 业务代码、NativeReturnObserver、LibraryFeedTable 和视口租约不是必要条件。

可表述为“系统 interactive zoom 的速度/完成时序与导航栏、scroll-edge 合成参与”，不能进一步宣布纯系统 bug 或臆测具体私有实现。App 的导航结构可能影响表现，但不是必要触发条件。公开 zoom API 没有已验证的末段速度控制。保留最小工程作为 Apple 反馈材料，**本轮不再继续调查或修复第一处问题。**

### 3. Build270：第二处问题的正式同帧证明

以原 Build252 行为为基线，仅增加 DEBUG 遥测和单调时间对齐。RTP 访问单元与 HID 报告记录主机 `monotonic_ns`，HID 报告时间与 App 的 `UITouch.timestamp`/`ProcessInfo.systemUptime` 配对；保留首个 HID 暖机偏差并单独报告拟合误差。

同一已下载封面、同一 `firstRow=6`、Reduce Motion=False 下：

- 触摸已进入真实表格，交互和滚动均启用，pan 正常进入拖动。
- 立即组首次用户 offset `1207.666667` 被 `navigationViewport` 写回 `1187.333333`，共 16 次重写。
- 真实 completion 后对照组 0 次重写，首次 offset 正常生效。
- 严格配对两组保存 offset 相差 `3.666667 pt`，已记录，未伪装成逐点完全一致。

直接机制是：**视口租约在真实 UIKit 返回完成前覆盖了已经进入表格的首次用户拖动。** 没有证明提前 path 提交是充分根因，也没有把问题归因于 inset、owner 禁用或单纯系统行为。

### 4. Build271：局部候选与用户验收

唯一功能变化是在 `LibraryFeedTableController.scrollViewWillBeginDragging` 的真实用户拖动边界清空现有 `navigationViewport` 和 `scheduledViewportRestore`。不设置新 offset、不用固定等待、不改 path 提交、返回代次、系统导航或 animator。

候选立即组 offset `1187.666667→1208`，0 次重写；完成后组也正常。自动矩阵覆盖在线/下载封面、正常/极快/变速、取消、另一项、进场反向、tab 返回/回顶/双击刷新/下拉刷新、历史、收藏空态、评论、标签搜索、阅读器、下载文件夹按钮/边缘手势及 Reduce Motion。无效 HID、网络空态和未达路由的样本均已排除。

**用户随后明确确认“返回后不能立即滑动的问题得到了解决”。** 但用户同时确认第一处系统 zoom 问题仍存在，并决定暂停后续工作、保持 Build252。因此 Build271 是已验证的局部候选证据，不是当前主线代码。

### 5. 构建、签装和数据边界

- Build271 Debug unsigned：`49cb6c89efe2159f29cb655eb7305bcdc0ea518b1a94d310829c0cbed93d415e`
- Build271 Release unsigned：`07dd9491c2b690797fe68d3b11d00cb868b9d2bc182b3a851ba68c5843c4ffb6`
- Build271 DEBUG signed：`8dda185245fea76ff034abbaeb80309a7529303c8e15ce81fc0e031993bf6e85`
- 8 项 BoundNavigationReturnTests 通过；Build270 完整 ErosServices 为 468 项 XCTest（1 项跳过）及 209 项 Swift Testing 通过。
- Build270→271 安装时，102,537 个持久路径、102,030 个下载路径、64 个下载样本、数据库和偏好均一致；5 个 SQLite 检查通过，下载库为 1,613 任务、102,052 页、10 文件夹。
- 场景后缺失路径为 0；新增 53 项均为 `PreviewBitmaps-v1/*.rgba` 预览缓存。偏好因正常站点切换改变，EH 已恢复；历史数据库字节因正常浏览变化。
- 上述是当前候选安装基线，不是最初 Build184 恢复备份计数。不要据此重跑恢复、owner 迁移或数据清理。

原始 Build184 备份位于 `native/dist/phase2-polish-20261121-01/device-184-01/before-02`，保持不动。RestoreProbe 临时文件夹记录如仍存在，不得当用户下载数据、不得重绑任务、不得绕过不可变身份触发器或自行清理。

## 四、当前决定与后续约束

- 停止两处问题的继续调查和修复，保持 Build252。
- 不连接或操作 iOS 27.2.1；27.3 已回归 Build252，也不再继续测试。
- 不重装 Build271，不重新接入其功能变化，除非用户未来明确重新授权。
- 不构建、签装、恢复、迁移、提交、推送或发布。
- 保留原始证据、最小隔离工程和其他任务改动；不要把 ignored 私有数据写入 Git。
- 本次仅恢复 Build252 源码、更新文档并同步明确文件到 Windows 镜像。没有提交或推送。

请先阅读并复述你理解的“已证实、未证实、已撤回、用户已验收、当前冻结”边界。除非用户之后给出新指令，否则不要继续任何调查、修复或设备动作。
