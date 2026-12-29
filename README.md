# 纸屿 PaperIsle

纸屿是 Apple Silicon Mac 上的本地 Markdown 知识库。把笔记、原件和摘录放在一起检索，在多标签页中写作，也可以让本机 MCP 客户端只读指定文件夹，或把文中的待办关联到 OmniFocus。

[下载 1.0.2](https://github.com/geyihan/PaperIsle/releases/tag/v1.0.2) · [使用指南](Documentation/Home.md) · [开发计划](Documentation/Roadmap.md) · [更新日志](CHANGELOG.md)

![在左侧切换笔记，在正文编辑 Go 代码，在右侧查看文档信息](Documentation/Images/Writing-Panels-Light.png)

**[父子任务与设置中心（1.0.2）](Documentation/Planner.md#在清单里查看父子任务)**　今日任务、项目、日周清单和统计明细按父任务组织子项。跨日期和分组的任务保留原位置。[新版设置中心](Documentation/Appearance.md#设置中心)在主窗口内打开，支持搜索十个分类。

**[任务看板（1.0.1）](Documentation/Planner.md#任务看板)**　子任务按父任务分组。点击上级标题，可在当前列展开或收起多级子任务。移动子任务时保留原来的上级和排期。[查看示例](Documentation/Images/Planner-task-board-hierarchy.png)

**[计划中心（1.0.0）](Documentation/Roadmap.md#100-交付范围)**　[今日任务与时间轴](Documentation/Planner.md#今日任务与时间轴)并排显示。把任务拖到空档，或直接新建本机任务。切换项目时可从上次进展继续。首次保存[项目周目标](Documentation/Planner.md#项目每周投入目标)或[未执行、部分完成的核对记录](Documentation/Planner.md#核对已过时段)会[升级本机计划格式](Documentation/Planner.md#计划升级和回退)。

**[今日任务与进展（0.99.0）](Documentation/Planner.md#今日重点空档和收尾)**　工作和学习共用今日重点。点击空档直接排期，从上次记录接着做，收尾时只补剩余缺口。首次保存文字进展会[升级本机计划格式](Documentation/Planner.md#计划升级和回退)。

**[看板与四象限联动（0.98.0）](Documentation/Planner.md#任务看板)**　从看板卡片调整优先级，在四象限按日、周、月查看同一批工作和学习任务。第二象限可查看下次安排和待补时间。

**[主页侧栏（0.97.0）](Documentation/Planner.md#主页侧栏)**　把计划中心、任务看板和四象限固定到主页，在主窗口切换。四象限也可以绑定尚未用于任务的 OmniFocus 标签。

**[今日任务与下周安排（0.96.0）](Documentation/Planner.md#从今日任务到下周计划)**　直接查看工作和学习，按实际投入和已有时段补排剩余时间。确认整周计划后，可以从复盘继续安排下周。

**[周计划与智能复盘（0.95.0）](Documentation/Planner.md#核对学习进度与时间偏差)**　工作和学习共用周复盘。对照首次留存的排期，分开看当周投入和整项估时偏差，追踪近 4 周或 12 周的变化。

**[任务看板（0.94.0）](Documentation/Planner.md#任务看板)**　默认看今天，可切换周和月。完成列按实际完成日期显示，分段任务在同一周期只占一张卡，实际用时按记录发生的日期统计。

**[智能改期与冲突处理（0.93.0）](Documentation/Planner.md#智能改期与冲突处理0930)**　临时有会时，可只挪动受影响的一段。周待排栏和当日收尾可以批量预览新时段，周概览可筛选冲突。固定排期会升级本机计划格式，详见[计划升级和回退](Documentation/Planner.md#计划升级和回退)。

**[分段排期与实际用时（0.92.0）](Documentation/Planner.md#在同一张时间网格里安排工作和学习0920)**　工作和学习共用一张时间网格。可以把一项练习分到几个晚上，逐次补录投入，按项目查看进度。分段任务只将首段同步到 Apple 日历。首次保存新版计划数据前会保留已有计划的副本，详见[计划升级和回退](Documentation/Planner.md#计划升级和回退)。

**[周计划与个人复盘（0.91.0）](Documentation/Planner.md#从周计划到个人复盘0910)**　点周概览筛选任务，把待排任务拖进时间网格，或在右侧详情点「智能排期」查找空档。学习、日常和工作任务均可生成[个人日报](Documentation/Planner.md#收尾与批量顺延)，按周比较估时与实耗，无需启用 OmniFocus。

**[Apple 日历与周计划（0.90.0）](Documentation/Planner.md#日历与时间网格)**　[按项目写入日历](Documentation/Extensions.md#按项目写入日历)，在日历调整时间后同步回纸屿。周计划可按状态查看未完成任务。在知识库[单击可写文章](Documentation/MarkdownEditor.md#从文件夹打开文章)直接在当前页编辑。

**[同步可靠性（0.89.0）](Documentation/Planner.md#同步差异与中断核对0890)**　从计划中心或设置查看本机与 OmniFocus 的排期差异、冲突和失联任务。批量改期中断后，重启仍能逐项核对结果。

**[会议、项目档案与专注（0.88.0）](Documentation/Planner.md#会议项目档案与专注0880)**　会议行动项可核对任务状态，客户简报和项目档案可追溯来源。专注时可对照资料、处理子任务、把随手记追加到原文或日报草稿。

**[项目自动化（0.87.0）](Documentation/Planner.md#项目自动化与文本转换0870)**　在计划中心转换 Markdown 和 TaskPaper，按已有项目生成配套资料。核对 SOP 变更后可逐项创建新增步骤，保留确认记录供下次去重。原生新建项目仍在模拟验证中。

**[任务与资料](Documentation/Planner.md#任务与资料)**　在「计划中心 → 计划数据管理」跟踪任务和项目关联的资料，核对变更并创建本机复核任务。也可以按任务标题在一个知识库内查找补充资料，确认后再关联。

**[OmniFocus 伴侣 3.0](Documentation/Planner.md#可选伴侣插件)**　在 OmniFocus 中选取最多 12 个任务、一个项目或一个客户文件夹，回到纸屿查看资料、新建关联笔记、打开专注面板或定位甘特图。可从纸屿聚焦宿主窗口，核对[自定义透视](Documentation/Planner.md#自定义透视)当前窗口的任务。新菜单需在设置中重新安装伴侣。快捷指令可使用受限链接，本版未启用原生动作。

**[知识库维护与引文核对](Documentation/Topic.md#核对已保存的引文)**　按来源检查受影响的笔记，逐条预览普通摘录与专题引文的变化。历史摘录可以重新核对上下文，为带文字层的 PDF [补充原页位置](Documentation/Recognition.md#从摘录核对-pdf-原页)。

**[会议纪要与行动项](Documentation/Planner.md#会议纪要与行动项)**　在日时间轴按需读取会议，核对保存位置后创建纪要。从行动项逐条创建任务，用[任务看板](Documentation/Planner.md#任务看板)跟踪进度，在[甘特图](Documentation/Planner.md#甘特图)核对依赖与空档。

**[本机检索和库内问答](Documentation/Search.md)**　在选定范围内找相似文章、查原句并回到出处。

**[项目回顾与今日聚焦](Documentation/Planner.md#今日聚焦)**　在今日任务和晨间规划查看推荐理由，从周复盘或客户工作台检查项目进展。绑定等待标签后，可在任务详情的「完整编辑…」里选择「完成并等待…」，中断时回到计划中心核对。

**[OmniFocus 深度集成](Documentation/Planner.md#omnifocus-深度集成一期)**　晨晚规划可预览并确认批量改期，收件箱可逐项分拣。任务详情支持按需查看备注、追加回链和调整子任务联动。扩展默认关闭。

**[四象限](Documentation/Planner.md#四象限)**　按 ⌥⌘4 查看任务和子任务。按标签分级，拖动换标时保留原来的排期。[工作报告](Documentation/Planner.md#选择报告模板)支持自定义模板、月报、季报、客户趋势和智能周复盘。

**[设置中心](Documentation/Appearance.md)**　按 ⌘, 在主窗口中打开设置。左侧搜索或选择分类，右侧按组调整选项。可从「OmniFocus → 可选插件」按需打开[客户工时插件](Documentation/Planner.md#可选计时插件)安装流程。

## 安装与第一次使用

需要 Apple Silicon 和 macOS 14 或更高版本。下载发布页的 DMG，核对 SHA-256 后，把「纸屿.app」拖到「应用程序」。当前试用版为本机临时签名，尚未经过 Apple 公证。首次启动受阻时按发布页说明处理。系统报告损坏或恶意软件时停止安装。

1. 打开内置示例浏览资料，或在「我的笔记」中新建一篇笔记。
2. 用[即时编辑](Documentation/MarkdownEditor.md)编写正文、粘贴配图。需要带走资料时，连同配图一起导出或[备份整库](Documentation/Backups.md)。
3. 已有纸屿库可[打开文件夹](Documentation/FolderOpening.md)。默认格式会校验库内文件，外部直接修改受管正文、原件或清单可能导致校验失败。使用 iCloud 时先等同步与下载完成，避免两台设备同时写入。

**可选的 Markdown 库**　新建知识库时可勾选「以 Markdown 文件为准（实验性）」。挂载后会自动刷新 `Wiki` 中的外部修改，改名时保留文档头的 `paperisle-id`。两边同时修改时保留磁盘原文和本机草稿。外部新增文件和目录可在知识库菜单中确认身份。此选项默认关闭，已有库可从「…」选择[迁移到 Markdown 库](Documentation/Storage.md#迁移与回退)。切换前先备份并核验，旧版无法打开迁移后的库。[存储格式](Documentation/Checks.md#阶段-05-的-markdown-库与身份) · [自动刷新与冲突处理](Documentation/Checks.md#阶段-06-的自动刷新与冲突保护)

**[写作工作区](Documentation/MarkdownEditor.md#写作工作区)**　从左侧目录找到笔记与草稿，在右侧切换文档信息、大纲和任务。点代码块标题栏切换语言或复制代码。可拖动配图、编辑表格，按 ⌥⌘S 分库保存所有已修改的标签。

本地笔记与[计划中心](Documentation/Planner.md)可独立使用。[OmniFocus 扩展](Documentation/OmniFocus.md)按需启用，访问外部应用时按系统提示授予自动化权限。

**[多文档导航](Documentation/Appearance.md#多文档导航)**　按 ⌥⌘1 到 ⌥⌘9 切换到对应的笔记。左侧目录、右侧信息栏与参考文章按窗口宽度调整，窄窗口可临时打开目录，选中笔记后继续写作。

**[任务与资料](Documentation/Planner.md#任务与资料)**　把几篇笔记或摘录关联到同一任务，写作时可直接查看任务进度。客户工作台能按目录汇集资料，搜索文章、原件文字、任务和项目。日报和工作周报可选附文档链接。

**[报告草稿](Documentation/Planner.md#报告草稿与版本历史)**　在计划中心的「…」菜单继续写工作日报、周报、月报、季报、项目交付报告和智能周复盘。按 ⌘S 保留当前版本，可在后续编辑后对比并恢复。在[具体项目](Documentation/Planner.md#项目交付报告)中可选择任务与资料，分别整理内部稿和对外稿。

首次给已有计划保存补充资料或客户目录时，纸屿会备份原计划并升级本机计划格式。旧版无法打开已升级的计划。[升级和回退](Documentation/Planner.md#计划升级和回退)说明了本机备份的位置和范围。

## 让本机客户端读取资料

**[计划快照授权](Documentation/MCP.md#计划快照授权)**　默认关闭。可为单个客户端选择项目，分别授权任务标题和状态、复盘统计或提交待审提案。提案由用户审核后保存为本机草稿。计划快照不会随同步自动更新，计划文件变化后需重新授权。

**从 0.60.0 或更早版本升级 MCP**　助手 2.0.0 采用独立授权。先停止旧助手，打开「知识库 → MCP 访问…」。在「连接客户端」为每个客户端生成专属配置，更新个人设置并重启服务。到「授权管理」选中客户端，逐库确认转入旧授权或重新选择文件夹。图片预览单独授权。客户端可能将读取的文字或图片发给模型。

**不要分享专属配置**　其中含有读取凭据。下方公共模板只能检测服务和发现工具。[迁移、换发和访问记录](Documentation/MCP.md#客户端独立授权)

支持 `mcpServers` 的本机 stdio 客户端可使用以下配置。助手随应用安装，`command` 指向标准位置，`args` 为空。其他客户端格式和撤权步骤见 [MCP 接入说明](Documentation/MCP.md)。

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

## 本地开发

需要 Swift 6 工具链、macOS SDK 和 Python 3。在仓库根目录执行以下命令。

```sh
Scripts/test.sh
Scripts/package.sh debug
```

第一条构建并运行 Swift 测试，第二条生成 `.build/纸屿-debug.app`，不替换已安装的版本。并发检查、测试超时和进程验证见[开发检查](Documentation/Checks.md)。

[存储说明](Documentation/Storage.md) · [开发记录](Documentation/Development.md) · [历史截图与验收](Documentation/VersionHistory.md#构建与验收记录)

仓库目前未附开源许可证。已发布的应用供下载试用，源码授权、修改后分发及商业使用范围待作者明确。[分发状态与验收](Documentation/Distribution.md)
