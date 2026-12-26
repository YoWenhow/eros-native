# Parser fixture corpus

31 个输入：30 个从零合成，1 个用户提供的脱敏 EX 无结果 HTML，分别配 Expected JSON。
manifest.json 是唯一清单；每个条目有请求/响应元数据、源码路径和方法、脱敏说明、来源类别、已知缺口。
30个合成样本 liveStatus = UNKNOWN；list-empty-captured 为 USER_PROVIDED_CAPTURE，HTTP元数据是离线假设，非捕获结果。完整端点及数据约定见 docs/ios27-native/endpoint-map.md。

HTML/ 与 JSON/ 保存响应体；Expected/ 是原生语义投影，不是网站返回或完整 Core Codable JSON。
成功投影只约束列出的字段。error 是计划中的 AppError 分类；unknown 必须保持未验证，不可当成空成功。
现有两项显式 unknown：无明确标志的空表、真实登录 HTML。list-empty-captured 另行验证有明确标志的空结果；合成 success 仅代表合成输入期望。
T11 测试仅检验目录/元数据/预期格式、场景覆盖与脱敏规则，绝不声称 HTML parser 已运行。

所有主机替换为 .invalid；相对链接按 manifest.response.finalURL 解析。
原 Dart 图片 regex 硬编码真实站点域名，因此这些 fixture 不能不改动就拿原 parser 运行。
合成 token 使用 synthetic 前缀，无网站请求来源、无访问授权；组名及上传者为 SYNTHETIC 占位，备注为空。
没有 Cookie/Authorization/Set-Cookie 值、个人搜索词、apikey/apiuid 或原图凭据。
showKey/sourceId 仅有 synthetic 占位，用来测试生命周期，不是可用密钥。

使用：
- native 下 bash scripts/test-core.sh：XCTest 载入随测试目标打包的资源并核对目录；原 11 个 Core 测试保留。
- native 下 python3 scripts/verify-fixtures.py --self-test：来源文件存在性、域名/头部防泄漏、JSON/关联/覆盖校验及 7 个负向校验。
- T12/T13 新增真实 parser 测试，并明确每个 fixture 的语义断言执行结果；禁止写读取 expected 再返回 expected 的假 parser。
- 需要捕获样本时，先本地脱敏再保存，逐项记录改写和缺口。未捕获时不得把 provenance 改成实际网络响应。

Fixture 不在 App 依赖资源中；只在 XCTest target .copy("Fixtures")。
