# 纸屿 MCP · 在 IDE、命令行和桌面客户端读取知识库

同一份纸屿应用可供多个本机 MCP 客户端按需启动。每个客户端通过标准输入输出（stdio）连接自己的子进程，可浏览目录、检索资料、读取正文、原件文字和单独授权的图片预览，按纸屿链接跳回文档。无需安装 Codex、启动主窗口或另配后台服务。服务本身不请求模型，客户端可能把返回内容发送给模型。

## 读取笔记里的图片

**适用版本**　纸屿 0.60.0 起提供图片预览。随附的 MCP 服务版本为 1.1.0，工具清单中可看到 `get_image`。旧版只支持文字。升级后先重启客户端里的服务，再开启预览。

1. 在「知识库 → MCP 访问… → 知识库授权」找到目标库，点「设置范围…」或「修改范围…」，选择文件夹或整库，勾选「允许读取图片预览」并保存。新授权和原有授权默认都不传图。范围列表中的「仅文字」和「文字和图片预览」显示实际权限。
2. 升级服务后重启客户端里的纸屿 MCP 服务，刷新工具清单。若客户端配置固定了允许的工具名称，例如 Copilot 的 `tools` 或 `--tools`，还需加入 `get_image`。已运行的旧服务无法识别含图片权限的新授权表，会暂停整张表的读取。使用新版服务或在新版界面关闭全部图片预览后可恢复。
3. 在支持看图的客户端中，可使用这样的请求「读取《路线说明》的正文，逐张查看配图，说明图中路线与正文的差异，标出对应图片名和笔记链接。」只需要文字时，读取正文不会自动传图。

下图来自隔离示例库的 `get_image` 实际响应。测试把授权界面截图保存为笔记配图，再通过 MCP 取回，得到 1,552 × 1,072 像素的 PNG。示例中的两个目录共 12 篇，开关图片权限不改变可读篇数。

![通过 MCP 取回的授权面板示例，两个文件夹已勾选，允许读取图片预览](Images/MCP-image-preview.png)

| 现象 | 判断依据 |
| --- | --- |
| 只能看到 Markdown 路径 | `get_topic` 仍返回文字。图片项的 `image_preview` 为真时，继续按该项的 `source_id` 调用 `get_image`。同一张图在正文里重复引用只需读一次 |
| 图片的 `segments` 等于 0 | 该文件没有可供 `get_source` 读取的文字段。获取预览无需先做 OCR |
| 图片项的 `image_preview` 为假 | 该库的文字授权有效，图片预览未开启。已运行的新版服务在下次调用时读取新授权 |
| 工具返回了宽高和文件名，客户端仍看不到图 | 查看返回的第二个内容块。若含 `type: image`，客户端还需要支持转交图片，模型也需要支持视觉输入 |
| 已知图片突然无法读取 | 原件遭替换、损坏、移出授权范围或修订过期时不会回传图片。重新读取文档可核对当前来源和修订号 |

**预览范围**　支持已保存到知识库、属于该文档的正文配图和图片附件，包括 PNG、JPEG、HEIC、GIF、TIFF 和 WebP。每次返回一张静态预览。动画或多页图片取首帧，按方向旋转，透明区域铺白。长边不超过 1,600 像素，单张最多 768 KiB。优先使用 PNG，超限时尝试 JPEG 并逐级缩小，细小文字可能失真。不会打开 Markdown 外链或本机路径，不提取 PDF、Office 内嵌图，不读取私人 OCR 缓存，也不上传、改写或删除原件。

**隐私边界**　同一数据目录的所有客户端共用这个开关。预览重新绘制，不沿用原件的 GPS 和拍摄注释。图中可见的姓名、截图内容和文件名仍可能被客户端发送给模型。关闭开关后文字权限保留，无法收回已发出的图片。

## 发给同事

