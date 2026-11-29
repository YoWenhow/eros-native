# 生产自定义封面转场 Build266（2026-11-28）

## 历史回退结果

**Build266–269 已被用户否决并撤回。最终用户反馈 Build269 返回速度过快、缺少完整缩放，文件夹返回根页的动画和右滑手势也丢失。该全局导航适配方案不可接受，不能继续修补或扩大。**

当时生产 `native/` 逐文件撤回了试验改动。下方自动结果属于 Build266 采样。iOS 27.2.1 设备恢复原签名 Release252，保留 Build184 恢复数据与 owner 会话映射。恢复安装前后 102,220 个持久路径、数据库、偏好和 64 个下载样本一致，101,904 个下载文件路径不变。原包的文件夹页动画及右滑返回已重新录制确认。

早期 Build266 曾完成真实网络内容的核心场景自动采样。用户随后明确指出返回动画播放不正确；后续几何修正仍未解决实际观感，并暴露无 source 路由功能损失。自动样本只证明当时的路由和采样状态，不替代用户对实际播放与系统功能的判断。

本实现不再使用隔离 Demo 代替生产导航。保留原 `NavigationStack`、生产 path、`NativeReturnObserver`、`BoundNavigationReturn`、`LibraryFeedTable` 和视口租约，只在真实 UIKit 导航控制器上提供自定义 animator 与左侧交互手势。

- 新增 `CoverZoomTransition.swift`：真实封面 UIView 锚点、路由登记、coordinator、percent-driven 返回和 animator。
- `GalleryCoverTransition.swift` 与 `NativeDetailNavigation.swift` 在原 matched source 旁登记封面。
- `NativeNavigationModel.swift` 的 `OnlineRouteHost` 登记路由 source；无 source 路由返回 `nil` animator。
- 默认转场为 0.35 秒封面展开／缩回；交互完成固定使用 easeInOut 和 completionSpeed 1，进度阈值 0.22 或速度阈值 900。
- Reduce Motion 为 0.2 秒透明度交接，不执行几何缩放。
- coordinator 由弱导航键、强值的 NSMapTable 持有；表格 cell 更新 item 时先注销旧锚点；锚点失效时安全完成透明度转场。

## 构建、签名与数据读回

权威基线：`codex/ios27-native`，HEAD `4508be0dbc35cdf8488b7caed43c20a972acff1f`。冻结 667 项生产输入。

- `BoundNavigationReturnTests`：8 项通过；完整 Swift Testing：209 项通过。
- `test-automation.py`、68 个 fixture 自审、`git diff --check` 均通过。
- Debug／Release 和未签名 IPA 结构均 PASS。
- Debug unsigned：`ee5ce7f2393f35d7209b2f9b669edbc10d7ed1728ac6d24aade3f672b925c985`
- Release unsigned：`8d0983a14961903ab54329ac692a705ce6ec1834469cd447d3c82ae74c391fc1`
- Release signed：`7d6b52be1f7fcfcb257a2301689d59c855c6aadd088af549f6c26de034019bb9`
- source manifest：`4ee2b26dd4b398a46a0c67e939a86424dddc66bab4a150c778a4e9cd77c79e8d`

标准 xtool 签名曾生成一个**未安装**的拒绝样本：证书和 entitlements 匹配，但后台下载允许标识没有随最终 Bundle ID 改写。随后使用项目既有签名器重建 Build266 限定版本，修正包内标识并复核证书、原描述文件、Team、Keychain、entitlements、Mach-O 文件段和资源。拒绝及最终日志均保留。

27.2.1 设备的实际安装基线不是历史设备的 106,849 个下载文件，而是 **71 个持久化文件、15,602,940 字节、0 个本地下载文件**。App 关闭后覆盖安装退出 0；安装前后 71 个文件逐一 SHA-256 一致，无新增、丢失或变化，4 个 SQLite 完整性／外键检查通过。安装后系统读回 Build266 和原签名身份。

