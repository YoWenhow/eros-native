# Build251 EH 圆头玻璃图标

已采用用户确认的 EH 圆头稿。E 一竖三横，H 两竖一横，横竖交接保留叠合。固定的 xtool 将 1024 × 1024 RGB PNG 设为主图。该版本的真机验证只覆盖主图。后续用户发现切换外观时仍显示同一主图，已在 Build252 补齐分层资源。六种 SVG 与七个笔画分层收录在源码中，供 Icon Composer 使用。 [图标素材](../../../../../native/Resources/AppIconArtwork/README.md) · [Apple App 图标指南](https://developer.apple.com/design/human-interface-guidelines/app-icons/)

## 构建

生成 PNG 两次的 SHA-256 一致。脚本和 fixture 自检通过。Debug 与 Release 的 IPA 都包含与生成稿字节一致的图标，共用 735 项源码输入。首次 Debug 的 IPA 已生成，随后的全目录清单扫描卡住，其间 WSL 命令响应超时。恢复 Debian 后以显式 Git 源码清单重跑两种构建，锁定的工具链和依赖均通过核验。

## 真机与数据

原配对 iPhone 由 0.2.0 Build250 使用同一开发证书、团队、App 标识及 Keychain 访问组覆盖到 0.20 Build251。安装前两次读回确认持久数据稳定。安装后立即复读，108,552 个持久文件路径一致，其中 106,359 个下载路径一致。数据库及附属文件、偏好和 64 个抽样下载文件的 SHA-256 一致，5 个 SQLite 数据库通过完整性及外键检查。

由 SpringBoard 回读新版主图。此检查覆盖主图与系统图标读回。 真机图标 · [命令、退出码和验证结果](verification.json)

原始日志、签名包及补充指示前已生成的安装前元数据副本归档于 native/dist/build251-eh-app-icon-01。
