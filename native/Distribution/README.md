# Ehako（えはこ）侧载软件源

Ehako（えはこ）使用新应用标识。因技术架构调整，旧版无法直接更新，请重新安装。历史发行保留在原 Release 中。新源只列出通过新标识校验的未签名 IPA，首个正式发行通过校验前版本列表为空。公开文件名为 `Ehako-VERSION-BuildNUMBER-unsigned.ipa`。

[软件源原始地址](https://raw.githubusercontent.com/YoWenhow/Ehako/main/native/Distribution/source.json)供 AltStore Classic、SideStore 和 Feather 共用。软件源 ID 为 `org.ehako.source`，应用 Bundle ID 为 `org.ehako.app`。按 Build 数值从新到旧排列，`version` 与 `buildVersion` 分别沿用公开包的 `CFBundleShortVersionString` 和 `CFBundleVersion`。

## GitHub Actions 发版

公开发版优先使用 [Public iOS Release](https://github.com/YoWenhow/Ehako/actions/workflows/release.yml)。从已验收并归档的源码同步公开仓库，更新 `native/Configuration/Info.plist` 的版本和 Build，并将根目录 README 的第一条发行标题写为 `## 版本 (Build编号)`，下方列出本版变化。

1. 将源码与 README 提交到公开仓库的 `main`，推送指向该提交的 `build编号` 标签。标签编号须与 `CFBundleVersion` 一致。若同时推送 `main` 和标签，可用原子推送。
2. 等待同一次 Actions 的 `build` 和 `publish` 作业通过。工作流在 GitHub 托管的 macOS runner 构建未签名 IPA，校验包体、资源及 SHA-256，再创建正式 Release。从公开下载地址复核 IPA 与 `SHA256SUMS` 后，工作流才把侧载源提交到 `main`。
3. 从正式 Release 下载两个文件，比对 IPA 的 SHA-256、包内版本和 Build。再读取主分支软件源，用下文的 `update_source.py` 命令省略 `--write`，核对最新条目的版本、Build、下载链接与大小。
4. 发布作业中断时，先回读已有 Release 和软件源，再在同一次运行中重跑失败作业。若旧标签的发布脚本需要修正，从已修正的 `main` 手动运行工作流，填入首次标签运行的编号 `resume_run`。恢复作业核对标签提交并复用原构建产物。留空手动运行输入时只构建和校验，产物从 Artifacts 下载。

Build383 由标签运行构建。草稿校验修正后，Actions 接续同一份产物完成首次正式发布，保留原标签。公开 IPA、`SHA256SUMS` 与侧载源均完成回读。[构建运行](https://github.com/YoWenhow/Ehako/actions/runs/48258328753) · [发布运行](https://github.com/YoWenhow/Ehako/actions/runs/48260996574) · [Build383 Release](https://github.com/YoWenhow/Ehako/releases/tag/build383) · [侧载源](https://raw.githubusercontent.com/YoWenhow/Ehako/main/native/Distribution/source.json)

## 手动更新条目

先从 [正式发行](https://github.com/YoWenhow/Ehako/releases) 读取该 tag 的 [GitHub Release API 元数据](https://docs.github.com/en/rest/releases/releases#get-a-release-by-tag-name)，下载同一发行的未签名 IPA 和 `SHA256SUMS`。在仓库根目录执行以下命令，路径替换为本地下载文件。

```sh
python3 native/Distribution/update_source.py \
  --release /path/release.json /path/Ehako-VERSION-BuildNUMBER-unsigned.ipa /path/SHA256SUMS --write
```

省略 `--write` 可核对现有软件源。多个发行可重复传入 `--release`。脚本核对公开仓、正式发行状态、资产 URL、字节数、发行摘要、校验文件和 IPA 身份。每个短版本只保留最高 Build 的正式发行，较早的不同短版本继续保留。历史包显示各自 IPA 的实际短版本和 Build。脚本从公开发行说明读取版本简介，并用最新已核验版本生成应用级的版本、日期、下载地址、文件大小和可选的版本简介，兼容仍读取这些字段的客户端。

[AltStore Classic](https://faq.altstore.io/developers/updating-apps) 支持按短版本和 Build 区分发行。SideStore 当前稳定版检查普通更新时按语义版本比较，可能不会提示同短版本的新 Build。可从源内查看最新包或从 GitHub Releases 手动覆盖升级。[SideStore 源解析](https://github.com/SideStore/SideStore/blob/4f3d18d98c5fbee72c80f787ceb2e8e09ded60a6/AltStore/Core/Model/AppVersion.swift) · [SideStore 更新判断](https://github.com/SideStore/SideStore/blob/4f3d18d98c5fbee72c80f787ceb2e8e09ded60a6/AltStore/Core/Model/InstalledApp.swift#L193) · [Feather 源解析](https://github.com/claration/feather/blob/main/AltSourceKit/Sources/AltSourceKit/Models/ASRepository.swift)

## GitHub README 入口

公开 README 的三枚徽标指向公开原生仓控制的 HTTPS 页面。该页面从 `main` 的 `/docs` 作为 GitHub Pages 来源时，入口为 [软件源页面](https://yowenhow.github.io/Ehako/sideload/)。页面上的按钮使用各客户端的原生 URL，需用户点按后唤起，手工地址同时留在 README 和页面。AltStore Classic 与 SideStore 的查询值编码一次，Feather 直接使用嵌套的 HTTPS 地址。[AltStore Classic 协议](https://faq.altstore.io/release-notes/altstore) · [SideStore 协议](https://docs.sidestore.io/docs/advanced/url-schema) · [Feather 路由](https://github.com/claration/feather/blob/main/Feather/FeatherApp.swift)

实际启用 Pages 并发布这些文件后，从 GitHub README 点按三枚徽标，逐个在对应客户端确认添加，核对软件源项目、版本和下载链接。
