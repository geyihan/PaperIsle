# 开发检查与存储契约

本页对应[阶段 00 至 09](Roadmap.md#工程与产品路线)。发布验收仍按 [AGENTS.md](../AGENTS.md) 执行。开发检查不会创建 Release 或替换系统中的纸屿。

## 0.66.0 任务与资料回归

- 在隔离目录读入旧计划，加入两条跨库资料，重启后逐条解除。检查原始 Markdown 行、回执文件和升级备份。重复键、空数组、超限、备份损坏、并发修改须拒绝写入。格式 9 和 10 由实际保存的数据决定，参见[回退说明](Planner.md#计划升级和回退)。
- 在同名客户下创建同名项目，选择父目录及其子目录，分别查询原文段落、OCR 页、属性、任务备注和项目。被排除、未绑定、已卸载或同名重建的目录不能提供结果。检查单项目范围，手动查找其他文档需明确切到「跨库关联」。
- 两个库各 100 个文档标识，10,000 项任务中每十项一项失联。每项有效任务关联主来源和两条补充资料，反查应返回 27,000 条关系，缺失记录不命中。计时只作诊断，不以硬编码耗时作为通过条件。
- 对比工作日报与工作周报的默认输出、手动附链接和写作素材。周报仅输出精选成果的可用链接，日报同一链接只输出一次。未挂载库不提供标题。
- 使用模拟资料检查简白和雾青窗口。窄窗切换检查器，原生输入框组词期间禁止切换，提交并撤销后重新允许切换。此检查不能替代所有第三方输入法、VoiceOver 和真实 OmniFocus 账户联测。

## 0.65.0 写作交互回归

在独立临时库中准备同名标签、未保存的修改、包含中文和 Go 代码的笔记、表格与配图。用下面的命令复核布局、标签命中、列表操作、图片保存和表格选区。发布前再单独运行不带筛选的全套测试。

```sh
Scripts/test.sh --filter 'WritingInteraction|WritingWorkspace|MarkdownLineMove|MarkdownListIndent|ImagePaste|MarkdownInlineTable|NavigationTarget|WritingPaneLayout'
```

- 保持正文选区，切换写作目录、文档信息、大纲、参考文章和专注模式。窗口缩至最小时仍可保存。还原宽度后检查目录偏好和正文选区。
- 在目录或表格内进行输入法组词。候选文字确认前，不能因切换文章或换格而丢失文字。检查同名标签两端、标签间隙和未保存确认。
- 从代码标题栏复制代码，核对结果不含标记。列表中间插入后检查连续编号和手动跳号。表格末格按 Tab 后撤销，确认正文与结构一并回退。
- 拖动配图右下角后撤销、重做、保存并重开，核对原图只保留一份。拖动期间更改正文，再松手时不能套用旧的范围。

## 从干净检出开始

在 Apple Silicon Mac 的仓库根目录运行。需要支持 Swift 6 的 macOS 工具链、Swift Testing、macOS SDK 和 Python 3。可用 `swift --version` 和 `xcode-select -p` 确认当前环境。

```sh
python3 -I -B Scripts/test_checks.py
python3 -I -B Scripts/test_distribution_policy.py
python3 -I -B Scripts/test_distribution.py
python3 -I -B Scripts/check_concurrency.py
Scripts/test.sh
Scripts/package.sh debug
```

| 命令 | 输入与输出 | 失败时核对 |
| --- | --- | --- |
| `test_checks.py` | 只创建短时测试进程，验证常规退出、异常信号、超时、取消、非法配置和诊断计数 | 测试进程忽略终止信号时也要能清理。Python 参数 `-I` 隔离用户包和路径，`-B` 避免生成字节码缓存 |
| `test_distribution_policy.py` 和 `test_distribution.py` | 用模拟数据验证身份、签名参数、镜像检查、回执与发布说明 | 不读取凭据或联网。阶段 08 的[真实镜像演练与换签检查](Distribution.md)另行执行 |
| `check_concurrency.py` | 在独立临时构建目录执行完整严格并发检查，结束后清理。比较[基线](../Config/ConcurrencyBaseline.json)，报告新增和减少的告警数 | 编译失败或同一源文件、同一告警文本的不同位置数超出基线即失败。对新增诊断先查代码与 SDK 差异，不能自动扩充基线 |
| `test.sh` | 构建并执行 Swift 测试，兼容 Command Line Tools 与 Xcode。原样转发 SwiftPM 参数，例如 `Scripts/test.sh --filter StorageContractTests` | 返回原测试状态。计时包含构建，筛选运行仅用于定位，验收仍跑全量 |
| `package.sh debug` | 编译应用与助手，组装本地调试包和内置示例 | 失败时检查工具链、图标生成、临时签名和示例校验，无需发布凭据 |

`PAPERISLE_TEST_TIMEOUT_SECONDS` 默认为 1800，接受 1 至 7200 的 ASCII 十进制整数，最多四位。空值、超界、空格和符号均在启动前拒绝，退出码为 2。超时返回 124，取消返回 128 加信号编号。清理时只向本次启动的进程组发送 TERM，宽限 2 秒后再发 KILL。无法确认清理返回 125，命令启动失败返回 126。子进程也可能自行返回相同状态码，可结合看门狗的错误信息判断。

严格检查对同一行列的重复诊断去重，保留 `<unknown>` 诊断。换行或插入注释不会消耗告警额度。相同文件、相同文本的一处问题若恰好替代另一处，计数无法识别该变化，仍需审查差异。忽略链接器路径提示和源码摘录。基线只覆盖生产目标，Swift 测试另行编译。IsleCore 和 IsleStorage 使用 Swift 6，其余目标仍使用 Swift 5 语言模式。

## 验证实际助手

完成 debug 打包后，从同一份配置读取应用名与助手名，针对内置示例执行进程联测。

```sh
app="$(plutil -extract CFBundleName raw Config/Info.plist)"
helper="$(plutil -extract PaperIsleMCPExecutable raw Config/Info.plist)"
bundle="$PWD/.build/$app-debug.app/Contents"
python3 -I -B Scripts/test_mcp.py "$bundle/Helpers/$helper" "$bundle/Resources/ExampleLibrary"
```

第一个参数为助手可执行文件，第二个参数为内置示例目录。脚本在临时用户目录内验证握手、内容与图片读取、异常输入和撤权，不读取个人授权或连接外部客户端。

本版提供本机检查脚本，未启用托管工作流。计划在推送、拉取请求和手动触发时串行执行这些步骤，使用 GitHub 的 [macOS 运行器](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)，仓库权限只读，不持久化检出凭据。任务总时限 60 分钟，另有分步时限。本地通过不代表托管运行器已经通过。

## 阶段 01 的接口边界

[接口定义](../Sources/IsleCore/StorageContracts.swift)保留现有同步调用约定。桌面端继续在后台执行文件 I/O，原有库锁、完整性校验、历史和回退流程仍由原实现负责。

| 接口 | 调用处 | 约束 |
| --- | --- | --- |
| `LibraryReading` | 启动装载、专题生成前后的磁盘核验 | 整库读取返回带库 ID 和修订号的快照。选区只供比对，空、超限或缺失 ID 必须失败 |
| `DocumentWriting` | 文档历史保存 | 传入原始快照、文档、原件增删、双链和图片策略。写锁内再次核对库身份、修订及内容。失败时清理本次待提交的历史，不删除旧记录 |
| `AuthorizedLibraryReader` | MCP 工具调用 | 由本机授权表绑定库与范围。工具仅传文档和来源 ID、可选的内容修订号。图片授权单独判断，过期修订与非法输入分开处理 |

读取前后校验本次授权文件的身份和变化时间。请求共享一个打开的授权文件描述符，读取文档时不占用授权目录锁。返回前再次核对贡献内容的清单版本及最新授权集合。即便撤回后重新授予相同范围，旧请求也不能沿用新授权。任何库的授权表发生替换时，其他库正在生成的结果也可能被保守丢弃，可重新发起读取。

## 阶段 02 的凭据与撤权检查

- **授权入口**　[分发器](../Sources/IsleMCP/Server.swift)允许无凭据握手、探活和发现工具。两种协议的全部工具调用在排队之前校验环境凭据。传入的名称、请求参数和库 ID 不能选择身份。使用临时凭据测试未初始化请求、非法凭据、同库不同目录、同文档不同图片权限。
- **旧表与新版**　旧数组只供手工转入。首次变更写入版本 2 的授权表，待转入和已授权的条目均明确标注范围。测试移除目录列表、混用整库和文件夹、迁移时扩大范围、重复转入、过期快照与异常文件权限。失败保留原记录，授权表损坏时仅允许安全清空普通文件。
- **返回时机**　[工具执行](../Sources/IsleMCP/Tools.swift)前后校验范围。授权修订号与库内容修订号独立。审计写入后，[输出端](../Sources/IsleMCP/Transport.swift)在取得输出锁并完成序列化后，写出前再核对客户端快照。测试先构建可读结果，再移除客户端，检查最终帧不包含正文。不在阻塞写入期间持有授权表锁，已开始交付的数据无法追回。
- **本机记录**　[MCPAudit](../Sources/IsleStorage/MCPAudit.swift)在应用支持目录内使用独立的 `MCPAudit/events.json`，目录权限 0700，文件权限 0600。最多保留 200 条，总大小不超过 64 KiB。工具判断通过后仍可能遇到撤权或传输故障，记录不能证明客户端收到了数据。并发写入、损坏、链接、权限和留存限制均用临时目录验证。
- **配置与数据**　JSON、TOML、公开命令和复制清理使用合成凭据和独立测试剪贴板。面板预设通过格式测试不等于所有外部客户端都已实测。客户端持有的凭据是授权依据，共用同一份配置就会共用权限。新助手不自动改写外部客户端配置。具体操作见[独立授权](MCP.md#客户端独立授权)。

当前目录依赖受校验的纸屿清单，阶段 05 才处理开放文件系统的同名替换和歧义身份。外部直接修改受管文件仍可能触发校验失败。

## 阶段 03 的工作区状态

[Workspace](../Sources/PaperIsle/Workspace.swift) 继续协调窗口、挂载库和本机设置，保留原来的视图绑定与菜单入口。三个子对象在主线程上通过 Observation 更新各自的使用者。这轮没有修改库格式、MCP 授权或 OmniFocus 写入协议。

| 状态归属 | 输入与处理 | 需要防止的回归 |
| --- | --- | --- |
| [编辑标签和草稿](../Sources/PaperIsle/WorkspaceEditors.swift) | 标签顺序和当前标签一起更新。保存、整理和重载共用一条草稿写入队列，进入队列后核对原记录和正文的 UTF-8 字节。 | 同名标签互相覆盖，清理旧稿误删新稿，切换标签后仍沿用上一个库的命令目标。 |
| [计划中心](../Sources/PaperIsle/WorkspacePlanner.swift) | 窗口可见性、应用是否活跃、编辑和写回状态共同决定能否刷新。首次使用才加载归档，重复打开时复用服务。 | 启动知识库就读取计划，重复创建同步任务，编辑期间触发刷新。 |
| [库选择和索引](../Sources/PaperIsle/WorkspaceSelection.swift) | 切换范围立即清除旧行和勾选。只更新其中一个库时，先移除该库过期的结果，再用新结果核对勾选。索引仍覆盖全部挂载库。 | 旧行仍可点选，跨库同 ID 文档混淆，保存另一库时丢失当前库的勾选。 |

[搜索请求](../Sources/PaperIsle/WorkspaceSearchSession.swift)各有独立标识。只有当前请求可以更新结果、解除忙碌状态或消费回车。[OCR 刷新](../Sources/PaperIsle/WorkspaceSearch.swift)延续同一次搜索的阅读目标与历史恢复信息。新查询和切库取消旧请求，进入编辑标签则只取消自动打开，保留后台检索。历史目标不再匹配时回到列表。

运行 `Scripts/test.sh --filter Workspace` 定位问题，最终验收运行 `Scripts/test.sh`。切库测试用临时目录创建两个真实的库，放入同名、同文档 ID 的笔记，核对保存后的文件、历史记录、命令目标以及搜索结果。OCR 时序测试主动触发文本层变化，计划测试使用替身，不需要个人知识库或 OmniFocus 账号。Swift 测试覆盖命令所依赖的状态变化。

本机另用调试构建的目标文件启动独立测试实例，将 `PAPERISLE_HOME` 指向临时目录。先打开示例笔记，再连续新建两个标签，依次执行「上一个笔记标签」「返回知识库」「下一个笔记标签」。按 macOS 打开菜单时的流程请求更新后，分别用菜单动作和应用内快捷键事件验证。「编辑当前文档」仅在回到阅读器后恢复可用，「返回知识库」仅在选中编辑标签时可用。两轮均通过。该检查需要图形会话，未接入 CI。

## 阶段 04 的存储模块

[SwiftPM 目标](../Package.swift)中，IsleStorage 单向依赖 IsleCore。核心保留文档模型、内容校验和[读写及授权契约](../Sources/IsleCore/StorageContracts.swift)。[存储实现](../Sources/IsleStorage/LibraryStore.swift)负责清单、目录、原件、事务、备份和授权读取，沿用现有锁和版本检查。应用、MCP 助手和示例生成器显式依赖两个目标。更换存储实现时，核心模型和调用方可以沿用这些契约。

[位置检查](../Sources/IsleStorage/LibraryLocation.swift)在调用方已打开的目录上检查知识库标记。导入、文件夹同步、本机索引与历史目录只能在确认标记缺失时按普通目录处理。失效的符号链接仍算标记，无法检查时拒绝继续。首次发布中断后，只有确认清单缺失才按尚未发布处理。清理历史前仍核对归档位置、文档数量和目录内容，发现额外文件则保留快照。

| 复验命令 | 核对内容 |
| --- | --- |
| `swift build --target IsleCore` 与 `swift build --target IsleStorage` | 分别构建两个模块。核心和核心测试无需导入存储实现。 |
| `Scripts/test.sh --filter IsleStorageTests` | [旧格式样本](../Tests/IsleStorageTests/StorageCompatibilityTests.swift)直接构造格式 1 的清单和 Markdown，打开时逐字节核对文件未被改写，保存后核对库和文档标识。另测[目录与快照](../Tests/IsleStorageTests/LibraryLocationTests.swift)、过期写入、事务回退和图片移动。 |
| `Scripts/test.sh` 与[实际助手联测](#验证实际助手) | 检查跨模块调用、客户端隔离、目录限制、撤权和图片授权。 |

本机另外保留拆分前后的两份程序，用临时平铺库和分层库双向验证。先由一份程序建库并写入中文正文和文本附件，另一份程序修改正文，再用原程序重开核对库标识、布局、正文和附件。反向重复同一流程。另用带空格和中文标题的笔记测试图片，建库后用另一份程序将笔记移入下级目录并选择随文移动，再由原程序读回。核对库、文档和原件标识，直接解析磁盘上的 Markdown 相对链接，逐字节比较 `.assets` 中的 PNG 和原图。该检查依赖两份构建产物，未接入 CI。

本阶段没有迁移用户知识库，也没有引入外部编辑监听或冲突合并。格式兼容结论仅覆盖存储拆分，阶段 02 的客户端授权迁移要求仍然有效。

## 阶段 05 的 Markdown 库与身份

0.61.0 在「新建知识库」提供「以 Markdown 文件为准（实验性）」，默认关闭。启用此选项的新库和主动迁移后的库采用格式 7。旧库仍用原有清单和校验，打开、刷新、整理磁盘目录均不会自动转换。发布版 0.60.0 不支持新格式。

| 位置 | 数据来源与写入规则 |
| --- | --- |
| `paperisle.json` | 只记录格式、库标识和库名。普通正文编辑不改写这个文件。 |
| `Wiki/目录/笔记.md` | UTF-8 正文、文件名与所在目录决定内容、标题和归属。文档头的 `paperisle-id` 使用 UUID，`tags` 支持数组和简单列表。保留其他编辑器的 `id`、自定义字段和注释。只解析受支持的文档头语法，标识重复、标签格式不明确、文件超限或未闭合时中止读取。 |
| `Wiki/目录/.paperisle-folder` | 每个受管子目录都有独立标识，移动目录时随目录保留。`Wiki` 根下不使用此标识，意外出现时停止读取。目录授权还需[本机身份核对](MCP.md#客户端独立授权)。 |
| `Wiki/目录/笔记.assets/` 和 `Sources/` | 应用管理的配图以相对路径显示。应用内移动时保留随文移动或保留原位置的选择。原件继续按内容摘要校验。外部工具移动文件时需自行维持有效的图片链接。不会按任意 Markdown 路径收集本机文件。 |
| `.paperisle/<UUID>.json` | 按对象保存原件信息、手工绑定、排序、扩展属性及必要的名称或配图位置等例外。正文、标签和全库文档列表无需另存。搜索索引、历史、设备偏好与授权留在本机。 |

### 外部文件处理

1. 在外部编辑器保存后可手动刷新或重开，阶段 06 增加自动刷新。保留标识的文档即使同时改名和修改正文也沿用原身份。正文里的双链可按唯一标题重建，同名多解不猜测。手工绑定的目标消失时保留缺失提示，不按同名重新绑定。
2. 缺少标识的文件或目录进入待确认列表。当前库暂停正常写入和新授权。在可写库根菜单选「确认外部文件身份」，按路径逐项确认。「写入新标识」分配独立身份。文档还可选择「恢复原标识」，需要明确提供仍未被占用的旧 UUID。手动刷新时，同位置或正文摘要一致的旧文档仅作为候选，最多列出 8 个，超过上限不猜测。候选仅在本次会话内有效。
3. 若直接复制带标识的文件，重复的 UUID 会阻止读取。作为独立副本时仅移除副本的 `paperisle-id`，保留原文档的标识，再刷新确认。复制目录时还需处理副本的目录锚点。撤销操作或只读打开不写标识。确认时重新校验磁盘版本，重新读取文档和附件通过后才提交。
4. 保存前核对快照，并对受管文件执行内容核验和可回滚的替换。外部移走文章后保留其独立记录引用的原件。单篇和目录回收、整库备份保留外部文档头，普通分享不携带这些额外字段。整库备份还原为独立的兼容分层库，恢复后的外部改写仍受旧格式校验。备份只收录当前可见、已验证的文档与受管原件，不能代替对目录中其他文件的备份。
5. 扫描先查下载状态、冲突、dataless 标志和旧式 `.icloud` 占位。无法安全读取时停止，不为计算摘要主动下载。自动事件监听与冲突保护见阶段 06，存量迁移与回退归阶段 07。当前不支持多台设备同时写入。

### 阶段 05 复验

在临时目录执行以下测试。筛选只用于定位问题，交付前另跑全量检查和实际助手联测。

```sh
Scripts/test.sh --filter 'MarkdownHeaderTests|MarkdownDiskTests|MarkdownVolumeTests|MarkdownIdentityTests|MarkdownAccessTests|MarkdownRebuildTests'
```

- [文档头](../Tests/IsleStorageTests/MarkdownHeaderTests.swift)与[目录扫描](../Tests/IsleStorageTests/MarkdownDiskTests.swift)覆盖换行、未知字段、异常输入、读取范围和云端状态判断。
- [磁盘往返](../Tests/IsleStorageTests/MarkdownVolumeTests.swift)和[身份与恢复](../Tests/IsleStorageTests/MarkdownIdentityTests.swift)核对原子替换、拒绝旧快照、重复标识、移动图片、共用原件、确认失败回滚、回收和备份恢复。
- [目录授权](../Tests/IsleStorageTests/MarkdownAccessTests.swift)覆盖祖先和子目录替换、复制锚点、客户端隔离、图片及交付前撤权。[本机索引](../Tests/PaperIsleTests/MarkdownRebuildTests.swift)以空数据库重建，核对外部改名后的搜索结果、原文档历史和跨库候选隔离。

另一次本机检查用独立临时工作区和调试构建的模块加载新建表单，创建格式 7 知识库，在外部新增文档后刷新，由测试程序确认原生弹窗的「写入新标识」。再用外部改名和原子替换修改正文，刷新后核对标题、内容与原 UUID。此项未接入 CI，未覆盖真实鼠标操作、双机 iCloud 同步或掉线恢复。

## 阶段 06 的自动刷新与冲突保护

仅挂载中的实验性 Markdown 库（格式 7）启用监听，可编辑库与只读库都适用。旧库保留原校验方式，不会自动迁移。首次打开时若文件不齐，没有可回退的内存快照，需补齐后重试。

### 外部编辑

[监听器](../Sources/PaperIsle/MarkdownEventStream.swift)只接收文件变化信号。[刷新调度](../Sources/PaperIsle/MarkdownMonitor.swift)按库合并 450 毫秒内的事件，后台串行重读完整内容。若发现文档或目录消失，再等 900 毫秒复查，两个完整版本一致才接受删除。用第二次核对换取确认时间，避免保存过程中短暂缺失的文件被当作删除。手动刷新也要复查缺失项。

- 库被移除、已切换身份或收到更新的事件时，丢弃迟到的结果。范围、身份、文件校验继续由存储层负责，监听事件中的路径不用于授权。
- 占位、离线或冲突导致读取失败时，界面保留上次完整内容，分别等待 1、3、10 秒后重试。连续失败后显示提示，可在知识库菜单「重新检查磁盘内容」。收到新事件也会再次核对。无法启动监听时可用 ⌘R 手动刷新。
- 空闲标签载入磁盘版本并保留固定状态，阅读页写作工具关闭后再处理变动。正在编辑的标签保留本机输入和原文档指纹。发现两边都已修改，禁止直接覆盖，使用「保留草稿并关闭」可在本机草稿箱中取回。原文已经变化时，可另存为新笔记。写回仍按磁盘版本校验，提交后回读失败且无法确认旧版本未变时保留历史快照。
- 本机草稿和历史不随知识库同步。没有跨设备分布式锁，不自动合并离线编辑。两台设备尚未互相同步时，纸屿无法预见另一端的修改。

### iCloud 文件

[打开已有库](FolderOpening.md)和自动扫描默认不请求下载。格式 7 使用[按需下载](../Sources/IsleStorage/MarkdownDownload.swift)，明确点击下载后，按库标记、文档与关联原件的依赖关系分批请求。每次最多 200 项，按文件系统报告的大小合计不超过 64 MiB。旧式占位符的大小不一定等于实际网络流量。请求前复查根目录与目标文件，拒绝符号链接、未解决的冲突及身份变化。系统接受请求后仍要等待文件就绪，前一批补齐后可能需要再次点击。目录本身不可用时先在访达中恢复。

### 阶段 06 复验

```sh
Scripts/test.sh -j 6 --filter 'Markdown(Disk|Volume|Identity|Access|Rebuild|Header|Download|Monitor|Organization|ScanDecision)Tests|EditorRecoveryTests|OrganizationCommitTests|LibraryOpeningTests|DocumentHistoryTests'
```

- [扫描判定](../Tests/PaperIsleTests/MarkdownScanDecisionTests.swift)与[监听回归](../Tests/PaperIsleTests/MarkdownMonitorTests.swift)覆盖真实 FSEvents、连续事件、替换、删除、卸载、只读刷新、写作临时稿和编辑冲突。
- [云端模拟](../Tests/IsleStorageTests/MarkdownDownloadTests.swift)使用临时目录和注入的云状态，验证占位、替换、冲突、取消和批量限制。未在真实双机 iCloud 环境验收。
- [整理与草稿](../Tests/PaperIsleTests/MarkdownOrganizationTests.swift)和[历史记录](../Tests/PaperIsleTests/DocumentHistoryTests.swift)核对移动、批量修改、回读时间、写前拒绝及写后失败。另在独立工作区验证外部新增、改名、正文修改和冲突后关闭标签，重读草稿箱与磁盘核对两个版本。

## 阶段 07 的旧库迁移与回退

[使用说明](Storage.md#迁移与回退)列出入口、备份位置和回退后两份库的区别。下述检查只使用临时工作区。

| 步骤 | 输入、输出与中止条件 |
| --- | --- |
| 预检 | [迁移计划](../Sources/IsleStorage/LibraryMigration.swift)从当前可写挂载读取库标识、目录身份、版本和清单摘要。拒绝符号链接、目录替换、占位或冲突文件、错误标识、无法保留的手工关联。检查旧库和迁移目录的父目录，预估所需空间。估算包括备份、原件、生成的文档与每篇文章的配图、文件分配单元和安全余量，不等于实际磁盘占用或云盘流量。 |
| 备份 | 先通过现有整库备份流程创建并回读独立备份，额外记录库标识、根目录末级名称与备份标识的组合摘要。整个步骤完成后才发布到同级迁移目录。 |
| 转换 | 以已校验的备份为输入。预检和写盘共用[输出路径及内容生成](../Sources/IsleStorage/MarkdownCommit.swift)。只读预检逐项计算后释放数据，正式转换在独立临时目录写入，保留原文件时间，再完整重开。完整副本才发布到 `Alternate`。 |
| 核验 | [内容核验](../Sources/IsleStorage/MigrationContent.swift)按 ID 比对标题和正文的 UTF-8 字节、标签、属性、所属目录、排序、原件与已有双链目标。允许目录遍历改变文档返回顺序，允许按唯一标题推导新增链接。另查时间差不超过 1 微秒。目录顺序、父级和简介保持一致。 |
| 切换 | [应用侧检查](../Sources/PaperIsle/MigrationGate.swift)阻止只读挂载、未关闭标签、未处理草稿和临时写作。切换前锁定双方目录，复查磁盘草稿，撤销本机该库授权，复核备份及双方内容，确认路径仍指向已锁定目录，最后用同卷 `RENAME_SWAP` 一次交换。交换失败不改用逐项移动。交换成功后保留另一份完整目录，刷新搜索和监听。 |
| 恢复 | 备份和转换完成后均可重新预检继续。部分写入不作为可用副本。若进程中断，未发布的临时目录可能残留。回退要求旧库仍与备份一致。当前新版若有后续编辑，整份保留在 `Alternate`。继续编辑旧库后，过时副本不能直接复用。 |

同一进程的草稿队列和存储目录锁会阻止协作写入者并发修改。不遵守目录锁的程序仍可能在最后检查与原子交换之间写入。交换只保证当前卷上的目录切换，不能保证云端把多份文件作为一个整体同步。应用不会自动启动迁移、跨设备合并或静默恢复授权。

### 阶段 07 复验

```sh
Scripts/test.sh -j 6 --filter 'Migration|Markdown(Access|Volume|Identity|Monitor)Tests|StorageCompatibilityTests|LibraryBackupTests|DocumentHistoryTests'
```

- [存储往返](../Tests/IsleStorageTests/LibraryMigrationTests.swift)覆盖平铺库、分层库、两层文件夹、重名目标手工绑定、配图与共享原件、换父目录重开、取消后继续、备份损坏、迟到的改写、替换目录、同级副本和保留新版的回退。
- [纯内容比较](../Tests/IsleStorageTests/MigrationContentTests.swift)覆盖 Unicode 等价但字节不同的正文、层级改变、手工引用改变、重复或缺失文章和身份待确认。
- [工作区检查](../Tests/PaperIsleTests/MigrationGateTests.swift)覆盖个人库和可编辑库的切换与重开、历史版本读取、后台及跨库标签、迟到的草稿、损坏的草稿和授权文件、多客户端撤权与其他库隔离。
- 在临时目录用仓库 0.60.0 的存储源码独立编译读写程序。由它创建平铺和分层两种库，用开发版切换，确认旧程序拒绝读取格式 7、拒绝持旧快照保存。将库与迁移目录复制到不同父目录，使用另一份独立本机设置打开并回退，核对两处互不影响。原路径分别回退后，旧程序再次读到原文。两个原生预检窗口已在临时工作区渲染检查。这些跨版本及窗口检查未纳入 CI。
- 仍需用两台实际 Mac 检查 iCloud 下载、断网重连、冲突副本及交替打开。第二台设备需核对目录和文档标识、正文、原件、配图、重名目标的手工关联。两台设备各自核对本机历史及授权，确认未将本机私有数据带入同步目录。

## 阶段 09 的写作工作区

[操作说明和编辑器实拍](MarkdownEditor.md#写作工作区)使用独立样例。阶段 09 沿用原库格式编号。宽度属于 Markdown 图片标题字段，旧阅读器可能将它当作提示文字。

```sh
Scripts/test.sh -j 6 --filter 'Writing(Search|Workspace|Output)Tests|FormulaTextTests|Markdown(Typesetter|InlineTableAction|InlineTable|Volume)Tests|ImagePasteTests|PortableMarkdownTests|WikiLayoutTests'
```

筛选命令用于定位问题。交付前仍运行本页开头的完整流程，并用打包后的助手做进程联测。

| 验证范围 | 输入与判定 |
| --- | --- |
| [侧栏与批量保存](../Tests/PaperIsleTests/WritingWorkspaceTests.swift) | 以不同库的同标识文章、打开的改稿、已关闭草稿、只读挂载、缺失项目和外部改动为输入。搜索应定位到正确版本，保存失败保留原输入并继续处理其他库 |
| [图片与存储](../Tests/IsleStorageTests/PortableMarkdownTests.swift) | 插入单张图片并调整宽度，撤销、重做、保存和重开。分别验证 [Wiki 路径调整](../Tests/IsleStorageTests/WikiLayoutTests.swift)、[外部编辑](../Tests/IsleStorageTests/MarkdownVolumeTests.swift)和图文导入。核对相对链接、宽度、原件内容与数量，导入的 Markdown 原件单独计数 |
| [单元格](../Tests/PaperIsleTests/MarkdownInlineTableTests.swift) | 用隐藏的 AppKit 窗口验证字段编辑器、组词与离焦。检查切格、取消、超限输入、撤销和旧版右键操作，不能覆盖后续修订 |
| [原生排版](../Tests/PaperIsleTests/MarkdownTypesetterTests.swift) | 分隔线必须独占行，实际字形应包含求和符号和上下标。空粗体标记 `****` 仍可编辑。检查源码切换前后 UTF-8 字节、组合字符、查找与撤销 |
| [离线输出](../Tests/PaperIsleTests/WritingOutputTests.swift) | 检查 HTML 转义与图片来源、PDF 长代码和跨页表格的末段、超高图片、错误类型、同名文件和受保护目录。另用同一篇 Go 示例核对原生编辑器截图、HTML 结构与 PDF 首页 |

本机全量回归通过 243 组 1,747 项 Swift 测试，较阶段 08 增加 38 项。27 项脚本测试通过。严格并发基线保留 24 条诊断，未新增。调试包主程序、助手签名和 6 篇示例通过核对，MCP 进程联测通过 7 个工具、305 帧。

待人工验收包括窄窗口反复切换侧栏和标签、从访达拖图到不同段落、中文输入法实际选词后切格、系统打印面板与实体打印。真实双机 iCloud 和托管 CI 不在本轮本机测试结论内。