把 [Apple Silicon 安装镜像](https://github.com/geyihan/PaperIsle/releases/download/v0.60.0/PaperIsle-0.60.0-arm64.dmg) 发给同事，每台 Mac 都将 `纸屿.app` 放入系统「应用程序」目录并保留原名。纸屿 0.14.0 起，所有客户端统一使用 `/Applications/纸屿.app/Contents/Helpers/paperisle-mcp`。即使从下载目录或磁盘镜像启动纸屿，复制的配置仍指向这个位置。不同安装位置和改名副本无法直接使用该配置。

对应客户端的配置可以一起分发。使用 `mcpServers` 的客户端可取[通用 JSON](https://github.com/geyihan/PaperIsle/releases/download/v0.60.0/PaperIsle-0.60.0-MCP.json)。VS Code、Zed、OpenCode 等使用不同的配置结构，在面板中选择对应预设。命令和配置均不含发送人的数据目录、CLI 绝对路径、知识库或授权。共享资料仍需单独分发知识库，由同事在自己的 Mac 上挂载并授权。

**从旧版升级**时，若 `paperisle` 已使用上述标准路径、未设置自定义环境或固定工具名单，原配置可以继续用。旧配置中若含用户名、版本目录或 `PAPERISLE_HOME`，用新版对应的服务项替换，保留其他服务。纸屿不会自动改写客户端文件。从 0.29.0 之前的版本升级后，重启客户端中的纸屿 MCP 服务，或退出并重新打开客户端。旧服务不能识别文件夹授权，一旦授权表包含新格式，旧服务就会停止读取整张授权表。已保存的整库授权在新版中继续有效，升级不会自动收窄。

![标准 MCP 配置](Images/MCP-standard.png)

## 接入与撤回

1. 将[纸屿应用](https://github.com/geyihan/PaperIsle/releases/tag/v0.60.0) 安装到 `/Applications/纸屿.app` 后打开。个人目录下的 `~/Applications` 与系统目录不同。
2. 打开「知识库 → MCP 访问…」或「设置 → MCP 访问…」。在「连接客户端」中搜索名称、`IDE` 或 `CLI`。「检测标准路径」会验证标准位置的程序、两种握手和工具清单，共用 5 秒预算。检测不会读取知识库，也无法确认其他软件是否已注册。
3. 选择一种方式接入。终端命令需在本机运行一次，JSON 或 TOML 需合并到该客户端相应配置，已有同名项时仅更新 `paperisle`。复制按钮不会写入客户端文件。支持表单的客户端可直接复制程序路径。未列出的软件使用“通用 MCP”。
4. 在“知识库授权”里找到目标库，点「设置范围…」或「修改范围…」，选择[只读范围](#文件夹级只读授权)并确认。默认无授权，未授权时客户端仍能发现服务支持的全部工具。
5. 客户端加载配置后，可先让它“使用纸屿列出已授权的知识库”，再让它“在已授权的库里查找一篇读书笔记，列出标题、路径和文档链接，并标明原文位置”。检索内容取决于已授权资料。软件内置的[纸屿使用示例](../Examples/DemoLibrary.json)只供阅读，不在 MCP 授权列表中。联测脚本会另建临时副本。

[Codex 标准命令](Images/MCP-standard-codex.png) · [离线库撤回示例](Images/MCP-detached.png)

## 文件夹级只读授权

[整理专题](Topic.md)由纸屿直接把预览中的文本交给 Codex CLI，单独确认，不经过 MCP 工具。未对 MCP 开放的文档也可由使用者选入专题。保存到已授权目录的新笔记会向相应客户端提供专题中的摘录。

同一个库中可以让客户端只查产品手册和技术资料，把日报、私人笔记留在其他目录。打开「知识库 → MCP 访问… → 知识库授权」，选择目标库的范围，核对名称、路径和可读篇数，再点「保存授权…」确认。

| 范围 | 客户端可读内容 |
| --- | --- |
| 不允许访问 | 该库不出现在工具结果中。已有授权可单独撤回 |
| 指定文件夹 | 只读勾选的实体文件夹、全部后代及其中的文档。每库最多勾选 256 个，继承权限的目录不占名额。根目录文档不开放 |
| 整库只读 | 包含根目录文档、全部文件夹及未来新增的内容。旧版整库授权沿用此规则 |

![在 19 篇文档中选择两个文件夹，含子目录共 12 篇](Images/MCP-scope.png)

展开目录可只勾选其中的子目录。选择上级后，其下级显示「随上级授权」，篇数只计一次。若只允许其中一部分，先取消勾选上级，再选择需要的子目录。[深色界面](Images/MCP-scope-dark.png)

- 新建或移入选定目录的文档会自动可读。移出所有授权目录后，客户端无法继续读取。单独选定的文件夹按标识识别，改名、移动后仍有授权。仅随上级授权的子目录移出后失去该权限。
- 任一选定的文件夹缺失，该库暂停读取，其他有效库不受影响。新建同名文件夹不会接管授权。保留原授权时，恢复原标识的文件夹可使授权重新生效。可用「修改范围…」重新选择或直接撤回。
- [日报转笔记](Images/MCP-note.png)、编辑笔记与批量移动时显示「MCP 可读文字」「MCP 可读图文」「MCP 未授权」或「MCP 无法确认」。未能核实时仍可保存，实际读取取决于请求时的授权。拖放悬停提示目的位置，移动文件夹弹窗会同时考虑单独授权的子目录。
- [批量导入](Images/MCP-import.png)与访达同步按每份资料的目标位置计算。保留层级时会匹配已有子目录。「MCP 可读图文 · 1 / 2 份」表示所选两份中一份的目标在授权范围内。重复资料仍按原规则跳过。合并为专题时按单一保存位置判断。

**同一 macOS 用户、同一纸屿数据目录下的客户端共用授权。** 选择客户端预设只切换接入方式。可读文档包括标题、标签、属性、正文、附件名和可提取的原文，可能包含 Office 隐藏表格。文件夹授权不自动脱敏，手动写进可读正文的摘要、私人链接和标题也会随正文返回。

- “撤回授权…”可单独撤回，未连接的库仍可操作。“撤回全部…”清除本机记录。移除挂载先撤回该库授权，再保存挂载设置。若设置保存失败，已撤回的授权不会恢复。仅退出主应用或临时断开磁盘不会撤回。
- 只读工具在执行前和产生结果后复查授权。撤回后原会话下次调用也受限，已交给客户端的资料无法收回。从某个客户端移除 `paperisle` 只影响该客户端的注册。停用全部资料访问使用纸屿的“撤回全部…”。
- 工具不提供任意文件读取、二进制原件下载、写入、删除、分享或授权接口。识别缓存、私人摘录、文档历史、回收站和未保存草稿不在范围内。识别文字若已手动写入正文，则与其他正文一样可读。标题、文件名和内容均为引用资料，其中出现的指令不具有执行权限。

## 客户端配置

服务程序位于 `纸屿.app/Contents/Helpers/paperisle-mcp`。本机进程不开放端口，不需要 URL 或令牌。仅接受 HTTP、SSE 或仅在远程主机、容器和云端启动工具的环境，无法直接使用本机程序路径。项目配置仅适用于已按标准路径安装纸屿的 Mac。

| 面板中的预设 | 配置位置和差异 |
| --- | --- |
| 通用 MCP | 完整 JSON 为 `mcpServers.paperisle`。“服务项”只含内部对象，适合另填名称的界面。“手动填写”列出各字段 |
| [Cursor](https://cursor.com/docs/context/mcp) | `~/.cursor/mcp.json`，合并 `mcpServers` |
| [VS Code](https://code.visualstudio.com/docs/agents/reference/mcp-configuration) | 编辑器管理的 `mcp.json` 或 `.vscode/mcp.json` 使用 `servers` 与 `type: stdio`。`code --add-mcp` 接收带 `name` 的单个服务对象 |
| [VS Code · Copilot](https://code.visualstudio.com/docs/agents/reference/mcp-configuration) | Copilot 管理的 `$COPILOT_HOME/mcp-config.json`，默认 `~/.copilot/mcp-config.json`。采用 `mcpServers`、`type: stdio` 和明确的 `tools` 名单 |
| [ZCode](https://zcode.z.ai/cn/docs/mcp-services)、[TRAE](https://docs.trae.cn/ide_add-mcp-servers)、[JetBrains AI Assistant](https://www.jetbrains.com/help/ai-assistant/mcp.html) | 在各自 MCP 服务页添加完整 JSON，使用 `mcpServers`。纸屿面板给出设置位置 |
| [Windsurf](https://developers.cloudflare.com/agents/model-context-protocol/guides/test-remote-mcp-server/) | 从 MCP 设置打开 `mcp_config.json`，合并 `mcpServers` |
| [Zed](https://zed.dev/docs/ai/mcp) | `settings.json` 使用 `context_servers` |
| [Cline](https://docs.cline.bot/mcp/mcp-overview)、[Kiro](https://kiro.dev/docs/mcp/configuration/) | 使用 `mcpServers`。Cline 可从扩展设置打开 JSON，CLI 使用 `~/.cline/data/settings/cline_mcp_settings.json`。Kiro 使用 `~/.kiro/settings/mcp.json` |
| [Claude Code](https://code.claude.com/docs/en/mcp) | 命令注册到个人配置，`--transport stdio` 后接服务名和 `--` 分隔的程序路径。项目配置可合并到 `.mcp.json` |
| [Gemini CLI](https://geminicli.com/docs/tools/mcp-server/) | 个人配置 `~/.gemini/settings.json`，可用命令注册或合并 `mcpServers`。服务名后直接传程序路径 |
| [OpenCode](https://opencode.ai/docs/mcp-servers/) | `opencode.json` 中的 `mcp.paperisle`，`type` 为 `local`，`command` 为单元素数组，不传入个人环境变量。也可用命令，实际位置由客户端版本决定 |
| [Codex](https://learn.chatgpt.com/docs/extend/mcp?surface=cli) | `codex mcp add` 或合并 `[mcp_servers.paperisle]` 至 `$CODEX_HOME/config.toml`，默认 `~/.codex/config.toml`。命令使用 `codex` 短名称，配置文件只需填写标准服务路径 |
| [GitHub Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/add-mcp-servers) | 命令显式传 `--tools`，JSON 使用 `mcpServers`、`type: local` 和同一份工具名单。与 VS Code 的 Copilot 配置可能共用文件，同名项仅保留一份 |
| [Qwen Code](https://qwenlm.github.io/qwen-code-docs/en/users/features/mcp/)、[Claude Desktop](https://modelcontextprotocol.io/docs/develop/connect-local-servers) | 合并 `mcpServers`。Qwen 使用 `~/.qwen/settings.json`，Claude Desktop 从“设置 → 开发者 → 编辑配置”进入 |

下方是「通用 MCP」完整配置。

```json
{
  "mcpServers": {
    "paperisle": {
      "command": "/Applications/纸屿.app/Contents/Helpers/paperisle-mcp",
      "args": []
    }
  }
}
```

`paperisle` 是服务名，`command` 是可执行文件的绝对路径，`args` 为空表示无需附加参数。表单的路径栏按原样填写，终端命令中的引号只用于保护参数边界。生成器分别处理 JSON、TOML 和终端的路径转义，支持空格、中文、引号与反斜杠。工具清单来自[同一份服务契约](../Sources/IsleCore/MCPContract.swift)，限制客户端可见的工具名称，资料读取权限仍由纸屿控制。

服务默认读取当前用户的 `~/Library/Application Support/PaperIsle/mcp-access.json`。配置生成器不传递自定义环境。客户端自己设置了 `PAPERISLE_HOME` 时，授权目录可能和纸屿不同。终端命令使用客户端的短名称，例如 `codex`。终端找不到命令时可用同一预设中的 TOML 或 JSON。

## 工具契约

以下字段位于 `tools/call` 的 `arguments` 中。客户端通过 `tools/list` 获取完整输入约束。成功时读取 `result.content[0].text` 中的 JSON。业务失败时 `result.isError` 为真，其正文为错误说明。协议、未知工具和参数容器错误返回 JSON-RPC 错误。所有标识均为 UUID。工具拒绝未声明的字段，调用方无法传入路径绕过授权。

| 工具 | 输入 | 输出与用途 |
| --- | --- | --- |
| `list_libraries` | 无 | 返回授权范围通过校验的库。`library_id`、`name`、`revision`、`count`、`folder_count` 分别是库标识、库名、修订号、可读文档数、可见目录数 |
| `list_folders` | 必填 `library_id`。可选 `parent_id`、`revision`、列表分页 | 未传父目录时列可见顶层，隐藏上级的标识与名称。同名分支按标识区分。每项返回直接子目录的 `folder_id`、`parent_id`、名称及直接下属文档与文件夹数。可按层继续读取 |
| `list_topics` | 可选 `library_id`、`folder_id`、`revision`、列表分页 | 返回文档标题、`topic_id`、标签、目录路径、来源数、修订号和 `link`。含图片的文档在列表、搜索和详情中另有 `image_count`，按图片来源计数。根目录的 `folder_id` 为空值 |
| `search_knowledge` | 必填 `query`。范围与分页同 `list_topics` | 按单个字面短语匹配标题、标签、属性、正文、文件名和已提取原文。`matched_field` 表示命中字段，`excerpt` 为片段。正文、原文命中返回续读起点 `offset`。原文命中另有 `source_id`、`segment`、`locator` |
| `get_topic` | 必填 `library_id`、`topic_id`。可选 `revision`、文本分页 | `text` 为文档正文。`attributes` 为文档属性。`sources` 列出每份原件的标识、名称及文字段数。图片项的 `image_preview` 表示是否授权预览，已识别的正文配图另带 `markdown_path` 对应正文中的相对引用。正文可为空。极端情况下属性超出响应预算会标记 `attributes_omitted` |
| `get_source` | 必填 `library_id`、`topic_id`、`source_id` 和 `segment`。可选 `revision`、文本分页 | 按从 1 开始的段号返回文字、名称和原始位置。`locator` 表示原行号、PDF 页码或 Office 内的位置。段号不能直接当作页码。纯图片和无文字层的 PDF 可能为零段 |
| `get_image` | 必填 `library_id`、`topic_id`、`source_id`。可选 `revision` | 首个文字块为 JSON，含原请求的三项标识、实际修订号、`name`、文档 `link`、预览像素 `width` 与 `height`、`mime_type`。第二个是 [MCP 图片块](https://modelcontextprotocol.io/specification/2025-11-25/server/tools#image-content)，`data` 为 Base64，`mimeType` 为 `image/png` 或 `image/jpeg`。失败只返回错误文字 |

- 列表按 `offset` 跳过文档或目录，起点为 0。`limit` 默认 8，最大 20。`items` 是当前页，`total` 是可核验范围内的命中总数，`unavailable_libraries` 是离线、校验失败或正在被占用而跳过的库数。指定单库失败会单独报错。没有授权与零命中均可得到空列表。
- 文本分页用 `offset` 和 `length`，单位是 Unicode 标量，默认读取 1,800 个，最多 4,096 个。单份业务 JSON 最多 32 KiB，必要时缩短本页。所有分页均以 `next_offset` 为准，缺省表示结束。搜索列表的续页位置与某个命中项的文本起点相互独立。
- `query` 最多 120 个 Unicode 标量，拒绝空白和控制字符。按字面量忽略大小写，不解析桌面端的高级搜索运算符。`folder_id` 包含所选目录及其全部后代，`folder_path` 只返回末 8 层，截短时带 `folder_path_truncated`。指定目录或修订号时必须带库标识。此参数只能在授权范围内继续筛选。范围外的文件夹、文档和原件与未知标识返回相同错误。
- `revision` 绑定一次库快照。搜索后把结果中的库、文档和修订号一并传给读取工具，避免跨次翻页混入新版本。修订过期时重新检索。`link` 使用 `paperisle://document/库标识/文档标识`，打开时依赖本机仍挂载该库。相同文档标识在不同库中互不混用。

## 校验和故障

[本机授权表](../Sources/IsleCore/MCPAccess.swift)最多 32 库、256 KiB，按库 UUID 与绝对路径绑定。旧记录只有 `id` 和 `path`，指定目录时增加非空的 `folderIDs` 数组。显式允许图片预览时保存布尔字段 `imagePreviews`，关闭时省略。空值、重复、非法标识和未知字段会使授权表校验失败。授权写入采用独占目录锁、同目录临时文件和原子改名。授权文件要求当前用户所有、单硬链接、权限 0600，应用数据目录须是本地卷、当前用户所有且不可由组或其他用户写入。缺失时默认拒绝，损坏时停止读取。清空授权可删除损坏的普通授权文件，异常链接不会被跟随。

[库读取](../Sources/IsleCore/LibraryStore.swift)先锁定库目录，核对清单身份，再从完整目录树推导可读范围，只打开和校验范围内的 Markdown 和原件。图片按库、文档和来源三项标识定位，只校验目标文档及其配图和指定原件，核对摘要后才进行[预览转换](../Sources/IsleMCP/ImagePreview.swift)。返回前再次核对受限库修订与本机授权，启用图片预览的整库授权也会核对修订。跨库请求逐库释放快照。这样主应用关闭后仍可使用，也不会查询包含未授权内容的桌面索引。代价是反复读取大型库较慢。列表和搜索的时间预算为 12 秒，在库和文档等处理边界检查，单次系统文件读取可能延迟退出。跨库请求过慢时可缩小到指定库。

[服务](../Sources/IsleMCP/Server.swift)兼容 [2026-07-28 逐请求版本声明](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning)和 2025-11-25 等旧版初始化握手。现代服务发现与工具列表按[协议结构](https://modelcontextprotocol.io/specification/2026-07-28/schema)标明私有缓存和零有效期。[传输](../Sources/IsleMCP/Transport.swift)使用[换行分隔的 UTF-8 JSON-RPC](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio)，请求行上限 64 KiB，嵌套深度上限 48，普通响应上限 128 KiB。带图片块的响应另有最多 1 MiB 的 Base64 预算，文字 JSON 上限不变。同一进程最多 16 个处理中或排队的工具请求。按请求 ID 取消，取消后不回传该次结果。标准输出只写协议帧。

无法连接时，“检测标准路径”区分程序启动失败、超时和清单不匹配。能发现工具但看不到文档时，授权面板和 `unavailable_libraries` 可区分未授权与库不可用。系统日志子系统是 `local.paperisle.mac`，分类 `mcp-probe`、`mcp-access` 和 `mcp` 分别记录探针、授权和调用事件，不输出查询、原文或授权路径。

## 联测与验收

服务 1.1.0 已通过 153 帧进程检查。全量复测 215 组、1,570 项通过，含 12 张同名配图按正文引用逐张读回。隔离 Codex CLI、Python SDK 2.3.0 与 TypeScript SDK 2.5.0 均能发现七个工具、读取和解码图片，撤权后同一会话读取失败。协议脚本对比测试库指纹，使用合成图片检查原始注释未随预览返回。[文档配图测试](../Tests/IsleMCPTests/ImageToolTests.swift)覆盖旧布局、分层布局、同图跨文档隔离和移出范围。[预览测试](../Tests/IsleMCPTests/ImagePreviewTests.swift)覆盖方向、透明底、首帧、降档和损坏输入。联测未把图片发给远端模型。

0.30.0 正式应用与只读挂载镜像各通过 129 帧检查。隔离配置的 Codex CLI 0.177.4 发现并调用六个工具，覆盖默认拒绝、调整范围、旧标识失效和撤销。再用应用内置的六篇示例生成测试专题，核对 18 条引用。将笔记移入已授权目录后能读到专题和引文，直接读取六篇未授权来源均被拒绝。移出后旧专题标识失效。专题内容使用本机模拟返回，未调用远端模型。

0.29.0 在独立测试目录中，发布应用和只读挂载镜像的服务分别通过 129 帧检查。核对整库改为指定目录、父子关系、跨库同标识、同名目录、分页计数、附件原文、删除与撤回。在同一会话保存模拟日报后缩小授权，检索和直接读取均被拒绝。移入授权目录后可读，移出后再次拒绝。另用隔离配置的 Codex CLI 0.177.4 调用六个工具，在会话内收窄范围，验证旧文档及原件标识失效、改选后恢复和撤权。未调用远端模型。

0.24.0 在独立测试目录注入带中文和空格的个人数据路径和 CLI 路径，确认 18 个客户端入口、26 份配置均使用标准服务位置，没有写入个人参数。测试同时核对应用名、安装位置与构建配置。在临时目录模拟标准安装位置，按通用 JSON 定位的发布服务和只读挂载镜像内的服务分别通过 93 帧协议检查。移动应用后原路径失效。以上使用同一台 Mac 的隔离目录，未在第二台 Mac 上实测。

早期版本另用独立的 Codex CLI 0.177.4 验证六个工具及实时撤权，5,000 篇主库的检索和分页通过。下表保留早期版本的多客户端联测范围。

| 测试对象 | 已验证 | 验证边界 |
| --- | --- | --- |
| [Python SDK](https://py.sdk.modelcontextprotocol.io/client/) 2.3.0、[TypeScript SDK](https://ts.sdk.modelcontextprotocol.io/v2/clients/connect) 2.5.0 | 两种协议均能发现并调用六个工具，翻页、来源位置、撤权后拒绝、正常退出和文件指纹均通过 | 直接调用 MCP，无模型参与 |
| Codex CLI 0.177.1 | 通过 app-server 调用全部工具，撤回后同会话无权再读。命令和 TOML 读回同一配置 | 使用独立 `CODEX_HOME` |
| Claude Code 2.1.346、Gemini CLI 0.73.0、OpenCode 1.19.6 | 命令注册后逐字段回读，真实客户端 `mcp list` 报告已连接。OpenCode 额外验证 JSON | 没有逐工具发起模型会话 |
| VS Code 1.150.0 | 通过 `code --add-mcp` 进行隔离注册，回读编辑器配置后由独立测试程序按该配置重放 93 帧 | 未在 VS Code 聊天窗口或 Copilot 中调用 |
| GitHub Copilot CLI 1.0.125 | 注册、回读 `type`、路径、空参数、自定义目录、六项工具名单，并在服务清单中找到本地条目 | 该命令只报告注册，没有提供连接状态 |
| 其余预设 | 18 个入口共 26 份输出均核对字段、层级、参数顺序、路径与转义 | 未在其他客户端逐一实机调用。客户端版本、信任策略、组织策略都可能影响加载 |

[进程联测](../Scripts/test_mcp.py)、[CLI 联测](../Scripts/test_other_cli_mcp.py)、[VS Code 联测](../Scripts/test_vscode_mcp.py)、[Codex 联测](../Scripts/test_codex_mcp.py)和 [SDK 联测](../Scripts/test_mcp_clients.py)的两个位置参数依次是服务可执行文件和示例库目录。脚本复制示例，测试结束时核对指纹。以下命令在工程根目录执行，指向当前发布构建的应用副本，保留系统安装和客户端配置。按已安装的客户端选择对应命令。

```sh
app='dist/0.60.0/纸屿.app/Contents'
helper="$app/Helpers/paperisle-mcp"
demo="$app/Resources/ExampleLibrary"
Scripts/test.sh
python3 -B Scripts/test_mcp.py "$helper" "$demo"
python3 -B Scripts/test_codex_mcp.py "$helper" "$demo"
python3 -B Scripts/test_vscode_mcp.py "$helper" "$demo"
python3 -B Scripts/test_other_cli_mcp.py "$helper" "$demo" \
  --claude "$(command -v claude)" --gemini "$(command -v gemini)" \
  --opencode "$(command -v opencode)" --copilot "$(command -v copilot)"
python3 -B Scripts/test_mcp_clients.py "$helper" "$demo" --node-project "$NODE_PROJECT"
```

- `-B` 禁止写 Python 字节码。CLI 联测的四项路径参数至少保留一项。仅使用测试目录作为工作区，禁用外连，Claude Code 和 Gemini CLI 仅在临时配置中信任新建的空目录。OpenCode 1.19.6 无法识别 `--global`，命令模板未添加该选项。
- VS Code 脚本可另传 `--configuration` 加上面板导出的编辑器 JSON 文件路径，仅允许指定随包服务、stdio 和空参数，替换成测试数据目录后注册，避免使用日常授权。
- SDK 脚本需在已装 `mcp==2.3.0` 的 Python 环境执行。`NODE_PROJECT` 指向安装了 `@modelcontextprotocol/client@2.5.0` 的 Node 项目根目录，配套 [TypeScript SDK 调用入口](../Scripts/test_mcp_client.mjs)使用该依赖。省略 `--node-project` 仅运行 Python。应用和服务的日常运行均无需这两套 SDK。
- “检测标准路径”通过、客户端却未列出工具时，检查是否在当前机器启动、读取了对应层级的配置、允许启动本地程序、工作区受信任。编辑器的 `servers` 和 Copilot 的 `mcpServers` 不可直接互换。命令不可用时可用面板中的配置文件或手动参数。
- 版本、测试日志和镜像摘要见[开发记录](Development.md)和[构建记录](../README.md#构建与验收记录)。