原始命令、退出码、私有签名包、容器清单、录像和帧位于 ignored `native/dist/build266-cover-zoom-production-01/`。

## Build266 在 iOS 27.2.1 的真实网络采样

每组使用同一 Release 二进制，无额外启动参数，Reduce Motion 默认关闭。样本按每次重新启动或明确的当前页面执行，保留实际 HID、启动命令、RTP 时间戳和最终截图。以下有效样本均 RTP 0 缺包。

| 场景 | 有效样本 | 帧数 | 结果 |
| --- | --- | ---: | --- |
| 正常进入并返回 | `normal-01` | 693 | 从真实封面展开并缩回；顶部无露底 |
| 近右侧极快释放 | `fast-02` | 664 | 完整缩回，无异常加速或标题露底 |
| 减速→停顿→加速 | `decel-01` | 696 | 完整缩回，无异常加速或标题露底 |
| 交互返回中途取消 | `cancel-01` | 791 | 详情、alpha、transform 和标题栏恢复 |
| 返回途中点另一项 | `return-tap-02` | 717 | 新详情保留，迟到 completion 未删除新路由 |
| 返回后立即滚动 | `return-scroll-02` | 779 | 列表立即响应并持续滚动 |
| 进场中反向并点另一项 | `enter-reverse-02` | 666 | 最终保留另一项 |
| 详情中点当前资料库 tab | `tab-return-02` | 763 | 返回根列表，无持续模糊 |
| 当前资料库 tab 回顶 | `tab-top-02` | 663 | 返回首个真实项目 |
| 当前资料库 tab 双击刷新 | `tab-refresh-02` | 581 | 网络内容刷新，未进入异常状态 |
| 下拉刷新 | `pull-refresh-03` | 675 | 刷新控件出现，内容更新 |
| 历史→详情→历史 | `history-01` | 787 | 真实历史封面转场通过 |
| 标签→搜索结果→详情→结果 | `search-tag-horns-01` + `search-result-03` | 576 + 705 | 真实搜索与结果位置保留 |
| Reduce Motion 附加组 | `reduce-motion-01` | 628 | 透明度交接；结束后读回 False |

评论 `comments-direct-01`（833 帧）成功打开真实评论路由；网站返回了既有的评论结构解析错误，未把它归为本轮转场缺陷。收藏夹 `favorites-01`（659 帧）为真实空集合。空下载分组 `download-folder-01`（816 帧）成功打开，`download-back-01`（834 帧）通过系统返回按钮回到下载根页。

### 排除的采样错误

- `fast-01` 被系统通知遮挡顶部，只作受污染样本，不作标题栏阴性证明。
- 首批返回途中操作脚本没有先进入详情；首批 tab 的 Y 坐标落在页面预览而不是 tab，均不计结果。
- 固定标签坐标曾误打开下载配置面板，但没有确认下载或写入网站数据；有效搜索改用逐步截图确认后的 HID。
- 下拉刷新前两份未取得可确认控件正样本，不计通过；第三份有效。

## 候选撤回前的覆盖范围

- 该轮 27.2.1 测试缺少本地收藏及下载内容。在有留存数据的 27.3 上，下载详情及本地已下载封面的候选对照未覆盖。
- 无 source 路由的系统返回按钮已验证；自动 HID 未形成其边缘返回的有效正样本，记为 `NOT_VERIFIED`，不据此宣布生产缺陷。
- 深链、进程恢复路径、全部其他详情入口及用户主观验收尚未完成。
- 结果支持“自定义 animator 和固定完成时序可避免本轮系统 interactive zoom 异常”，不等于原系统缺陷已修复，也不证明所有 iOS 版本或路由都不受影响。

该轮试验源码撤回后未提交或推送。后续 Build272 单独交付了列表首次拖动修复，封面缩回和标题交叠继续挂起。 [当前交付与验收](mainline-return-scroll.md)
