# Build252 Release 手动复现：快速返回与返回后滑动（2026-11-27）

本页保留原签名 Build252 的手动复现及当时 scoped Debug 候选的记录。后续变速样本仍复现，scoped 候选因此撤回。Build272 已在 iOS 27.3 通过列表立即滚动验收，封面缩回和标题交叠继续挂起。 [当前验收](mainline-return-scroll.md#phase2-build272-device-acceptance)

## 调查与交付记录

| 阶段 | 记录 |
| --- | --- |
| Build252 手动复现与变速正样本 | [变速返回与撤回](reacceleration.md) · [iOS 27.2.1 对照](ios2721-comparison.md) |
| 原生 zoom 隔离及保留原生动效的候选 | [双系统最小复现](zoom-isolation.md) · [候选验证](zoom-fix-candidates.md) |
| 自定义转场与 Build253–265 独立探针 | [独立转场](custom-zoom.md) · [SwiftUI hosting](hosting-zoom.md) · [真实表格](real-library.md) |
| Build266–269 生产试验撤回 | [真实网络采样、用户否决与回退](production-build266.md) · [历史验证汇总](verification.json) |
| Build270–271 诊断与候选 | [同帧证据、候选验收和撤回交接](../build271-viewport-drag-release-01/HANDOFF.md) |
| Build272 主线 | [构建、覆盖安装、用户验收及挂起决定](mainline-return-scroll.md) |

## 基线与取证边界

- 设备运行的是恢复原签名 Release252，签名 IPA SHA-256 为 `49819371c78922207956f732e0b282c97110ac1ba7d41584921dab109aa8cac5`，不是 Debug crossFade 探针。系统为 iOS 27.3（24C5049f）。恢复时同身份及持久数据读回通过。
- 本轮只录制用户手动操作，没有注入 HID、替换启动参数、修改 App 或切换资料库来源。Release 不含 NativeUITrace，因此触摸时刻和导航代次不能由本轮 Release 轨迹独立核对；下文把可见帧事实、用户操作说明和代码机制分开记录。
- 原始 RTP、HEVC、全部 PNG、时间戳、帧差和联系图保存在 WSL ignored 目录 `native/dist/build252-release-manual-repro-01/`。raw 业务画面不进入 Git。
- `release252-manual-02`、`03` 分别只有 11.95 秒主屏幕和 18.59 秒静止列表，未覆盖用户后续操作，不作为未复现证据。有效样本是 `release252-manual-04`、`05`。两段均 RTP 0 缺包，access units 与解码帧数一致。

| 样本 | 时长 / 帧数 | 覆盖 | 原始 RTP SHA-256 |
| --- | --- | --- | --- |
| manual-04 | 19.933 秒 / 1087 帧 | 两次完整进入与返回、返回后的列表状态，以及第三次进入 | `4355acd75f47149c9bd5151e0938891ba080533a977288a174fd699e84147f2e` |
| manual-05 | 19.904 秒 / 834 帧 | 正常返回后连续尝试滑动，先无位移、后恢复滚动 | `8f02c4ed08b4dcc89f2a75820edcc4c13cac83d5ccbd1649d6bc16689ebee30a` |

## 问题一：快速右滑返回加速、末段不完整及顶部异常

manual-04 的两次完整返回都出现约 100 ms 的短末段。详情仍有较大面积时已经快速离屏，随后直接消失，没有完整缩回封面。用户已说明该问题偶发；本记录不据此估算触发率，也不把两次都硬标为用户主观感受完全相同的正样本。

| 返回 | 关键帧（RTP 秒） | 可见事实 |
| --- | --- | --- |
| 第一次 | 50（0.850）→ 51（0.866667）→ 53（0.900）→ 54（0.916667） | 51 开始大幅离屏；53 顶部标题区出现底层内容与双标题交叠；54 标题切为“资料库”，详情尚未完成封面缩回即继续消失 |
| 第二次 | 172（3.000）→ 173（3.016667）→ 175（3.050）→ 176（3.066667） | 同样出现短末段；175 可见标题区底层内容和交叠，之后详情迅速消失 |

关键原始帧为 `release252-manual-04-frames/frame-0050.png` 至 `0056`、`0172` 至 `0176`。逐帧联系图 `release252-manual-04-f0035-0090-s1.jpg` 和 `release252-manual-04-f0155-0205-s1.jpg` 覆盖前后完整窗口。这里记录到了用户补充的顶部露底／标题栏闪动候选正样本，不再只保留旧 Build247 的四帧描述。

### 代码机制候选

`NativeReturnObserver` 在 `notifyWhenInteractionChanges` 的决定回调中调用 `commitNativeReturn`，不是只在转场完成时提交。`NativeNavigationModel.commitNativeReturn` 用 `Transaction.disablesAnimations = true` 更新 SwiftUI path，同时观察者暂时关闭详情视图交互，完成回调再恢复。该时序可能提前截断原生 zoom，并造成源页与目标页标题同时出现。

位置：`native/Sources/ErosNative/NativeReturnObserver.swift:59-82`、`native/Sources/ErosNative/NativeNavigationModel.swift:67-75`。既有 Debug 轨迹也显示返回提交与最后一个转场决定可以相隔约一秒，支持优先验证这条缝，但不能替代 Release 的同帧轨迹证明。

## 问题二：正常返回后不能立即滑动列表

manual-04 在返回结束后没有可见的连续列表滚动，随后用户重新进入详情。manual-05 开始时列表已处于返回后的静止状态，直到帧 408（11.687417 秒）才出现首次可见位移，帧 416 起滚动明显，后续恢复连续滚动。录制起点晚于实际返回，因此 **11.7 秒不是可宣称的完整阻塞时长**，只是本段录制内首次恢复可见滚动的时刻。

### 代码机制候选

`LibraryFeedTable.prepareNavigationViewport` 建立视口租约。租约存在时，`scrollViewDidScroll`、`viewDidLayoutSubviews` 和 adjusted-inset 回调都会进入 `maintainNavigationViewport`，后者将 `contentOffset` 重设为保存值，因此能直接表现为用户滑动被拉回。释放要求已经请求恢复、自动 inset 匹配、源控制器重新成为 top，且没有另一个 coordinator；条件未满足时不会立即释放。

位置：`native/Sources/ErosNative/LibraryFeedTable.swift:158-196`、`:299-313`、`:436-438`、`:515-516`。这与“画面看起来已返回，但列表仍被视口保护逻辑锁住”高度吻合。具体 Release 样本中的阻塞时长和究竟是哪一个恢复条件延迟，仍需 Debug 轨迹确认。

## 当时的共同时序假设

当时提出一条待验证假设。返回决定点的提前 path 提交可能缩短可见转场，UIKit 完成回调和视口租约释放仍按实际完成时序执行。 这不是已完成的根因证明，也不能据此删除返回代次保护或固定增加等待。

## 历史 scoped Debug 候选与验证

当时进入局部验证的 scoped Debug 候选保留原生 zoom，仅调整以下返回与视口路径。

- 仅交互式返回暂缓 UIKit 的提前 path binding，真实完成时提交；非交互式左上角返回维持即时提交。位置：`NativeReturnObserver.swift:53-82`。
- 如果完成前立即点新项，先结算 pending return 再 push，旧确认不能删除新页面。位置：`NativeNavigationModel.swift:67-82`、`:104-110`，以及 `BoundNavigationReturn.swift` 的 `deferred` 和 `commitPending`。
- 返回提交不再禁用动画，保留原生封面 zoom；没有 crossFade 探针或额外遮罩。
- 用户开始拖动即释放资料库视口租约，后续滚动／下拉刷新优先于旧 offset 恢复。位置：`LibraryFeedTable.swift:500-507`。

曾验证过全局 pending binding 方案，但它造成返回后重入、手势和刷新回归，已撤回；只有上述 scoped 版本进入当时的局部验证。中途两次系统安装超时与 App 一直在前台有关，用户关闭 App 后同一签名 IPA 安装成功。

scoped Debug 签名 IPA SHA-256 为 `02febc6b50e3daf16247c3e87a6e9673ab867a3fab70d3128cfa86e87c9dfc61`，安装与数据读回通过。原始录像和轨迹在 ignored `native/dist/build252-scoped-return-fix-01/runtime/`：

| 场景 | scoped 结果 |
| --- | --- |
| 快速右滑返回 | 用户确认原快速右滑问题消失；决定点 binding 拒绝提前写入，完成时 `path.nativeReturn` |
| 正常返回后立即滑动 | `library.viewport.releaseForDrag`，最终 offset `1356` |
| 反向后立即新项 | pending return 先结算，新详情保留 |
| 左上角返回后立即新项 | 非交互返回即时提交，没有返回后重入 |
| 双击资料库 tab | 两次 `_UITabButton` 事件，最终 offset `-228` |
| 下拉刷新 | `releaseForDrag` 和刷新动画／内容更新均保留 |

12 项 `BoundNavigationReturnTests` 覆盖 deferred、非 deferred、pending 新 push、取消、重复确认及路径变化。该候选的构建与回归见 [历史验证汇总](verification.json)。随后的变速样本仍复现封面与标题失步，scoped 方案已撤回。 [变速取证与回退](reacceleration.md)

## 实际采集命令与产物

当时先按仓库脚本重建 WSL-only AppleMux 转发，并在规则已写入但未监听时重启 `iphlpsvc`。设备读回为 27.3 / 24C5049f。实际录像形式为：

```bash
export USBMUXD_SOCKET_ADDRESS=<当前WSL网关>:27015
native/dist/build242-native-ui-01/environment/venv/bin/pymobiledevice3 \
  developer core-device display start-video-stream \
  native/dist/build252-release-manual-repro-01/runtime/release252-manual-04.private.rtp \
  --duration 60 --userspace
```

manual-05 仅替换文件名。解码使用同目录 `tools/decode-video.py`，输出 `release252-manual-04-metadata.json`、`release252-manual-05-metadata.json` 及全部帧。`tools/frame-diff.py` 仅用于定位窗口，最终判断查看连续原始帧，不用等间隔抽样替代短闪证据。
