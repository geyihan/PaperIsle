# 阶段 08 · macOS 分发验收

**当前签名状态**　1.0.14（127）沿用应用标识与本机临时签名，未经 Apple 公证。下文的阶段 08 历史演练使用 0.60.0（82）和 0.61.0（83），两份镜像都能单独验签，互换镜像后逐文件检查会拒绝。

## 许可与升级边界

仓库提供源代码和可下载的试用版。当前没有 LICENSE，源码复用、修改后分发、二进制转发、商用及内置示例的授权范围尚待作者明确。本轮未新增许可条款。签名与公证只记录分发验证状态。

| 需要保持的项目 | 当前依据 | 换签时还需验证 |
| --- | --- | --- |
| 应用身份 | [身份基线](../Config/Distribution.json)的 `identifier`、`application`、`executable` 和 `helper` 对应 [Info.plist](../Config/Info.plist) 的应用标识、包名、主程序与助手 | 保留 `local.paperisle.mac` 与原安装路径。团队标识单独校验，不能从包名推断 |
| 深链与拖放 | `scheme` 是 `paperisle`，`urlSuffix` 与 `typeSuffixes` 分别限定 URL 名称和三个导出类型 | 打开文档深链，拖放文档、排期、编辑标签，检查系统是否仍交给预期应用 |
| 个人数据 | 默认工作区位于 `~/Library/Application Support/PaperIsle`。`PAPERISLE_HOME` 可切换工作区，无法隔离所有系统偏好 | 逐项比对个人库、挂载、草稿、历史、文件夹展开、甘特图显隐和配色、计划来源显示 |
| MCP | 入口为 `/Applications/纸屿.app/Contents/Helpers/paperisle-mcp`。专属配置中的个人凭据由客户端传入，应用保存摘要。当前应用源码未发现直接读写钥匙串的路径 | 公共模板只用于发现。已授权测试客户端能重连，未授权客户端仍读不到内容。旧库迁移会主动撤权，单独验证 |
| OmniFocus | 保留 Apple Events 用途说明。正式签名只给主应用[自动化权限](../Config/DeveloperID.entitlements)，助手无需该权限 | 在隔离账号验证允许、拒绝、撤销后重试。保持 Bundle ID 不足以证明换签后系统仍授权 |

## 本机演练

仅验证打包、签名、只读挂载和模拟安装时运行 `Scripts/package.sh rehearsal`。脚本会清理本轮临时副本。需要继续核验或预览发布说明时使用下方的 `candidate`，它会保留候选包。

在仓库根目录运行。`audit` 只报可用签名身份数量、团队配置状态及已安装版本核验结果，不导出证书或凭据。`candidate` 使用优化构建，剥离调试信息并扫描应用包中的本机路径。它在 `.build` 内新建私有目录，输出末行为目录名。

```sh
python3 -I -B Scripts/distribution.py audit
Scripts/package.sh candidate
```

以下命令中的 `$candidate` 表示上一步输出的相对目录。`verify` 只读挂载镜像，核对顶层清单和 Applications 链接，比较应用文件摘要及权限，复验主程序、助手和内置示例，再复制到临时目录复验并清理。遇到不同版本、额外文件、链接、摘要或权限不一致时停止。`--candidate` 只在候选目录检查或补齐通用 MCP 模板并预览说明，不能与发布、远端核验同时执行。

```sh
python3 -I -B Scripts/distribution.py verify "$candidate"
python3 -I -B Scripts/release.py --candidate "$candidate"
```

这些检查不启动应用、不替换旧版、不改动个人库。`debug` 仍生成本机调试包。未配置团队时，`release` 沿用临时签名分发流程，只允许新版本写入 `dist`，已有版本不可覆盖。

只有 `Scripts/release.py --publish` 成功发布并核验远端后，才会清理本机早于本版的标准分发产物。版本号按主、次、修订号逐段比较。当前版、更新的预备版本、手工资料和远端发布记录保持不变。`--verify` 只读。清理受阻时以发布结果为准，不重复创建版本。

## 从已核验的发布镜像升级本机应用

发布者在仓库启用 `paperisle.installAfterRelease` 后，先运行 `python3 -B Scripts/release.py --verify` 核对已发布版本。已有纸屿及 MCP 助手均退出后，以下命令可升级系统「应用程序」目录内的旧版，保留一个本机回退副本。

```sh
python3 -I -B Scripts/install_verified.py --install --keep-rollback
```

