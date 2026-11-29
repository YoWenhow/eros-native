# 二期任务状态

<a id="phase2-build252-return-scroll-mainline"></a>

## Build272 · 列表滚动真机验收与封面返回挂起（2026-11-29）

- **返回后不能立即滚动 · 已完成并验证。** 延用 Build271 获用户确认的拖动处理，真实列表开始拖动时释放视口租约及排队恢复。Build272 的 Debug、Release 和签名 Release IPA 均通过核验，8 项导航返回回归测试通过。用户在 iOS 27.3 真机确认，从画廊详情返回后可以立即滑动列表。
- **快速或变速返回的封面缩回失步和标题交叠 · 挂起（用户要求）。** 已保留原签名 Release252、变速录像和双系统最小复现的关键帧及证据边界。

iOS 27.3 原配对设备已从 Build252 同身份覆盖安装 Release Build272。安装前后及复核均匹配 109,114 个持久路径、106,849 个下载路径和 64 个下载抽样，数据库与偏好哈希一致。容器 UUID 变更已单独复核。本轮采用数据读回核对，未生成备份。验收与修复已在 `codex/ios27-native` 本地提交为 `da72d34d`。 [构建签装、数据核对与挂起证据](evidence/build252-release-manual-repro-01/mainline-return-scroll.md)

## 历史 · 停止调查并保持 Build252（2026-11-29）

用户确认 Build271 已解决返回后不能立即滑动，但原快速/变速系统 zoom 问题仍存在，决定暂停后续调查和修复并保持 Build252。iOS 27.2.1 暂不再作为测试库，iOS 27.3 已回归 Build252。冻结时的生产源码已恢复 Build252，746 项输入经逐文件 SHA-256 核对一致；Build270 遥测和 Build271 功能候选均撤回，修复未合入主线。保留 ignored 证据和其他任务修改，不连接设备、不构建、签装、恢复、迁移、提交或推送。[完整交接与主线提示词](evidence/build271-viewport-drag-release-01/HANDOFF.md)

## 历史 · Build270–271 返回后列表恢复竞争与局部候选（2026-11-29）

Build270 正式已下载封面同帧证据证实视口租约在真实 UIKit 返回完成前覆盖已进入表格的首次拖动；不是触摸未进入、交互禁用或 pan 未开始。Build271 仅在真实 `scrollViewWillBeginDragging` 边界释放现有租约及待执行恢复，不改 path 提交、返回代次、系统导航或其他手势。27.2.1 自动核心与强制路由/刷新/Reduce Motion 场景已取得有效样本，Debug/Release、签装与数据读回通过。当时设备为原签名身份 DEBUG271；下载路径、64 样本、SQLite 与下载库计数保持，运行后新增项仅为预览缓存。随后用户确认第二项解决，但第一处系统 zoom 未改；最终按用户决定停止并恢复 Build252。ignored 证据为 `native/dist/build270-return-scroll-diagnosis-01/` 和 `native/dist/build271-viewport-drag-release-01/`，汇总见后者 `VERIFICATION.md`。未提交或推送。

## 历史 · Build266–269 自定义封面转场与回退（2026-11-28 至 29）

保留生产 NavigationStack、列表位置与 BoundNavigationReturn 的设想已在 Build266–269 验证失败。用户最终反馈 Build269 返回速度过快、缩放不完整，文件夹返回根页动画和右滑手势丢失；该全局导航适配方案已整体撤回。当时生产 `native/` 差异归零，27.2.1 恢复原签名 Build252，恢复库与 owner 映射保留，安装读回和原文件夹动画／手势复核通过。封面缩回和标题交叠在该轮仍未解决。当时暂停了 27.3 的候选测试。 [Build266–269 证据与回退](evidence/build252-release-manual-repro-01/production-build266.md)

## 历史 · 资料库 SwiftUI hosting 与真实表格探针 Build253–265（2026-11-28）

独立探针逐版递增到 Build265，最终接入生产 LibraryFeedTable、LibraryTabActions、真实封面锚点及视口租约。iOS 27.2.1 自动 HID 核心、tab 和 Reduce Motion 场景通过；iOS 27.3 已确认恢复原生产 Build252。全部生产路由、真实网络内容和 BoundNavigationReturn 集成仍未验证，不是生产修复交付。 [真实表格记录与证据](evidence/build252-release-manual-repro-01/real-library.md)

## Release Build252 修复 EH 图标外观切换（2026-11-26）

实际打包 Default、Dark、Mono 三组分层资源，主屏幕六档真机切换通过。原签名由 Build251 覆盖安装至 Build252，本轮仅做读回核验。106,849 个下载路径、数据库、偏好与 64 个下载文件抽样一致。 [增补计划 §111](supplement-plan.md#phase2-build252-eh-icon-appearances) · [核验与截图](evidence/build252-eh-icon-appearances-01/README.md)

## Release Build251 更新 EH 圆头玻璃图标（2026-11-26）

采用已确认的 E 四笔、H 三笔圆头稿。Debug、Release 与 IPA 图标核验通过，原配对 iPhone 已同身份由 Build250 保留数据覆盖至 Build251，SpringBoard 读回新主图。安装前后 106,359 个下载路径一致，数据库、偏好及 64 个抽样下载文件哈希一致。六种 SVG 及笔画分层已收录。当时仅核对主图。后续真机发现其他档位也显示主图，见 Build252。 [增补计划 §110](supplement-plan.md#phase2-build251-eh-app-icon) · [构建、安装与读回证据](evidence/build251-eh-app-icon-01/README.md)

## 0.20 (Build250) 已公开发布（2026-11-26）

已验收的 Build250 原生源码经脱敏后公开发布。首个 Release 提供 0.20 (Build250) 未签名 IPA 和校验文件，可自行签名侧载。公开发布的 IPA 已匿名下载并核对 SHA-256。 [GitHub Release](https://github.com/YoWenhow/eros-native/releases/tag/v0.20) · 脱敏与发布证据

## Release Build250 两项详情修复已获用户验收（2026-11-26）

以 Build248 为基线。日文标题优先时，资料库进入画廊详情后，从首个可读标题开始显示日文标题。从阅读器返回同一详情时，按钮页码随已保存进度更新，续读落点与按钮一致。Release250 已用原身份保留数据覆盖安装，文件与数据库核验通过。资料库 tab 返回在本轮样本通过。用户确认两项修复符合预期。 [增补计划 §109](supplement-plan.md#phase2-build250-detail-title-progress) · 真机与数据证据
