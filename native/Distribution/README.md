# 侧载软件源

[软件源原始地址](https://raw.githubusercontent.com/YoWenhow/eros-native/main/native/Distribution/source.json)供 AltStore Classic、SideStore 和 Feather 共用。软件源 ID 为 `org.erosnative.source`，应用 Bundle ID 为 `org.erosnative.app`。按 Build 数值从新到旧排列，`version` 与 `buildVersion` 分别沿用公开包的 `CFBundleShortVersionString` 和 `CFBundleVersion`。

## GitHub Actions 发版

在公开仓库的 `main` 提交新版本的 `native/Configuration/Info.plist` 和根目录 README 更新说明。README 的第一条发行标题使用 `## 版本 (Build编号)`。将对应的 `build编号` 标签推送到公开仓库即开始发版。标签必须指向 `main` 的提交，编号需与 IPA 中的 `CFBundleVersion` 一致。Build382 对应的标签名为 `build382`。

[Public iOS Release](https://github.com/YoWenhow/eros-native/actions/workflows/release.yml) 使用 GitHub 托管的 macOS runner 编译未签名 IPA，完成包体、资源、调试符号和 SHA-256 校验后，上传 IPA 与校验文件并发布 Release。工作流会从公开下载地址重新核验两个资产，再将该版本写入侧载源。发版步骤失败时可在同一运行中重跑失败作业，复用已核验的 IPA。

从 Actions 页手动运行只构建和校验，产物从该次运行的 Artifacts 下载。

## 手动更新条目

先从 [正式发行](https://github.com/YoWenhow/eros-native/releases) 读取该 tag 的 [GitHub Release API 元数据](https://docs.github.com/en/rest/releases/releases#get-a-release-by-tag-name)，下载同一发行的未签名 IPA 和 `SHA256SUMS`。在仓库根目录执行以下命令，路径替换为本地下载文件。

```sh
python3 native/Distribution/update_source.py \
  --release /path/release.json /path/ErosNative-VERSION-BuildNUMBER-unsigned.ipa /path/SHA256SUMS --write
```

省略 `--write` 可核对现有软件源。多个发行可重复传入 `--release`。脚本核对公开仓、正式发行状态、资产 URL、字节数、发行摘要、校验文件和 IPA 身份。每个短版本只保留最高 Build 的正式发行，较早的不同短版本继续保留。历史包显示各自 IPA 的实际短版本和 Build。脚本从公开发行说明读取版本简介，并用最新已核验版本生成应用级的版本、日期、下载地址、文件大小和可选的版本简介，兼容仍读取这些字段的客户端。

[AltStore Classic](https://faq.altstore.io/developers/updating-apps) 支持按短版本和 Build 区分发行。SideStore 当前稳定版检查普通更新时按语义版本比较，可能不会提示同短版本的新 Build。可从源内查看最新包或从 GitHub Releases 手动覆盖升级。[SideStore 源解析](https://github.com/SideStore/SideStore/blob/4f3d18d98c5fbee72c80f787ceb2e8e09ded60a6/AltStore/Core/Model/AppVersion.swift) · [SideStore 更新判断](https://github.com/SideStore/SideStore/blob/4f3d18d98c5fbee72c80f787ceb2e8e09ded60a6/AltStore/Core/Model/InstalledApp.swift#L193) · [Feather 源解析](https://github.com/claration/feather/blob/main/AltSourceKit/Sources/AltSourceKit/Models/ASRepository.swift)

## GitHub README 入口

公开 README 的三枚徽标指向公开原生仓控制的 HTTPS 页面。该页面从 `main` 的 `/docs` 作为 GitHub Pages 来源时，入口为 [软件源页面](https://yowenhow.github.io/eros-native/sideload/)。页面上的按钮使用各客户端的原生 URL，需用户点按后唤起，手工地址同时留在 README 和页面。AltStore Classic 与 SideStore 的查询值编码一次，Feather 直接使用嵌套的 HTTPS 地址。[AltStore Classic 协议](https://faq.altstore.io/release-notes/altstore) · [SideStore 协议](https://docs.sidestore.io/docs/advanced/url-schema) · [Feather 路由](https://github.com/claration/feather/blob/main/Feather/FeatherApp.swift)

实际启用 Pages 并发布这些文件后，从 GitHub README 点按三枚徽标，逐个在对应客户端确认添加，核对软件源项目、版本和下载链接。