`--install` 明确要求本机替换。脚本核对当前提交、远端标签、附件摘要、只读挂载内容以及新旧应用身份、版本、构建号和签名。它仅支持同卷升级已有应用。目标是符号链接、程序运行中或无法确认版本时停止。交换后重新检查应用与助手，只有应用包自身带隔离属性时才移除该属性。核验失败时尝试恢复原应用，恢复受阻会保留现场。

`--keep-rollback` 让本次交换产生的旧应用留在输出所示的独立目录。省略该选项时，核验成功后才清理本次旧版副本。下次正式发布的旧版清理仍可能处理该副本。回退应用不会回退用户资料，格式升级限制见[计划升级和回退](Planner.md#计划升级和回退)及[提案兼容性](MCP.md#提案的收件与审核)。

## 正式签名与公证

该路径尚未用真实账号验收。`developerTeam` 初值为 `null`。启用正式签名时由维护者填写经过核实的十位大写字母或数字组成的团队标识。证书与私钥留在钥匙串。账号、密钥、口令和公证回执不得进入仓库或构建日志。

1. `Scripts/package.sh developer` 只生成正式签名候选包。配置团队后，`Scripts/package.sh release` 对新版本也走这条路径。要求该团队有唯一有效的 Developer ID Application 身份。缺失、重复或团队不符即停止。分别签署助手和应用，开启强化运行时与安全时间戳，最后签署 DMG。命令不提交公证。核验依据包括证书链、团队与代码标识。[Apple 代码签名要求](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)和[强化运行时](https://developer.apple.com/documentation/security/hardened-runtime)说明了这些检查的适用条件。
2. 仅在获准提交时运行 `submit`。它会把签名 DMG 发给 Apple。`$profile` 是事先配置在钥匙串中的 notarytool 别名，允许 1 至 64 位 ASCII 字母、数字、点、下划线和连字符，首位必须是字母或数字。命令不接收账号口令。嵌套的应用与助手随最外层镜像一并提交。[Apple 分发打包说明](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)
3. `finalize` 查询原提交。只接受编号一致且状态为 `Accepted` 的回复。工具在副本上装订并验证票据，评估镜像和模拟安装的应用，通过后替换候选镜像。最终 SHA-256 以装订后字节为准。[Apple 公证说明](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
4. `promote` 再次验证并将正式产物放入尚未占用的 `dist` 路径，不提交代码、不发布版本。后续按[交付流程](../AGENTS.md)复核并发布。发布说明按已验证的签名状态生成。正式版不展示移除隔离标记的命令。

```sh
python3 -I -B Scripts/distribution.py submit "$candidate" --profile "$profile"
python3 -I -B Scripts/distribution.py finalize "$candidate" --profile "$profile"
python3 -I -B Scripts/distribution.py promote "$candidate"
```

| 异常 | 处理与保留内容 |
| --- | --- |
| 提交超时、未收到编号 | 提交前写入本机摘要，阻止同目录重复上传。从 Apple 历史确认任务后，可为 `finalize` 增加 `--recover-id` 和该编号。只在本地无编号、Apple 日志中的任务与原镜像摘要都一致时恢复 |
| 正在处理或被拒绝 | 处理中可重新运行 `finalize`，不会重新上传。拒绝时保留原镜像和回执，核对 Apple 日志后重新构建 |
| 镜像被改写、装订或系统评估失败 | 不替换候选原件，不写入分发目录。不能通过换用临时签名、关闭系统检查或移除隔离标记获得正式通过 |

## 实机验收记录

| 项目 | 当前结果 |
| --- | --- |
| 本机旧版与候选包 | 旧版 0.60.0（82）的应用标识、助手、深链与拖放声明通过。候选包 18 个文件通过路径扫描，6 篇示例、只读挂载和临时复制通过 |
| 正式身份与账号 | 本轮未配置团队，可用 Developer ID Application 身份为 0。未提交公证，未验证账号或正式票据 |
| 首次安装 | 待用独立测试账号从正常下载渠道取得带隔离标记的镜像。联网和离线分别验证系统检查、拖入应用程序、首次打开、示例阅读、创建笔记和重启 |
| 原位升级与回退 | 待在独立测试环境使用合成资料，安装旧版、记录上表状态、退出应用及助手、保存旧应用副本，再覆盖安装正式包。逐项验证权限和数据后回退。此轮不执行库格式迁移，迁移与旧版兼容性按[阶段 07](Storage.md#迁移与回退)另验 |
| 许可 | 待作者确定范围，当前没有选择或变更许可证 |
