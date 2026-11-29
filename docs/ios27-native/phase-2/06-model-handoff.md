# 后续实现模型的工作规则

<a id="phase2-build252-return-scroll-mainline-handoff"></a>

## 最新交接 · Build272 列表滚动真机验收（2026-11-29）

主线基于 Build252 接回 Build271 已验收的局部行为。`LibraryFeedTableController.scrollViewWillBeginDragging` 同步清空 `navigationViewport` 和 `scheduledViewportRestore`。8 项导航返回回归及 Debug／Release IPA 验证通过。

原配对 iOS 27.3 设备已从 Build252 同身份覆盖至 Release Build272。安装前后及只读复核的数据核对通过，已记录容器 UUID 变更。用户在 iOS 27.3 真机确认，从画廊详情返回后可以立即滑动列表。封面缩回和标题交叠继续挂起。 [二期状态](STATUS.md#phase2-build252-return-scroll-mainline) · [交付与证据](evidence/build252-release-manual-repro-01/mainline-return-scroll.md)

<a id="phase2-build252-freeze-handoff"></a>

## 历史交接 · 停止调查并保持 Build252（2026-11-29）

用户已确认 Build271 解决“返回后不能立即滑动”，但原快速/变速返回的系统 zoom 问题仍存在。用户决定暂停两处问题的继续调查和修复，保持 Build252；iOS 27.2.1 暂不再作为测试库，iOS 27.3 也已回归 Build252。冻结时的 746 项生产输入已逐文件 SHA-256 核对与 Build252 一致，Build270 DEBUG 遥测和 Build271 功能候选均已撤回，**Build271 修复未合入主线**。保留 ignored 原始证据、最小隔离工程和其他任务修改；不连接设备、不构建、签装、恢复、迁移、提交或推送。完整时间线、证据入口和主线提示词见[交接文档](evidence/build271-viewport-drag-release-01/HANDOFF.md)。未提交或推送。

<a id="phase2-build271-viewport-drag-handoff"></a>

## 历史交接 · Build270 同帧证据与 Build271 局部视口租约候选（2026-11-29）

权威 WSL 分支 `codex/ios27-native`、HEAD `4508be0d`。Build270 在同一已下载封面、同一列表行与 Reduce Motion=False 下取得正式同帧证据：真实表格已接收拖动、交互/滚动启用，但 `navigationViewport` 在 UIKit completion 前把首次用户 offset 写回保存值；真实完成后的对照无重写。Build271 只在 `scrollViewWillBeginDragging` 清空现有视口租约及待执行恢复，不改 path 提交、返回代次、系统导航、手势或 animator。27.2.1 自动核心、在线/下载封面、取消、另一项、文件夹按钮/边缘手势、tab/刷新、历史/收藏/评论/搜索/阅读器及 Reduce Motion 均取得有效样本；无效 HID/空态样本不计通过。当时设备为原签名身份 DEBUG271，签装与数据读回通过；运行后仅新增预览缓存及正常偏好/历史变化，下载路径与 64 样本一致。随后用户确认第二项解决，但第一处系统 zoom 未改；最终按用户决定停止并恢复 Build252。 证据：Build270 正式基线 · Build271 验证。未提交或推送。

<a id="phase2-build252-interaction-handoff"></a>

## 历史交接 · Build266–269 否决与原 Build252 恢复（2026-11-29）

权威源码位于 WSL Debian 的 ./，分支 codex/ios27-native，交接提交为 4508be0d。Build266–269 的全局导航适配已被用户否决：Build269 返回过快且缩放不完整，文件夹返回根页动画和右滑手势丢失。生产 `native/` 已逐文件精确撤回，差异为零；27.2.1 已恢复原签名 Release252，保留已恢复的 Build184 数据及 owner 会话映射，安装读回和原文件夹手势／动画复核通过。后续不得替换全局导航、牺牲其他路由动画或手势，也不得用旧自动样本宣称完整。该轮未找到符合要求的封面缩回修复。[证据与回退](evidence/build252-release-manual-repro-01/production-build266.md) · [二期状态](STATUS.md)

### 原签名 Build252 的两项真机问题与证据

用户已恢复原签名 Release252 并手动复现两项问题：快速右滑返回时动画加速、末段未完整缩回封面，且顶部标题区可见底层内容与标题交叠；正常返回后列表不能立即滑动。有效样本 `release252-manual-04` 为 1087 帧，`release252-manual-05` 为 834 帧，均 RTP 0 缺包。两次快速返回的短末段约 100 ms；第二段在录制开始约 11.7 秒后才首次出现可见滚动，但录制起点晚于返回，不能把它写成完整阻塞时长。[完整帧号、证据边界和代码链](evidence/build252-release-manual-repro-01/README.md)

早期调查首先验证了一条共同时序假设。`NativeReturnObserver` 在真实完成前提交 path，且提交禁用动画；`LibraryFeedTable` 的视口租约仍在滚动回调中恢复保存的 offset，直到源页、inset 与 coordinator 条件满足。这可能同时解释末段截断、标题交叠和“看似返回但仍不能滑”。后续 Build270 证实了视口租约覆盖首次拖动的直接机制。封面失步和标题交叠在独立最小工程也能复现，提前提交 path 的归因仍未证实。不得删除默认封面 zoom、列表位置或返回代次保护，也不能用 crossFade、固定等待或额外遮罩代替根因验证。

曾实施 scoped 方案：仅交互式返回暂缓提前 binding，非交互返回保持即时提交；完成前新 push 先结算 pending return；提交不再禁用动画；用户拖动即释放视口租约。它通过了部分导航状态测试，但后续用户提供的“减速→停顿→突然加速”和近右侧极快释放条件稳定复现横移、未完整缩回封面及标题交叠，因此不能视为根因修复。350ms 动画提交同样未通过，相关源码均已撤回，实机恢复原签名 Release252。[稳定正样本、失败方案和边界](evidence/build252-release-manual-repro-01/reacceleration.md)

此前同 Debug 二进制的 zoom／crossFade A/B 未抓到目标顶部材质正样本，只证明 zoom 会改变 Backdrop 几何而 crossFade 保持恒定。crossFade 已确认不符合用户交互要求，诊断探针已从正式源码移除。实机已恢复原签名 Release252；scoped 与 350ms 候选均已撤回，未作为正式修复合入。安装及恢复过程中均保持原签名身份，106,849 个下载路径、SQLite 和抽样数据读回通过。A/B 原始证据在 WSL ignored `native/dist/build252-detail-crossfade-probe-01/runtime-review.json`，最终核验见[验证汇总](evidence/build252-release-manual-repro-01/verification.json)。

2026-11-28 已在另一台 **iOS 27.2.1（24B156）** 设备安装与原机完全相同的签名 Release252（SHA-256 `49819371…cac5`），关闭 Reduce Motion 后由用户手工完成变速返回。30 秒、1,195 帧、RTP 0 缺包的 `manual-decel-01` 中，5 次有效返回均出现横移／封面缩回失步及标题栏交叠、露底。该结果排除“仅 iOS 27.3 独有”，支持系统 zoom／UIKit 合成参与，但仍不能隔离 App matched source 和导航结构，不能宣布纯系统 bug。自动 HID 未触发样本不计作阴性证据。详见[iOS 27.2.1 对照](evidence/build252-release-manual-repro-01/ios2721-comparison.md)。

随后独立完成 `native/Prototypes/ZoomIsolation`：只用公开 SwiftUI `NavigationStack`、封面 matched source、`.zoom` 和系统导航标题，不含 Eros 生产依赖、返回观察器、显式 scroll-edge、视口租约、网络或 Tab。**该最小工程在 27.2.1 与 27.3 均复现同类横移／封面缩回及标题栏失步；27.3 的极快 HID 和减速→停顿→加速 HID 都取得正样本，automatic 对照为普通左右转场。** 无 Eros 自定义表格和返回逻辑的最小样本仍能复现。最小 UIKit 表格也复现。证据支持系统 interactive zoom 的时序与导航栏、scroll-edge 合成参与，纯系统归因和具体私有实现仍未证实。详见[最小隔离工程](evidence/build252-release-manual-repro-01/zoom-isolation.md)。

保留 zoom 的修复候选也已逐项复测：root hard-edge、根页＋详情 hard-edge、inline-title、60 Hz 及 hard-edge＋inline-title 均仍复现，未找到可送入生产的最小修复。该轮未验证可用的公开末段速度或完成时机控制。上述无效配置和私有手势路线已结束排查。详见[保留 zoom 的候选验证](evidence/build252-release-manual-repro-01/zoom-fix-candidates.md)。

自定义转场候选 `CustomZoom.swift` 已在两台系统完成自动 HID 验证：封面展开／缩回、极快及变速返回、取消、返回途中打开另一项、立即滚动和进场中反向后打开另一项均通过。27.2.1 的全部场景无需人工补触。它使用 UIKit percent-driven transition、固定完成时序、页面内导航栏和 pending item 队列，**不是生产修复完成**；SwiftUI hosting、完整路由、tab、BoundNavigationReturn 和 Reduce Motion 集成仍为 NOT_RUN。详见[自定义封面 zoom](evidence/build252-release-manual-repro-01/custom-zoom.md)。

随后完成资料库范围的 SwiftUI hosting 适配探针，逐版递增到 **Build263**。最终列表和详情仍由 SwiftUI 承载，封面直接由 `UIViewRepresentable` 复用 UIKit CoverView，避免依赖外观回调或 accessibility 猜测几何。27.2.1 的自动 HID 核心场景与 Reduce Motion 透明度附加组均通过，27.3 已确认恢复原生产 Build252 前台。真实 LibraryFeedTable、全部路由、tab 和 BoundNavigationReturn 生产集成仍为 NOT_RUN，不能把探针通过写成正式修复。详见[SwiftUI hosting 适配](evidence/build252-release-manual-repro-01/hosting-zoom.md)。

继续接入生产 `LibraryFeedTable`、`LibraryTabActions` 和真实视口租约，版本递增到 **Build265**。Build264 发现 pendingItem 在 `didShow` 内遇到非空 transitionCoordinator 而滞留，Build265 改为下一主线程轮次提交后，核心转场、取消、另一项、立即滚动、tab 返回／回顶／刷新、反向及 Reduce Motion 全部自动通过。生产源文件保持原样并逐哈希核对。真实网络内容、全部路由、BoundNavigationReturn 和生产签装仍未验证。详见[真实 LibraryFeedTable](evidence/build252-release-manual-repro-01/real-library.md)。生产源码未改，未提交或推送。

随后实现生产 **Build266**，不再使用独立 Demo 代替导航。真实 UIKit 导航控制器注入自定义封面 animator 和 percent-driven 手势，保留生产 path、NativeReturnObserver 与 BoundNavigationReturn。27.2.1 的网络样本只作为功能证据，不作为视觉通过。Build267–268 仅为恢复库完成原 owner 会话映射；Build269 修正了 transform 平移公式，但用户仍确认返回过快、缩放不完整，并发现文件夹返回根页动画和右滑手势丢失。Build266–269 因此整体撤回，生产 `native/` 差异归零。27.2.1 已恢复原签名 Build252，恢复库与 owner 映射保留，原文件夹动画／右滑已复核。当时撤回了候选，并暂停在 27.3 继续测试该方案。详见[生产候选证据与最终回退](evidence/build252-release-manual-repro-01/production-build266.md)。未提交或推送。

### 历史 · Build248 交互动效排查入口

2026-11-27 的交接记录了当时获授权的 Build248 动效排查。当前范围见本文首节。先读根目录 AGENTS.md，核对最新 Git 状态，需要真机时再核对设备和系统版本。用 f6f5e605 对照 Build248，与当前版本比较同一操作。Build250 在此基础上处理过详情标题和续读进度，Build251、252 的变更集中在图标和打包记录。Build249 已被用户放弃，作为历史回退样本保留。Build248 记录 · Build249 回退 · Build250 修复

优先定位画廊详情进出时顶部半透明区域缩小、减半或露底的现象。用户在系统「文件」App 看到类似表现，系统原因仍是待证假设。大幅快速右滑偶发异常加速作为独立观察项。Build248 已实测修复的是 Build247 点当前资料库 tab 返回后持续整页模糊。约四帧的露顶时长来自 Build247 旧样本，应按当前版本重新逐帧核实。Build248 原生复测 · [历史问题与取证手册](evidence/build247-navigation-rebuild-01/HANDOFF.md)

从 NativeRootView、NativeDetailNavigation、GalleryCoverTransition、NativeReturnObserver、NativeNavigationModel 和 LibraryFeedTable 沿真实调用链核对，结合 BoundNavigationReturn 的返回代次保护与 NativeUITrace 的证据。先对照同一封面、滚动位置及标题状态，分开记录正常进入与返回、交互取消、进场中反向后迅速点下一项，以及点当前 tab 返回。把实际画面时间线同视口、安全区、presentation 层窗口坐标和系统顶部效果对齐。重点看列表位置是否移动、顶部材质在哪一帧变化、迟到回调是否触及新页面。以小样本验证原因，保留已有返回保护和封面 zoom，再考虑最小修改。

该段保留当时的调查约束。生产签名、覆盖安装、提交与发布分别依当次授权。使用旧调试脚本前先核对实际坐标、连接和版本。历史签名包、原始画面和设备数据留在 WSL 的忽略目录。F23、F28、D09 及其他暂停专项按各自计划处理。
