# 纸屿 PaperIsle 0.60.0

2026-12-20 · macOS 原生本地知识库 · Apple Silicon 试用版

[开发计划与历史待办](Documentation/Roadmap.md) · [已交付版本与验收记录](Documentation/Development.md)

纸屿将本地资料整理成可检索的文档和专题。知识库可以按文件夹分发给同事，接收者在纸屿里挂载后即可离线阅读。支持本机 MCP 的 IDE、命令行工具和桌面客户端可以读取已授权的知识库或文件夹。本地计划与 Markdown 待办可独立使用。启用可选的 OmniFocus 扩展后，可从原文创建外部任务，在计划中心按项目查看、编辑和同步任务及子任务。新增跨设备共享仍暂缓。

## 0.60.0 让 MCP 读取笔记配图和图片附件

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.60.0) · [图片预览与授权范围](Documentation/MCP.md#读取笔记里的图片)

升级后，重启客户端里的纸屿 MCP 服务。在「知识库 → MCP 访问… → 知识库授权」中选择目标库，设置或修改范围，勾选「允许读取图片预览」并保存。原有授权默认只读文字。使用固定工具名单的客户端还需加入 `get_image`。

![指定文件夹中的图片预览授权](Documentation/Images/MCP-image-preview.png)

客户端可从 `get_topic` 查看正文和图片清单，按需要用 `get_image` 逐张读取。预览适用于保存在库里的配图和图片附件。图片中的可见内容可能随客户端请求发送给模型。外部链接、PDF 和 Office 内嵌图不在预览范围内。

## 0.59.0 自定义知识库和文件夹图标

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.59.0) · [图标与颜色](Documentation/Appearance.md#图标与颜色)

右键「Go 语言」文件夹，选择「图标与颜色…」，点选代码图标和蓝色，保存后侧栏与文件夹卡片一起更新。也可以只换颜色，点击「自定义颜色」旁的色块打开 macOS 调色盘，或直接输入 `#007AFF`。

![给文件夹分别设置颜色与图标](Documentation/Images/Place-icon-cards.png)

每台 Mac 独立保存样式。只读库也可以设置，其他成员的显示和原始文件不受影响。支持[标准色和图标预览](Documentation/Images/Place-icon-picker.png)及[深色列表](Documentation/Images/Place-icon-list.png)。

## 0.58.0 代码块自动补齐与列表退出

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.58.0) · [代码块和列表换行](Documentation/MarkdownEditor.md#代码块和列表换行)

在「即时」模式输入三个反引号加 `go`，按回车就能在代码块内输入。按 ⌘回车跳到块外继续写正文。切换到「源码」可以看到自动补上的结束标记。

![输入 Go 代码后回到正文](Documentation/Images/Markdown-go-input.png)

列表写到 `3. 运行`，按回车会生成 `4. `。如果到此结束，按一次退格或再按回车即可清掉整行编号。直接按 ⇧回车只换行，不生成下一项。

## 0.57.0 分层保存 Markdown 和配图

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.57.0) · [让访达显示知识库目录](Documentation/Storage.md#让访达显示知识库目录)

在「语言」下新建「基础语法」，把带图的「安装环境」移进去。选择「随文档移动」，访达里会同时出现 `Wiki/语言/基础语法/安装环境.md` 和 `安装环境.assets/`。两者一起复制即可在其他 Markdown 阅读器中查看。选择「图片留在原处」，文章就用相对路径指回原图片目录。

![在移动前核对原图片目录和新图片目录](Documentation/Images/Wiki-move.png)

**已有知识库需要手动整理一次。** 在可写知识库名称旁的菜单选择「按目录整理磁盘文件…」并确认。整理后，打开同一知识库的其他 Mac 也需要纸屿 0.57.0 或更高版本。纸屿保留原件和校验记录。库内文件仍由纸屿编辑，外部改写会触发校验失败。

## 0.56.0 在任务列表中直接输入

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.56.0) · [连续新建同级和子任务](Documentation/Planner.md#连续新建同级和子任务)

点「新建」或任务右侧的「＋」，光标会直接进入列表。输入「准备阅读分享」后按回车，在下一行按 Tab，输入「整理参考资料」。再次按回车和 Tab 就能继续拆分。⇧Tab 上移一级，⌘回车提交并结束，Esc 取消当前行。

![在项目中直接输入多级子任务](Documentation/Images/Plan-inline-project.png)

[本机日计划](Documentation/Images/Plan-inline-day.png)、周计划、未排期、今日任务和项目列表都可原地输入。选中 OmniFocus 时，回车会确认写入当前项，回读核对后再继续。右键顶部的新建按钮可以打开「详细新建…」关联文档或设置重复规则。

## 0.55.0 多级任务、打开已有知识库与 Markdown 图文写作

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.55.0) · [粘贴图片与导出图文](Documentation/MarkdownEditor.md#粘贴图片与导出图文)

- [多级任务](Documentation/Planner.md#连续新建同级和子任务)支持逐层拆分。点行尾「＋」新增子任务，或连续保存同级任务。每项单独排期、完成。
- [打开另一台 Mac 上的知识库](Documentation/FolderOpening.md)可以用 ⇧⌘O 选择 iCloud 云盘里的原文件夹。可编辑模式直接写回，请等一台设备同步完再在另一台编辑。
- 在正文按 ⌘V 粘贴截图。保存后右键文章选「导出 Markdown 和图片…」，把生成的整个文件夹发给对方。对方可以直接打开 Markdown 或连同配图导入纸屿。
- [即时编辑中的代码块](Documentation/Appearance.md#即时编辑中的代码块)收起成对的围栏，代码保留等宽字体，正文使用比例字体。点围栏所在行可以改语言。

![即时编辑代码块](Documentation/Images/Markdown-code.png)

较早版本无法读取含层级的本机计划文件或含未保存配图的本机草稿文件。普通任务和无配图的草稿仍沿用原格式。

## 0.54.0 双文档对照写作与知识库整理

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.54.0) · [双文档对照写作](Documentation/MarkdownEditor.md#双文档对照写作)

写笔记时按 ⇧⌘P，右键点另一篇文章，选「在右侧打开」。左边写，右边查原文。点双向箭头即可换边，写到一半的草稿还留在原标签里。

![主窗口内对照两篇文章](Documentation/Images/Compare-writing.png)

- **写作**　在正文输入 `[[` 按标题找本库文章，回车插入，悬停预览。⌘[ 和 ⌘] 在本次打开过的位置间往返。
- **切换**　右键固定常用标签，或在标签栏最右端搜索已打开的文章。「关闭其他标签」会留下固定项、空白新稿和未保存的内容。
- **整理**　在文件夹点「选择」，可把本层和展开区的文章一起移到同库目录、增减标签或分享。可单独设置每个库首页的常用文件夹、最近编辑和收藏。

## 0.53.0 后台打开文章与原地新建笔记

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.53.0) · [连续打开多篇文章](Documentation/MarkdownEditor.md#连续打开多篇文章)

按住 ⌘，依次点开要对照的几篇文章，知识库会留在前台。切换文件夹继续选，选好后点顶部标签开始读写。可写文件夹展开后，点「在此新建笔记」就能把新笔记放进该目录。

![在模拟资料库中打开三篇文章，仍可浏览快速上手和展开的写作技巧](Documentation/Images/Folder-background.png)

## 0.52.0 文件夹原地展开

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.52.0) · [在当前层展开文件夹](Documentation/MarkdownEditor.md#在当前层展开文件夹) · [列表](Documentation/Images/Folder-inline-list.png) · [深色卡片](Documentation/Images/Folder-inline-dark.png)

点文件夹右侧的箭头，在原处查看下一层。点文章，直接在主窗口标签中阅读或编辑。点文件夹名称或图标，进入该文件夹。展开时顶部路径不变，方便在几个文件夹之间找文章。

![在快速上手目录展开资料导入，查看下一层文件夹和文章](Documentation/Images/Folder-inline.png)

图中使用模拟目录。安装包内的「纸屿使用示例」仍包含三个文件夹和六篇文章。

## 0.51.1 跨库操作跟随当前标签

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.51.1) · [多库之间切换](Documentation/MarkdownEditor.md#多库之间切换)

打开 A 库的文章，回知识库浏览 B 库，再切回 A 的编辑标签。此时新建文件夹、查看用量和导出副本都以 A 为准。新草稿更换保存库后，菜单跟随所选保存位置。点「知识库」仍回到 B。

## 0.51.0 逐层浏览文件夹

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.51.0) · [文件夹与标签](Documentation/MarkdownEditor.md#从文件夹打开文章) · [紧凑列表](Documentation/Images/Folder-list.png) · [深色界面](Documentation/Images/Folder-dark.png)

点开文件夹，上方显示直接子文件夹，下方显示本层文章。点文章进入标签，点「知识库」回到刚才的位置。搜索默认包含下级内容。需要原来的章节导读或最近阅读时，点右上角「… → 阅读概览」。

![在模拟目录中浏览两个子文件夹和两篇本层文章](Documentation/Images/Folder-cards.png)

图中使用专门构造的多层示例。安装包内的「纸屿使用示例」保留原有三组目录和六篇文章，点「快速上手」会直接看到两篇文章。

## 0.50.1 整理知识库后继续写

[下载应用与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.50.1) · [整理与保存](Documentation/MarkdownEditor.md#整理知识库后继续写) · [草稿与冲突](Documentation/Drafts.md#整理与草稿)

打开几篇笔记，回到「知识库」给其中一篇加标签、移到另一个文件夹或拖动文档排序。切回原标签，接着输入，按 ⌘S 即可保存。已关闭的草稿也会跟随本次整理。

如果另一处已经改过正文，点「另存为新草稿」可在原标签继续写。原文和旧草稿都保留。核对保存位置和附件后，再按 ⌘S 新增正式笔记。

![模拟书店的笔记遇到正文冲突，编辑区下方提供另存入口](Documentation/Images/Draft-conflict.png)

## 0.50.0 接着写上次的笔记

[下载安装镜像与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.50.0) · [恢复规则](Documentation/MarkdownEditor.md#重新打开上次的笔记) · [设置开关](Documentation/Images/Resume-settings.png) · [深色界面](Documentation/Images/Resume-dark.png)

拖动标签调整顺序，误关一篇时按 ⇧⌘T 重新打开。正常退出时选择保留草稿，下次启动会回到上次的笔记和写作位置。也可以在「设置 → 知识库与阅读」关闭自动恢复。

![恢复上次打开的三篇模拟书店笔记，选中两篇草稿中的后一篇](Documentation/Images/Resume-tabs.png)

## 0.49.0 多标签写作

[下载安装镜像与可选 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.49.0) · [新建、切换与保存](Documentation/MarkdownEditor.md#多篇笔记一起写) · [深色界面](Documentation/Images/Tabs-dark.png) · [专注写作](Documentation/Images/Tabs-focus.png)

按 ⌘N 在主窗口新建笔记。再按一次打开第二篇，点顶部标签来回切换。⌘S 只保存当前篇，光标留在正文。写作中按 ⇧⌘P 可打开另一篇可写文档，点「知识库」可返回目录和阅读页。⌘W 关闭当前编辑标签，有改动时可以保留草稿。

![在同一个主窗口中打开三篇模拟读书会笔记，右侧为当前篇的标题大纲](Documentation/Images/Tabs-outline.png)

## 0.48.0 知识库表格

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.48.0) · [表格操作与边界](Documentation/MarkdownEditor.md#编辑表格) · [单元格编辑窗口](Documentation/Images/Table-edit.png) · [深色界面](Documentation/Images/Table-live-dark.png)

按 ⌘N，输入标题后回车。在正文点工具栏的表格按钮，可以新建一张表，或把电子表格里复制的多行文字粘进来。插入后，点「即时」里的任意单元格就能继续编辑。整次修改可以用 ⌘Z 撤销。按 ⌘S 后，笔记仍以 Markdown 保存。

![模拟读书会的日期、共读书目、作者和领读人直接显示在新建笔记中](Documentation/Images/Table-live.png)

## 0.47.0 知识库即时编辑

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.47.0) · [新建与编辑](Documentation/MarkdownEditor.md) · [深色界面](Documentation/Images/Live-edit-dark.png) · [同一篇笔记的源码](Documentation/Images/Live-source.png)

按 ⌘N，输入标题后按回车，光标进入正文。输入 `## 活动清单` 就会看到二级标题，选中文字按 ⌘B 可以直接看到粗体。输入 `- [ ] 预留座位` 后可点方框勾选，按回车继续下一项，在空项再按一次回车退出列表。⌘S 保存到下方选定的知识库和目录。

![模拟笔记在即时编辑中显示标题、强调、引用、任务方框和行内代码](Documentation/Images/Live-edit.png)

## 0.46.0 工作负荷与延期风险

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.46.0) · [风险判断和统计口径](Documentation/Planner.md#工作负荷与延期风险) · [深色预览](Documentation/Images/Workload-dark.png)

在计划中心日历底部或客户工作台顶部点「工作负荷」。图表按任务件数展示今起七天的排期，虚线是可调整的每日上限。左侧统计覆盖全部日期，点原因可以核对具体任务。分析不会改写计划。

图中有 33 条模拟待办，未来七天排了 30 条。今天有 8 条，超过设定的 5 条上限。第一条任务同时命中逾期、排期超期和负荷超限，在 11 条风险任务中只计一次。点 12 月 17 日再选[按截止](Documentation/Images/Workload-due.png)，可以找到没有排期的「补齐主持人提纲」。

![七日负荷、每日上限和六类延期风险，模拟待办按任务去重](Documentation/Images/Workload.png)

## 0.45.0 客户工作台

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.45.0) · [操作和统计口径](Documentation/Planner.md#客户工作台) · [深色预览](Documentation/Images/Customer-workbench-dark.png)

启用 OmniFocus 扩展并读取目录后，在「计划中心 → 项目」点客户文件夹。点分区标题查看完整清单，点项目、任务或文档打开对应内容。原有层级和日期分类保留在「全部任务」中。

图中的模拟书店有 4 个项目、6 条待办、4 项交付和 4 篇关联文档。今日待办 3 条已经包含逾期的 1 条。本周交付 3 项按实际完成时间计算，右上角进度 4/9 只统计非临时末级任务。切到「全部来源」还会纳入关联到这些项目的本地任务和 Markdown 待办。

![模拟书店的客户工作台，按子目录区分同名项目，集中查看待办、交付和文档](Documentation/Images/Customer-workbench.png)

## 0.44.0 多客户合并周报与成果精选

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.44.0) · [操作和统计口径](Documentation/Planner.md#多客户合并与成果精选)

在「工作周报 → 调整筛选 → 合并客户」勾选多个文件夹。客户同名时可核对上级路径。父子目录一起选中时，任务归入最近勾选的客户，只统计一次。

用「选择成果」决定要列出哪些完成明细。图例中，两家模拟书店共完成 5 项，精选 2 项后，周报和写作素材仍按全范围统计，计划内 3 项全部完成，完成率保持 100%。选择只在当前报告中生效。

![两家模拟书店的合并周报，实际完成五项，精选两项](Documentation/Images/Work-week-curated.png)

## 0.43.0 跨周排期与冲突预览

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.43.0) · [下周排期](Documentation/Planner.md#下周排期) · [从甘特图排除项目](Documentation/Planner.md#从甘特图排除项目)

打开「周复盘 → 下周排期」，选中任务并分配日期后点「预览排期」。两周待办都遵循工作范围。遇到超过截止日的任务，可以直接改选日期或移出本批。只要还有冲突，整批都不会保存。跨周调整前保留完整周快照。

![五项模拟排期中有一项超过截止日，确认按钮暂不可用](Documentation/Images/Week-schedule-review.png)

右键甘特图的项目行，可以预览排除一个项目或整个文件夹的影响。分别核对本周、下周和当前甘特图的变化，或查看全部时段受影响的任务。

## 0.42.0 工作范围与项目排除

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.42.0) · [范围规则、统计与撤销](Documentation/Planner.md#工作范围)

打开「计划中心 → 工作范围」，可同时选择多个工作文件夹，排除演练目录和指定项目。排除整个文件夹后，后续在其中新建的项目也不会进入日历、甘特图、今日任务、项目进度、工作日报和周报。保存前先核对本周数据变化。已有甘特图隐藏选择可按需导入。

![使用模拟书店项目预览工作范围修改前后的统计和规则](Documentation/Images/Work-scope-preview.png)

## 0.41.0 跨时段恢复隐藏项目

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.41.0) · [恢复范围与撤销条件](Documentation/Planner.md#跨时段恢复隐藏项目)

在甘特图打开「项目显示 → 全部手动隐藏」，不用切回原来的日期或文件夹，就能按名称、路径或 ID 找回项目。可只恢复搜索结果，保留其他隐藏记录和自动隐藏开关。保存后可在甘特图右下角撤销最近一次修改。

![同名项目按 ID 分开显示，只恢复选中的一项](Documentation/Images/Gantt-recovery.png)

## 0.40.1 甘特图项目显示

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.40.1) · [隐藏与恢复项目](Documentation/Planner.md#在甘特图隐藏和恢复项目)

仍在 OmniFocus 中的任务会继续同步。要让某个项目从甘特图中消失，右键项目行，选择「在甘特图中隐藏此项目」。纸屿按项目标识记住选择。换时段、重新同步或重开纸屿后仍然生效，日历、周报和原任务保持不变。

![甘特图可单独隐藏项目或自动隐藏已完成的项目](Documentation/Images/Gantt-visibility.png)

## 0.40.0 按需清理失联副本

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.40.0) · [清理范围与撤销条件](Documentation/Planner.md#清理失联副本)

移除测试任务后，纸屿仍会在完整同步成功后自动隐藏失联副本。若还想从本机移除这些记录，打开「同步详情 → 当前失联 → 清理副本…」，按任务名或项目查找，勾选后预览。带本机备注、改期记录或周复盘引用等信息的副本会锁定并标出原因。

![示例书店的两项副本可清理，另两项因备注和改期记录受到保护](Documentation/Images/Cleanup-review.png)

确认后可在本次同步详情中撤销最近一次清理。关闭详情或更新计划后，撤销失效。清理不会写回 OmniFocus。

## 0.39.1 自动隐藏已失联的任务

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.39.1) · [同步与恢复规则](Documentation/Planner.md#来源任务已移除时)

从 OmniFocus 移除任务后，下一次成功的完整同步会把对应副本从纸屿日历、未排期、实时复盘、分组计数和日历报告中隐藏。升级前已失联的副本也自动隐藏。可在[同步详情 → 当前失联](Documentation/Images/Missing-details.png)查看。原任务标识再次出现后，纸屿自动恢复显示并保留本机备注和改期历史。

## 0.39.0 实际完成工作周报

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.39.0) · [统计口径与操作](Documentation/Planner.md#工作周报)

在「今日任务」底部点「工作周报…」，或从[客户工作视图](Documentation/Images/Work-week-entry.png)直接查看一个客户的成果。需要先启用 OmniFocus 扩展并完成一次读取。可切换周次、[调整筛选](Documentation/Images/Work-week-filter.png)、填写总结，按需加入逾期任务和下周计划。

![工作周报显示 7 项实际成果和 4/5 的计划内完成情况](Documentation/Images/Work-week-report.png)

示例里，本周排期并完成 4 项，另有跨周完成 1 项、未排期完成 2 项，实际完成共 7 项。本周计划内有 5 项，已完成 4 项，完成率为 80%。[一个客户的周报](Documentation/Images/Work-week-customer.png)合并子文件夹，按项目列出明细。

启用「设置 → 扩展 → Apple 智能」后，点「Apple 智能写作」可直接打开系统写作工具。[写作素材](Documentation/Images/Work-week-material.png)默认用序号代替客户和项目名，任务标题与手写文字照常保留。可单独预览写作稿，核对后复制、另存或转为笔记。

## 0.38.0 日报和周报一键写作

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.38.0) · [写作范围与操作](Documentation/Planner.md#日报和周报一键写作)

在「设置 → 扩展」启用 Apple 智能。打开工作日报、复盘周报，或日历里的日报和周报，点右上角「Apple 智能写作」。纸屿按当前筛选和勾选项整理素材，自动全选并打开 macOS 写作工具。你在系统面板选择改写或摘要。

![工作日报右上角的 Apple 智能写作入口](Documentation/Images/Report-writing-day.png)

复盘周报默认用快照统计。勾选「任务明细」可加入各项目进展，另可勾选「手写复盘」和「下周待办」。核对结果后点「预览写作稿」。当前稿件可以[继续写作、恢复原报告](Documentation/Images/Report-writing-result.png)、转为笔记、另存或复制。任务和周快照保持不变。

## 0.37.0 Apple 智能扩展

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.37.0) · [扩展使用说明](Documentation/Extensions.md#apple-智能)

在「设置 → 扩展」中打开「Apple 智能」。开关默认关闭，只在这台 Mac 保存。打开后会分别显示系统写作工具和简体中文设备端模型的状态。本版使用 macOS 写作工具，设备端模型只检测状态。

![纸屿扩展设置中的 Apple 智能开关与两项系统状态](Documentation/Images/Apple-writing-settings.png)

在阅读页或 Markdown 编辑器中选中文字，点「写作工具…」。核对临时草稿后点「打开写作工具」，在系统面板选择校对、改写或摘要。阅读页只复制结果，编辑器可替换选区并撤销。系统面板若只提供复制，可将结果粘贴回草稿后再确认。

[工作日报](Documentation/Planner.md#工作日报)支持从已完成明细起草总结，[周复盘](Documentation/Planner.md#保存周复盘)可单独润色三栏文字。使用千问等第三方扩展时，内容可能交给第三方处理。已有的 Codex 摘要和专题整理仍须单独确认。

## 0.36.0 多来源客户工作视图

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.36.0) · [客户筛选和进度口径](Documentation/Planner.md#按文件夹查看一个客户)

在「计划中心 → 项目」选中客户文件夹，点「全部来源」。同一项目下的 OmniFocus 任务、纸屿本地任务和 Markdown 待办一起列出，任务旁标明来源。原有筛选默认只看 OmniFocus。

![模拟客户的三种来源任务与项目进度](Documentation/Images/Customer-sources.png)

图中三项都是末级任务，已完成一项，所以进度为 1/3。未排期也计入项目进度，取消项和临时工作不计入。进入甘特图可按相同口径查看各项目。日历报告按排期统计，工作日报按实际完成时间统计。

[按文件夹保存来源选择](Documentation/Images/Customer-sources-picker.png) · [混合来源日报预览](Documentation/Images/Customer-sources-report.png)

切换来源仅改变查看范围。在「全部来源」下生成客户报告，复制、另存或转为笔记前需要核对本机任务。改动报告后，确认随旧预览一起失效。

## 0.35.0 甘特图交互式排期

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.35.0) · [甘特图改期说明](Documentation/Planner.md#在甘特图调整计划日)

在日、周刻度下拖动单日时间块或多日区间左端，松手后预览新旧日期。右键「调整计划日…」也能选择日期。改期只移动计划日，截止时间保持不变。新计划日晚于截止日时会提示冲突并阻止保存。

本机改期需填写原因。OmniFocus 任务默认只改本机，选择写回并确认后保留原时刻，回读核对。父任务、重复任务和跟随上级的任务继续从详情查看。

![拖动模拟任务的计划日，预览延后两天](Documentation/Images/Gantt-drag.png)

[截止冲突](Documentation/Images/Gantt-conflict.png) · [本机预览](Documentation/Images/Gantt-preview-dark.png) · [OmniFocus 写回预览](Documentation/Images/Gantt-writeback.png)

## 0.34.0 统一任务创建入口与项目智能预填

[新建任务使用说明](Documentation/Planner.md#新建任务) · [从文档加入计划](Documentation/Images/Plan-create-document.png) · [文件夹内选择项目](Documentation/Images/Plan-create-multi.png)

在日历某天或甘特图某个项目旁点「＋」，新建窗口会带入日期和项目。顶部可切换「纸屿本地」与「OmniFocus」。今日任务、项目页和文档「加入计划」使用同一个窗口。切换保存位置会保留标题、计划日、截止时间和原文关联，提交时只保存当前一侧。

单选项目时按标识预填最新同步的路径。筛选客户文件夹时，只列出该文件夹和子文件夹内的项目。选中多个项目时，须先选定具体项目。保存后定位匹配的任务，未匹配时保留筛选并提示。右下角「… → 显示任务来源」可在日历和甘特图中区分本机、Markdown 和 OmniFocus 任务。

## 0.33.2 修复甘特图重复显示同一项目的问题

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.33.2) · [甘特图分组和进度说明](Documentation/Planner.md#甘特图)

在计划中心新建本地任务并选择已有的 OmniFocus 项目后，甘特图的「全部来源」只显示一个项目，进度合并计算。升级后已有任务自动归组，无需重新创建。切换到单一来源时，进度只统计该来源的任务。本地任务仍保存在本机。

## 0.33.1 甘特图时间块与项目配色

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.33.1) · [甘特图读图说明](Documentation/Planner.md#甘特图) · [按项目配色](Documentation/Images/Gantt-project-colors.png) · [深色周刻度](Documentation/Images/Gantt-blocks-week.png)

打开「计划中心 → 甘特图」，每项排期用一个实色时间块表示。标题随宽度显示在块内或旁边。项目行的括线标出排期范围，左侧进度条显示完成比例。默认统一使用主题色，多项目并排查看时可在右下角勾选「按项目配色」。

只有计划日的任务占当天一格，只有截止日的任务显示菱形。子任务沿用上级日期时，左侧标注「随上级」。对勾单独标出实际完成日，时间块的长度不代表实际工时。

![模拟书屋项目的统一色时间块、子任务和实际完成日期](Documentation/Images/Gantt-blocks.png)

## 0.33.0 原生甘特图与客户项目时间轴

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.33.0) · [甘特图读图说明](Documentation/Planner.md#甘特图) · [深色周刻度](Documentation/Images/Gantt-week.png)

在「计划中心 → 甘特图」查看当前筛选下的项目。在「项目」中选中一个客户文件夹，再点「甘特图」，即可并排核对该客户的多个项目。日、周、月三档分别展开两周、八周、半年。

在 0.33.0 中，色带表示计划日到截止日的范围，空心圆表示子任务跟随上级，绿色对勾标出实际完成日。折叠项目和子任务不会影响进度。点任务可打开详情，图中暂不支持拖动改期。

![模拟书屋项目的交付任务和试读活动，显示跟随上级的子任务、截止和实际完成标记](Documentation/Images/Gantt-day.png)

## 0.32.0 OmniFocus 文件夹筛选与客户工作视图

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.32.0) · [文件夹筛选和常用筛选](Documentation/Planner.md#按文件夹查看一个客户) · [客户工作视图](Documentation/Planner.md#客户工作视图)

当多个客户都有「交付阶段」项目时，在「计划中心 → 按文件夹」选中客户，即可查看它和下级文件夹里的任务。再选项目或标签，可以把这个组合存为常用筛选。清除 OmniFocus 计划副本时会一并清除这些本机筛选。

「客户工作视图」汇总整个文件夹。点「今日待办」查看需要处理的任务，点「项目进度」逐项核对完成情况。工作日报按实际完成时间统计，可附上待办与逾期。需要单个项目的日报时，从「今日任务」进一步筛选后生成。

![示例客户的两个项目，今日待办四项，其中一项逾期](Documentation/Images/Customer-workspace.png)

## 0.31.3 修复计划中心打开后无响应

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.31.3) · [项目显示方式](Documentation/Planner.md#显示项目归属) · [更新与修复](CHANGELOG.md)

修复「按项目」分组下周视图出现后可能一直转彩球的问题。升级后可以直接打开计划中心，保留已有分组和排期，无需重新同步 OmniFocus。窗口较窄时，放不下的项目仍可在「更多…」中查找。

## 0.31.2 完整标签与子任务排期

刷新 OmniFocus 后，在「计划中心 → 按标签 → [全部标签…](Documentation/Images/All-tags.png)」可搜索尚未使用的标签。当前范围没有任务的标签显示 0 项。新建本地任务时也可直接选择。

没有独立计划的子任务会显示「随上级 09:00」，跟随最近有计划的上级任务。可在[任务详情](Documentation/Images/Follow-child.png)单独安排日期。跟随时间不会写入子任务，也不会增加日历的独立计划数。

![周视图显示两个跟随上级时间的子任务](Documentation/Images/Follow-week.png)

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.31.2) · [标签筛选](Documentation/Planner.md#查看全部标签) · [子任务排期](Documentation/Planner.md#查看-omnifocus-子任务) · [更新与修复](CHANGELOG.md)

## 0.31.1 分清同名项目

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.31.1) · [项目显示方式](Documentation/Planner.md#显示项目归属) · [更新与修复](CHANGELOG.md)

计划中心选择「按项目」后，筛选条和任务默认显示「上级文件夹 › 项目」。多个项目都叫「交付阶段」时，可以直接看出各自归属。右侧「项目显示」可改成仅项目名、仅上级文件夹、最近三级或完整路径。

![周视图中三个同名项目保留各自的上级文件夹，展开的子任务也显示归属](Documentation/Images/Project-paths.png)

## 0.31.0 文档主题

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.31.0) · [五套主题预览](Documentation/Appearance.md#文档主题) · [更新与修复](CHANGELOG.md)

在「设置 → 知识库与阅读 → 文档主题」或「Aa」选择 OneLight 浅色、OneLight 深色、Mdmdt 浅色、Mdmdt 深色或 Phycat Cherry。主题独立于窗口的明暗，阅读、编辑和预览共用本机选择。「跟随界面」恢复纸屿原有排版。

![分栏编辑时使用 Phycat Cherry 预览同一篇示例笔记](Documentation/Images/Theme-split.png)

## 0.30.1 计划中心显示 OmniFocus 子任务

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.30.1) · [父子任务与排期](Documentation/Planner.md#查看-omnifocus-子任务) · [更新与修复](CHANGELOG.md)

在[日历](Documentation/Images/Subtasks-week.png)点「子任务」展开或收起下级。未排期的子任务随父任务显示，单独排期的子任务保留自己的日期。点标题打开详情，可从父任务进入下级，也能返回上级。

![中间层任务的详情显示上级和两个未排期子任务](Documentation/Images/Subtasks-detail.png)

## 0.30.0 AI 多文档专题整理与原文引用

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.30.0) · [专题操作与数据范围](Documentation/Topic.md) · [更新与修复](CHANGELOG.md)

在[文档列表](Documentation/Images/Topic-select.png)勾选同一知识库的 2 至 12 篇文档，点「整理专题…」。写下要比较的问题，在[预览](Documentation/Images/Topic-preview.png)中核对摘录和「发送文本」。确认后才通过 Codex CLI 生成，可能联网并使用额度。这次发送独立于 MCP 授权。

![虚构试读资料的专题核对窗口，左侧要点可按编号查看原文，右侧列出出处。结果由离线模拟 CLI 提供](Documentation/Images/Topic-result.png)

纸屿校验引用编号和文档覆盖范围，结论仍需对照原文。结果可复制、另存为 Markdown 或转为一篇新笔记。来源链接由本机生成。原文以后发生变化时，已保存的专题不会自动更新。

## 0.29.0 MCP 文件夹级只读授权

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.29.0) · [访问范围与升级说明](Documentation/MCP.md#文件夹级只读授权) · [更新与修复](CHANGELOG.md)

在「知识库 → MCP 访问… → 知识库授权」点「设置范围…」或「修改范围…」。选择「指定文件夹」，展开并勾选需要开放的分支，核对可读篇数后保存。所选目录包括下级和以后移入的文档。未选的分支和根目录文档不会出现在 MCP 工具结果中。

![只开放产品使用手册和技术知识，保留同一库中的私人笔记和日报](Documentation/Images/MCP-scope.png)

[工作日报转笔记](Documentation/Images/MCP-note.png)、编辑、移动、[批量导入](Documentation/Images/MCP-import.png)和访达同步都能预览保存位置的授权状态。所有使用同一 macOS 用户和纸屿数据目录的客户端共用授权。可读正文里的信息会原样提供给客户端。

**升级后原有整库授权保持有效。** 需要缩小范围的库可单独修改。更新应用后重启客户端中的纸屿 MCP 服务。已用标准安装路径的配置无需重写。

## 0.28.0 今日工作记录与实际完成日报

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.28.0) · [工作日报使用说明](Documentation/Planner.md#工作日报) · [更新与修复](CHANGELOG.md)

打开[今日任务](Documentation/Images/WorkDay-entry.png)，筛选项目、标签或关键词后点「工作日报…」。今天完成的任务，即使原定昨天或没有排期，也会进入今天的日报。日历里的「生成报告…」仍按计划日统计。

填写工作总结，可以选附本机备注、关联文档和[下一工作日计划](Documentation/Images/WorkDay-adjust.png)。在日报中调整待办不会改动排期。点「转为笔记…」并确认保存，可把当天的工作记录保留在个人知识库。也可复制 Markdown 或另存为独立文件。

![按实际完成时间汇总成果，手写总结并调整后续计划](Documentation/Images/WorkDay-light.png)

[深色模式与组合筛选](Documentation/Images/WorkDay-dark.png) · [工作日报 Markdown 示例](Documentation/WorkDay-example.md)

## 0.27.0 任务与知识库双向关联

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.27.0) · [操作说明](Documentation/OmniFocus.md#关联已有任务) · [更新与修复](CHANGELOG.md)

在「设置 → 扩展」启用 OmniFocus，并在计划中心完成一次读取。已有本机副本时可离线关联。

- 从任务出发，点任务标题，在「来源 → 关联文档…」搜索文档。之后可从任务详情或今日任务的文档图标返回原文。
- 从文档出发，打开「OmniFocus 任务… → 关联已有」。也可以选中文字后右键操作，勾选「保留原文定位」。在「已关联」中点日历图标查看计划中心里的任务。
- 每项任务可关联一篇文档，每篇文档最多关联 32 项任务。关联已有任务不改变 OmniFocus 备注和知识库内容。关联与选区留在本机，不随知识库导出，也不提供给 MCP。

![在文档中选择已同步的任务](Documentation/Images/TaskLink-existing.png)

[任务详情](Documentation/Images/TaskLink-detail.png) · [从文档打开关联任务](Documentation/Images/TaskLink-linked.png)

## 0.26.1 内置示例知识库

[下载 Apple Silicon 版与 MCP 配置](https://github.com/geyihan/PaperIsle/releases/tag/v0.26.1) · [各版本更新与修复](CHANGELOG.md) · [演示内容](Examples/DemoLibrary.json)

在侧栏选择「纸屿使用示例」。六篇教程使用虚构的散步手记，演示建库、写笔记、查看原件、摘录、整理和搜索。点击分组名称进入对应文件夹。可在设置中关闭「显示示例知识库」。

![全新账户中的纸屿使用示例](Documentation/Images/Demo-light.png)

[深色模式](Documentation/Images/Demo-dark.png) · [小窗口](Documentation/Images/Demo-narrow.png)

示例库只读，默认展示，不会导入个人库，也不会出现在 MCP 授权列表。升级只替换软件随附的资料，已挂载的知识库、个人笔记和 OmniFocus 中的项目保持原样。GitHub 从 0.26.1 起发布，早期版本的 `dist/` 路径对应本机历史构建。

## 0.26.0 OmniFocus 今日任务

[纸屿 0.26.0](dist/0.26.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.26.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.26.0-MCP.json)

- 启用 OmniFocus 后，从侧栏或计划中心打开[今日任务](Documentation/Planner.md#今日任务)。默认汇总所有项目和收件箱，分为已逾期、今日截止、今日计划、今日完成。每个任务实例只列一次。关闭扩展后入口隐藏。
- 支持同时按项目、标签和关键词筛选。点圆圈完成或重开可写任务，点项目路径定位到原层级。新建时预填当前时间和已选项目、标签，确认后才提交。
- 使用最近成功读取的本机副本。跨过截止时刻或本地午夜时重新分组。OmniFocus 内的改动仍按[原有刷新设置](Documentation/Extensions.md#启用与停止)同步。保留原有项目筛选、周计划和完成率口径。

## 0.25.0 OmniFocus 同步详情

[纸屿 0.25.0](dist/0.25.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.25.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.25.0-MCP.json)

- 在「计划中心 → 同步详情」或「设置 → 扩展 → OmniFocus → 同步详情」查看上次成功时间、最近变更、当前失联任务和读取失败原因。打开面板本身不会请求 OmniFocus。
- 以任务标识比对两次成功保存的副本。可以按变更类型筛选，用原名、现名或项目路径搜索。从计划中心进入还可以[定位到项目中的任务](Documentation/Planner.md#核对同步结果)。
- 首次读取建立对照。之后的无变化刷新保留本次运行中最近一批变更。退出纸屿后清空这批明细，当前失联任务仍可从本机计划恢复。
- 取消人工核对后，待核对提示继续保留。同一份本机资料由多份新版纸屿打开时，计划读取、写入和核对互斥。写入中途退出后仍需手动核对，不会自动重发。计划存档格式和 MCP 标准路径保持不变。

## 0.24.1 计划同步与知识库恢复

[纸屿 0.24.1](dist/0.24.1/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.24.1-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.24.1-MCP.json)

- 原周复盘跟进同一次重复任务。若旧数据不足以区分具体实例，保留快照并禁止从该行改动下一次任务。
- 计划中心写入回执不明时，阻止再次勾选、创建或编辑。重启后仍需在 OmniFocus 核对并成功手动刷新。重复父任务下可创建普通子任务。勾选父任务前检查下级的修改时间。
- 切换日期、隐藏取消项或刷新后保留分组筛选。选中分组为空时，日历报告不可用。单项达到 100 条改期记录后，OmniFocus 仍能同步新日期，本机手动改期上限保留。
- 回收后重新排序，再恢复文档或文件夹，原位置被占用时重新分配序号。手动顺序不再随编辑正文或重命名变化。

**兼容性**　写入独立复盘标识后，本机计划存档升级为格式 4。含格式 4 或单项超过 100 条日期变更记录的计划需用 0.24.1 或更高版本打开。知识库格式与 MCP 标准路径保持不变。

## 0.24.0 取消任务与完成率

[纸屿 0.24.0](dist/0.24.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.24.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.24.0-MCP.json) · [查看与恢复](Documentation/Planner.md#取消任务和恢复)

- [日历和未排期](Documentation/Images/Cancelled-week.png)默认隐藏已取消的本地任务、Markdown 计划和 OmniFocus 已放弃的任务。点击底部「显示已取消任务」或在右下角「…」中切换，重新打开计划中心恢复默认显示。
- 取消项不影响计划完成率、改期次数、临时工作和项目进度。没有有效计划时完成率显示「—」。[项目页](Documentation/Images/Cancelled-projects.png)可单独查看已取消记录。
- [复盘](Documentation/Images/Cancelled-review.png)保留取消记录。旧快照按当时保存的任务状态计算新统计，原始条目不变。日历报告与当前显示范围一致，取消项单独列出。

## 0.23.0 在纸屿创建和调整 OmniFocus 重复任务

[纸屿 0.23.0](dist/0.23.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.23.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.23.0-MCP.json) · [重复规则说明](Documentation/Planner.md#管理重复规则)

在「设置 → 扩展」开启 OmniFocus。升级后先在计划中心刷新一次，进入「项目」，选择具体项目或收件箱，点「[新建任务…](Documentation/Images/Rule-new.png) → 重复」。普通父任务下的子任务也可以单独重复。已有任务点「编辑并同步…」即可修改或移除规则。

- **[固定周期](Documentation/Images/Rule-weekly.png)** 支持每隔 1 至 99 天、周、月或年。每周可多选星期，「工作日」对应周一至周五。可自动跳过已错过的日期。
- **[完成后](Documentation/Images/Rule-relative.png)** 从实际完成时间开始计算下一次。两种方式都可按计划或截止时间排期。
- **点「应用」只更新表单**。确认「写入 OmniFocus」后，纸屿提交一次并回读核对。重复由 Mac 版 OmniFocus Pro 4.7 或更新版本管理，无需纸屿常驻。移除规则保留任务和日期。嵌套重复、指定结束次数等复杂设置仍在 OmniFocus 中管理。

## 0.22.0 在纸屿完成 OmniFocus 父任务和重复任务

[纸屿 0.22.0](dist/0.22.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.22.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.22.0-MCP.json) · [操作与限制](Documentation/Planner.md#直接完成或重开任务)

升级后在计划中心点一次「刷新 OmniFocus」。读取完成后，点任务左侧圆圈即可写回，无需再确认。新建和其他表单修改仍需确认。

- [完成普通父任务](Documentation/Images/Series-done.png)时，尚未独立完成的下级继承完成状态，包括当前折叠或筛选隐藏的任务。重开父任务后，下级恢复原有状态。已经单独完成的子任务保留完成时间。
- [重复任务和重复父任务](Documentation/Images/Series-repeat.png)只完成本次，后续安排由 OmniFocus 根据规则生成。已完成的这次标为「历史实例」，可在[今日完成](Documentation/Images/Series-today.png)中查看。再次勾选同名待办会完成下一次。
- 仅在能核对原计划日期、新增历史标识和父子层级时，纸屿才会将本次排期和改期记录移入历史，下一次重新计算。备注保留在原任务上。含独立复盘标识的本机计划存档需用 0.24.1 或更新版本打开。

## 0.21.0 在纸屿直接完成或重开 OmniFocus 任务

[纸屿 0.21.0](dist/0.21.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.21.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.21.0-MCP.json) · [操作与限制](Documentation/Planner.md#直接完成或重开任务)

- 在[扩展设置](Documentation/Images/QuickCompletion-enabled.png)中启用 OmniFocus 并读取一次完整目录。点[日历](Documentation/Images/QuickCompletion-calendar-done.png)、未排期、[项目](Documentation/Images/QuickCompletion-done.png)或[收件箱](Documentation/Images/QuickCompletion-inbox.png)里任务左侧的圆圈，即可完成任务。点已完成的勾号可重开。两次操作都直接写入，无需另行确认或开启后台自动同步。
- 点标题仍打开详情。新建任务和提交编辑表单仍需确认。0.21.0 中带子任务的任务组、重复任务需在 OmniFocus 中处理。
- 每次只提交一项的完成状态，自动回读核对，再更新今日完成和进度。本机排期、改期记录和备注不会上传。结果不明确时停止继续勾选，核对后刷新，防止重复提交。

## 0.20.0 OmniFocus 后台自动同步

[纸屿 0.20.0](dist/0.20.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.20.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.20.0-MCP.json) · [使用说明](Documentation/Extensions.md#后台自动同步)

- 在「设置 → 扩展 → OmniFocus」开启「[后台自动同步](Documentation/Images/Background-active.png)」。首次确认后读取一次，之后每 5、15 或 30 分钟更新。手动模式直接开启默认每 15 分钟，原有定时模式沿用原间隔。升级后默认保留原授权范围。
- 纸屿运行期间可关闭计划中心、切换到其他应用或关闭主窗口。点击程序坞图标可重新打开窗口，⌘Q 退出后停止读取。下次启动按本机设置恢复。
- 后台只读，不自动上传或重试写入。在扩展设置里可查看上次成功、下次读取、失败原因，也可点「立即同步」。编辑或写回期间暂缓，结束后已到期则补一次。

## 0.19.0 OmniFocus 任务双向同步

[纸屿 0.19.0](dist/0.19.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.19.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.19.0-MCP.json) · [同步与保护规则](Documentation/Planner.md#在计划中心写入-omnifocus)

- 在「[设置 → 扩展](Documentation/Extensions.md)」启用 OmniFocus，然后在计划中心点「读取 OmniFocus」。从 0.18.0 升级后先刷新一次。默认手动刷新，前台定时读取可另行开启。
- 打开「计划中心 → [项目](Documentation/Images/OmniSync-project.png)」，在项目或收件箱里新建任务。点任务右侧的「…」可[编辑并同步](Documentation/Images/OmniSync-edit.png)或[新建子任务](Documentation/Images/OmniSync-child.png)。项目和标签可按完整路径选择。切换项目会清空原父任务，避免跨项目错挂。
- 单次确认写入一项，再读取当前数据库核对结果。外部任务已被修改时拒绝覆盖。回执不明时先刷新核对，避免重复创建。本机计划、Markdown 待办与复盘不会自动上传。

## 0.18.0 扩展设置与 OmniFocus 项目

[纸屿 0.18.0](dist/0.18.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.18.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.18.0-MCP.json) · [扩展说明](Documentation/Extensions.md)

- 在「设置 → [扩展](Documentation/Images/Extension-disabled.png)」按需启用 OmniFocus。新安装与旧版升级默认关闭，不需要安装 OmniFocus。开关只保存在本机。关闭插件保留本机计划、关联和复盘。
- [打开扩展](Documentation/Images/Extension-enabled.png)后默认手动读取。可另行同意在计划中心处于前台时每 5、15 或 30 分钟自动刷新。首次成功读取项目目录后，计划存档需用 0.18.0 或更高版本打开。
- 在「计划中心 → [项目](Documentation/Images/Extension-client.png)」查看文件夹、项目和父子任务，包含空项目。可按客户汇总今日待办、今日完成、本周计划和项目进度。今日完成按实际完成时间计算。按项目标识[关联知识库文档](Documentation/Extensions.md#关联文档)，支持改名和目录移动。

## 0.17.0 从周复盘跟进任务

[纸屿 0.17.0](dist/0.17.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.17.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.17.0-MCP.json) · [跟进说明](Documentation/Planner.md#跟进任务)

- 在“计划中心 → 周复盘… → [跟进](Documentation/Images/Week-follow.png)”对照保存时和现在的任务。从原周能找到已改名、改期的任务。没有保存过快照的周按当前排期显示。
- 点击复盘中的任务或历史统计里的改期排行进入详情。支持搜索原名、现名、项目和标签。返回同周复盘时保留文字草稿和筛选条件。
- 本机计划和 Markdown 待办可以直接完成、重开和撤销最近一次快捷操作。操作只更新本机计划，原文、OmniFocus 状态和已保存的历史快照保持不变。与排期草稿冲突时暂停修改该任务。

## 0.16.0 复盘检索与周报

[纸屿 0.16.0](dist/0.16.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.16.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.16.0-MCP.json) · [复盘周报手册](Documentation/Planner.md#生成复盘周报)

- 打开“计划中心 → 周复盘… → [查找复盘](Documentation/Images/Week-archive.png)”，按周内任意一天、任务标题或手写复盘检索快照。支持未完成和延期筛选。
- 保存整周快照后点“生成周报…”。[默认摘要](Documentation/Week-report-summary.md)只含日期和统计，手写复盘、任务明细和下周待办可分别加入。[完整示例](Documentation/Week-report-example.md)中的本周状态取自快照，下周待办按打开报告时的本机排期生成。
- 核对[预览](Documentation/Images/Week-report-full.png)后可复制 Markdown、另存文件或转为个人笔记。日历原有的“生成报告…”继续按筛选结果生成。两类报告输出前都核对本机存档，检测到另一窗口修改后停用旧报告。

## 0.15.0 周复盘与下周排期

[纸屿 0.15.0](dist/0.15.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.15.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.15.0-MCP.json) · [计划中心手册](Documentation/Planner.md)

从[计划中心右下角](Documentation/Images/Week-entry.png)进入“周复盘…”。三个页签按所选周汇总所有来源，忽略日历上的临时筛选。原有“生成报告…”仍按当前筛选导出。

- [周复盘](Documentation/Images/Week-review.png)对照本周和上周，查看未完成、延期、取消和临时完成的任务。保存后补写总结、问题和改进事项，原有完成率保持不变。
- [下周排期](Documentation/Images/Week-schedule.png)支持多选后点日期、拖动到日期、逐项撤回和批量确认。首次跨周批量改期时保留调整前的快照和原计划日，改期原因只写入纸屿。
- [历史统计](Documentation/Images/Week-history.png)显示最近 12 周的完成率、按项目和标签分组的完成情况、任务构成及累计改期排行。没有快照的往周留空。

**版本兼容**　存在周快照时，本机计划存档会使用版本 2，旧版纸屿无法读取这份计划文件。清除 OmniFocus 计划副本会移除快照内对应条目，重新计算统计，保留手写复盘文字。本次更新保留知识库格式和标准 MCP 路径。

## 0.14.0 计划报告与标准 MCP 路径

[纸屿 0.14.0](dist/0.14.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.14.0-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.14.0-MCP.json) · [示例周报](Documentation/Plan-report-example.md)

- [计划中心 → 生成报告…](Documentation/Planner.md#生成报告)按当前日期、来源和筛选结果生成日报、周报、月报、复盘或未排期清单。支持[预览](Documentation/Images/Plan-report.png)、复制 Markdown、另存独立文件、转为个人笔记。计划完成率只算计划内任务，临时工作单列，改期原因默认关闭。
- [MCP 访问](Documentation/MCP.md#发给同事)统一指向 `/Applications/纸屿.app/Contents/Helpers/paperisle-mcp`。安装时保留应用原名。各客户端共用标准路径，不再选择用途。若已有含用户名的旧配置，只替换 `paperisle` 服务项。各自的知识库和授权不会随配置分发。

## 0.13.2 MCP 配置分享

[纸屿 0.13.2](dist/0.13.2/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.13.2-arm64.dmg) · [通用 MCP 配置](dist/PaperIsle-0.13.2-MCP.json) · [安装与授权说明](Documentation/MCP.md#发给同事)

0.13.2 曾区分本机与[分享配置](Documentation/Images/MCP-team.png)。0.14.0 起已合并为统一标准路径。

## 0.13.1 简白导航与链接

[纸屿 0.13.1](dist/0.13.1/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.13.1-arm64.dmg) · [配色和切换说明](Documentation/Appearance.md#简白)

简白风格的「首页 / 目录」和知识库选中行改用浅蓝底、深蓝字。[添加资料、文档列表和浏览目录](Documentation/Images/Blue-home.png)等操作使用同一蓝色。[深色模式](Documentation/Images/Blue-dark.png)使用深蓝底和浅蓝字。主按钮保持黑白，完成进度保持青绿色，[文件夹自定义颜色](Documentation/Images/Blue-folder.png)及雾青风格保留。切换入口为设置（⌘,）→ 界面风格。

## 0.13.0 可切换的全局界面

[纸屿 0.13.0](dist/0.13.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.13.0-arm64.dmg) · [切换方式及兼容说明](Documentation/Appearance.md)

**设置（⌘,）→ 界面风格** 提供「简白」与「雾青」。首次使用默认简白，原有用户保留雾青。也可从菜单栏「显示」或阅读页「Aa」切换。两种风格均可跟随系统或指定浅色、深色。

![简白知识库与侧栏](Documentation/Images/Plain-home.png)

- [专注阅读](Documentation/Images/Plain-focus.png)使用左对齐标题、正文分隔线和跟随章节的目录。窄窗口自动收起目录。标题下的操作不占用原文字符，文档回链和摘录继续定位原句。
- [计划中心](Documentation/Images/Plain-week.png)、[三栏浏览](Documentation/Images/Plain-columns.png)、[编辑器](Documentation/Images/Plain-editor.png)和应用内面板使用同一套外观。简白下的草稿、摘录、模板和订阅位于侧栏「更多选项」。
- 界面偏好保存在本机，不写入共享知识库。切换不会启动 OmniFocus 或更改 MCP 授权。

## 0.12.0 计划中心与 OmniFocus

[纸屿 0.12.0](dist/0.12.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.12.0-arm64.dmg) · [计划中心使用说明](Documentation/Planner.md)

- 从侧栏或 ⇧⌘Y 打开。支持日、周、月、未排期和复盘。默认按标签筛选，可以[切换到项目](Documentation/Images/Planner-projects.png)或知识库。多选匹配任一项并按任务去重。
- 本地新建、文档、原文选区及 Markdown 待办均可排期。改期保留原因，[单日复盘](Documentation/Images/Planner-review-day.png)按首次安排的日期查看。临时工作单列，计划完成率仅统计计划内任务。
- “读取 OmniFocus”确认后读取默认数据库内全部任务的标题、项目、标签及日期状态等字段。手动刷新，不读备注或附件，不回写外部任务。计划和选区明文保存在本机，知识库备份、导出和 MCP 均不包含计划归档。已使用模拟对象验收，未连接个人数据库。

![隔离示例库的周计划](Documentation/Images/Planner-week.png)

## 0.11.0 原文与 OmniFocus 任务

[纸屿 0.11.0](dist/0.11.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.11.0-arm64.dmg) · [使用说明、权限与故障恢复](Documentation/OmniFocus.md)

- 在正文或原件选中文字，右键“创建 OmniFocus 任务…”。核对任务名、项目、标签、截止时间和备注，点击“创建到 OmniFocus”后才会提交。可关闭附文或从整篇文档新建任务。[创建界面](Documentation/Images/OmniFocus-create.png)
- 阅读页右上角“…”或文档右键的“OmniFocus 任务…”可[查看关联与上次状态](Documentation/Images/OmniFocus-links.png)。点击任务备注中的纸屿回链可[返回并标记原文](Documentation/Images/OmniFocus-highlight.png)。匹配不唯一时只打开来源文档。
- 关联和选区保存在本机，不进入知识库导出和 MCP。任务内容可能随 OmniFocus 同步。未收到可靠回执时保留“待核对”，允许验证任务链接后恢复关联。已使用模拟数据库验证脚本逻辑，未对个人 OmniFocus 数据库实测。
- 原计划 0.10.4 的界面调整合并到本版发布。[侧栏、图标按钮和空状态](Documentation/Appearance.md#侧栏菜单)统一使用雾青配色。首页、最近访问、列表、表格、卡片、图谱与阅读侧栏共用文档操作菜单。

## 0.10.3 侧栏菜单对齐

[纸屿 0.10.3](dist/0.10.3/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.10.3-arm64.dmg) · [深色侧栏](Documentation/Images/Sidebar-dark.png) · [浅色侧栏](Documentation/Images/Sidebar-light.png)

“全部文档”到“订阅更新”共用固定图标列和文字起点，行高 30 点，行间距 3 点。草稿和订阅计数靠右，显示数字时文字保持原位。“我的发布”和“导入资料”也按相同方式对齐。知识库目录树保留原来的展开箭头和分层缩进。

## 0.10.2 雾青玻璃与专注阅读

[纸屿 0.10.2](dist/0.10.2/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.10.2-arm64.dmg) · [外观设置与兼容说明](Documentation/Appearance.md) · [深色阅读](Documentation/Images/Mist-dark.png) · [三栏浏览](Documentation/Images/Mist-columns.png)

![雾青专注阅读](Documentation/Images/Mist-focus.png)

- ⌘, 打开设置，选择跟随系统、浅色或深色。“雾青玻璃”默认开启，关闭后隐藏顶部雾岭并保留实色纸面。系统减少透明度或提高对比度时自动用实色。
- 阅读工具栏中的太阳或月亮切换明暗。Aa 可恢复跟随系统，也可调字体、字号或玻璃开关。⇧⌘F 切换专注阅读和三栏浏览。专注模式的属性与双向链接、本文任务和已有摘录在右上角“…”中。
- macOS 26 起使用系统液态玻璃，较早受支持的系统使用磨砂材质。正文始终不透明。顶部雾岭在工具栏内渐隐，切换深浅色时保留正文选区。旧版设置、知识库和 MCP 访问范围保持兼容。

## 0.10.1 多客户端 MCP 接入

[纸屿 0.10.1](dist/0.10.1/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.10.1-arm64.dmg) · [客户端列表、配置位置、权限与联测说明](Documentation/MCP.md)

1. 从固定位置打开纸屿。在“知识库 → MCP 访问… → [连接客户端](Documentation/Images/MCP-clients.png)”搜索软件名、IDE 或 CLI。共 17 个具名预设，含 Cursor、VS Code、JetBrains AI Assistant、Zed、Claude Code、Gemini CLI、OpenCode、GitHub Copilot CLI、Codex 和 Claude Desktop。
2. 按所选客户端复制命令或配置，分别在终端运行或合并到对应设置。未列出的本机 stdio 客户端可选“通用 MCP”，复制完整 JSON、单个服务对象或手动填写参数。无需安装 Codex。纸屿不会自动修改客户端文件。
3. 在“[知识库授权](Documentation/Images/MCP-grants.png)”里选择允许读取的库。同一用户和纸屿数据目录下的所有客户端共用授权，0.29.0 起可以[指定文件夹](Documentation/MCP.md#文件夹级只读授权)。选中某个客户端只会切换接入说明。撤回后下次调用生效，已经发给客户端的内容无法收回。
4. “检测服务”验证两种握手与六个工具。客户端能否启动服务取决于它使用的配置和运行环境。当前仅支持本机 stdio，未提供 HTTP 或 SSE 端点。各客户端的验证深度见[联测与验收](Documentation/MCP.md#联测与验收)。

## 0.10.0 让 Codex 读取纸屿知识库

[纸屿 0.10.0](dist/0.10.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.10.0-arm64.dmg) · [接入、权限与工具说明](Documentation/MCP.md) · [开发记录](Documentation/Development.md)

1. 在“知识库 → MCP 访问…”或设置页打开[授权面板](Documentation/Images/MCP-access.png)。“检测服务”核对应用内置的六个只读工具。
2. 默认所有知识库均关闭。点“允许读取…”并核对库名和路径。0.10.0 的授权包含该库全部子目录和以后保存的资料，同一用户和数据目录下的 MCP 客户端共用。客户端可能把结果发给模型。
3. 在“连接 Codex”复制终端命令或 TOML 配置。命令会指向当前应用内的服务，移动应用后需更新路径。纸屿不会自动修改 Codex 配置。授权和客户端注册是独立操作。

可在 Codex 中按目录和关键词查找、读取正文、核对原件文字及定位符。服务不提供写入、附件下载、私人摘录、草稿、历史和 OCR 缓存。关闭纸屿窗口后仍可读取。可单库撤回或撤回全部，移除挂载也会撤回该库权限。已交给客户端的资料无法收回。

## 0.9.3 图片与扫描件本机文字识别

[纸屿 0.9.3](dist/0.9.3/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.9.3-arm64.dmg) · [操作说明](Documentation/Recognition.md) · [开发记录](Documentation/Development.md)

| 入口 | 输入与结果 |
| --- | --- |
| 知识库 → 本机文字识别… ⌥⌘I | 按需处理图片和扫描 PDF。右键点击文件夹可包含所有子目录。按原件内容去重，可取消、重试、重建或清理 |
| ⌘K 或 ⇧⌘K 搜索 | 当前范围或全部知识库都可查找识别文字。点击命中项定位真实页码，切换[原页与识别文字对照](Documentation/Images/OCR-reader.png)，支持查找、放大和复制 |
| 识别列表 → … | 管理[本机明文缓存](Documentation/OCRCache.md)。相同原件跨文档共用结果。清理后原件和正文保留。识别结果不随应用内备份和导出带走 |

**兼容性**　首次保存整份无可读文字的 PDF 会把该库升级为[格式 5](Documentation/ScannedPDF.md)，此后需用 0.9.3 或更高版本打开。单纯打开和识别不改变旧库格式。PDF 中已有可读文字的页面整页跳过，含文字页眉的扫描图可能漏检。识别结果可能出错，可回到原页核对。

## 0.9.2 本机整库备份与恢复

[纸屿 0.9.2](dist/0.9.2/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.9.2-arm64.dmg) · [备份范围与操作说明](Documentation/Backups.md) · [开发记录](Documentation/Development.md)

| 入口 | 输入与结果 |
| --- | --- |
| 知识库 → 备份与恢复… ⌥⌘B | 选择本机已加载库，核对文档、文件夹、原件和可用空间。确认后生成独立文件夹，包含所有层级、空目录、已保存内容、双链与引用的原件 |
| 校验与恢复 | 选择本机备份或其他位置含 `backup.json` 的外层目录，校验完整性。原库已加载时可按文档、目录查看[差异](Documentation/BackupComparison.md)，点条目对照字段、路径和正文变化 |
| 设置 → 从备份恢复… | 原库缺失时也能校验。恢复为新库会生成独立标识，保留库内关联，原库和备份不变。确认「只读打开新库」后加入侧栏，编辑权限在设置中管理 |

备份未加密，默认与个人库同盘，磁盘损坏可能同时丢失两份数据。可以选择其他本地磁盘。草稿、回收站、历史、摘录、收藏、阅读记录、模板与本机索引不随整库备份转移。写入时重新核对源文件和目标位置，拒绝覆盖已有目录。

## 0.9.1 双链修复与孤立文档整理

[纸屿 0.9.1](dist/0.9.1/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.9.1-arm64.dmg) · [使用说明](Documentation/Health.md#指定目标或建立引用) · [开发记录](Documentation/Development.md)

| 入口 | 输入与结果 |
| --- | --- |
| 健康检查 → 目标失效、同名链接、未绑定链接 | 选“修复链接…”，按目录和内容区分同名目标。预览列出原目标、新目标及影响次数。确认后同一篇里相同标签一起生效，原文和正文修改时间保持不变 |
| 健康检查 → 孤立文档 | 选“建立引用…”，选择另一篇来源文档，复用其中已有的未绑定标签，或在文末追加新链接。遇到重名可填写别名，目标文档内容不变 |
| 阅读页 → 属性与双向链接 | 查看来向和去向，调整已有目标或让其他文档引用本文。保存后自动刷新。需要撤回时从[来源文档的版本历史](Documentation/History.md)恢复 |

只在同库内操作。只读、来源有未保存草稿、目标失效、预览过期、自引或新关联会引入循环时停止提交。健康检查修复后保留原分类和筛选词。

## 0.9.0 快速打开、任务清单与文档看板

[纸屿 0.9.0](dist/0.9.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.9.0-arm64.dmg) · [开发计划与操作边界](Documentation/Development.md)

| 入口 | 输入与结果 |
| --- | --- |
| [快速打开](Documentation/QuickOpen.md) ⇧⌘P | 在所有已加载的库中按标题、路径和标签查找。`交接资料/存档` 直达文件夹，`#交接 周会` 组合匹配。上下键选择，回车打开，Esc 保留当前页面。正文和附件沿用 ⇧⌘K |
| [任务清单](Documentation/Checklist.md) ⇧⌘J | 编辑器选中多行后点任务按钮，或输入 `- [ ] 任务` 与 `- [x] 已完成`。保存后可在侧栏按库、关键词和进度筛选。阅读页的清单按钮只看本文。勾选写回原行，点文字切回正文并高亮 |
| [文档看板](Documentation/Board.md) ⇧⌘B | 进入一个库或文件夹，按“状态”属性查看全部下级目录的文档。拖动卡片或在卡片菜单修改、清除状态，支持自定义列和独立的全文检索。点标题打开原文 |

清单和看板沿用原有正文、属性和历史。只读库和示例库仅供查看，草稿冲突、过期快照与不可写的历史目录会阻止更新。勾选改变正文修改时间，改状态保留原时间。首次增加属性时按原规则升级旧库清单。没有新增同步服务或任务数据库。

## 0.8.0 写作与知识库整理

[纸屿 0.8.0](dist/0.8.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.8.0-arm64.dmg)

| 入口 | 操作和结果 |
| --- | --- |
| [Markdown 编辑器](Documentation/MarkdownEditor.md) | ⌘N 新建或 ⌘E 编辑，默认即时排版，可切换源码、分栏和预览。选中文字可加粗、设斜体、加删除线或转成行内代码，选中多行可切换标题、引用和列表。在正文按 ⌘F 查找和替换，全部替换先确认，⌘Z 一次撤销，⇧⌘Z 重做 |
| [本机草稿箱](Documentation/Drafts.md) | 停笔约 0.7 秒后自动暂存，或点“保留草稿并关闭”立即暂存当前篇并关闭标签。侧栏或 ⇧⌘D 打开草稿箱，按库名、标题、正文、标签搜索。继续编辑时核对原文和目录。若原文已变更，可另存新笔记，旧稿保留 |
| [标签管理](Documentation/Tags.md) | 侧栏“标签 → 管理”或右键知识库，按标签浏览文档。支持改名、合并和整库移除。显示每篇文档修改前后的标签，确认后一次提交。只读库可检索浏览和筛选 |

暂存与正式保存分开。草稿使用本机明文文件，只保留待添加、待移除的资料名称。恢复后需核对并重新选择附件操作。正式保存会清除对应草稿，保留原有文档历史规则。该版本尚未接入跨设备服务、MCP 与 OmniFocus。原有库清单和 SQLite 索引格式不变。

标签操作覆盖所选知识库的全部子目录，不受当前筛选范围限制。合并时去掉重复项，不会重写历史版本、模板、已存搜索或智能文件夹规则。批量整理不生成单篇正文历史，合并后的原标签分布不能自动恢复。

## 0.7.0 部门共享与订阅

[纸屿 0.7.0](dist/0.7.0/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.7.0-arm64.dmg) · [发布预览](Documentation/PublicationPreview.md) · [存储与冲突](Documentation/PublicationStorage.md) · [订阅更新](Documentation/Subscriptions.md)

| 角色 | 操作 | 结果 |
| --- | --- | --- |
| 发布者 | 右键点可编辑的库或目录，选择“发布整个知识库…”或“发布文件夹…”，指定空目录并核对预览 | 确认后生成独立共享库。选单个文件夹时，包含下级、空目录和文档原件，排除上级和旁支 |
| 发布者 | 在侧栏“我的发布”点“检查更新…”，或在原目录用“分享 → 更新发布…” | 显示新增、修改、移除和原件数量。同一目录的库标识保持稳定，确认后才写入。目标被别人改过时停止更新 |
| 接收者 | 在侧栏“订阅更新”中只读挂载一次，之后启动或按 ⌘R 刷新 | 按库和变更类型查看文档，支持逐条、按类别和整库已读。打开文档保留未读标记，已读状态各自独立 |

适合单人维护、多人查阅。同事需要有权读取该目录及其中的文件。纸屿不传输文件、不修改共享权限。网盘逐个同步文件时，清单和正文可能暂时不一致，需等文件到齐后再刷新。发送固定版本仍可用原来的“分享文件夹副本”或“分享选集”。

## 0.6.2 知识库维护与模板

[纸屿 0.6.2](dist/0.6.2/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.6.2-arm64.dmg)

| 功能 | 操作与边界 |
| --- | --- |
| [健康检查](Documentation/Health.md) | 在库首页点“健康检查”。按完整知识库检查失效、同名及未绑定链接、孤立文档、未归档、无标签、90 天未维护、原件无文字和空文件夹。结果按分类检索，可在可写库内批量移动或补标签。孤立笔记和空目录可以保留 |
| [重复资料](Documentation/Duplicates.md) | 在检查面板或“知识库”菜单进入。分别查看非空正文一致、原件摘要一致、标题相同的分组。比较正文、标签、属性、引用和附件。本库可写时可确认将单篇移入回收站。跨库仅对比，不自动合并或删除 |
| [校验库文件](Documentation/Audit.md) | 从健康检查或设置进入。单独选择文件夹也能校验未挂载的库。只读检查清单、正文、原件摘要和解析结果，显示异常相对路径。共用原件按实际存储路径计一次，不改写文件 |
| [模板中心](Documentation/Templates.md) | 侧栏或 ⌥⌘N。预览、复制内置模板，或把文档的正文、标签和属性另存为模板。标题和正文支持 `{{日期}}` 和 `{{时间}}`。用模板生成草稿，在编辑器确认目标目录并保存后写入库 |
| 专注阅读 | 没有记录过布局选择的设备默认使用专注阅读。点标题在当前列表按名称切换，摘要和标签用于区分同名文档。⇧⌘F 切换三栏与专注布局，设置中也可选择。返回首页、搜索和切换目录会保留布局偏好 |

**存储边界**　知识库清单、分享格式和本机索引格式不变。自定义模板单独保存在本机明文文件 `templates.json`，最多 100 份，文件上限 4 MiB。模板定义、附件和原文绑定不会因另存模板而进入新库。套用并保存的文档会随目标知识库正常分享。正文中自行写下的路径、姓名等会原样保留。

## 0.6.1 知识库首页、最近访问与组合搜索

[纸屿 0.6.1](dist/0.6.1/纸屿.app) · [Apple Silicon 安装镜像](dist/PaperIsle-0.6.1-arm64.dmg) · [搜索条件和定位](Documentation/Search.md) · [首页与访问记录](Documentation/Home.md)

| 入口 | 用法和边界 |
| --- | --- |
| 侧栏点库名 | 每库独立首页，展示最近阅读、置顶文档、常用文件夹、最近更新、容量及 90 天未维护的文档。点“待整理”查看库根目录的文章。工具栏可切回目录 |
| 文档菜单、⌘3 | 将常用文档置顶到所在库首页。最近访问按库和文档 ID 去重，可按库过滤、逐条移除或清空。清空记录会保留收藏、置顶和续读位置 |
| ⌘K、⇧⌘K、⌥⌘F | 分别在当前范围搜索、跨库搜索、打开条件表单。输入 `灰度演练 type:docx tag:交付 -废弃` 可找到含关键词、有 Word 原件、带交付标签且不含废弃的文档。按回车或点选结果打开命中位置，⌘1 返回列表 |
| 保存搜索 | 记录本机查询及筛选范围，点侧栏名称重新计算。按相关度排序时，标题精确匹配权重最高。命中正文或原件时显示上下文。仅按标签等条件筛选时保留阅读进度 |

本次沿用原库清单和 SQLite 格式，设置新增可选字段。访问、文档置顶和已存搜索分别保留至多 256 篇、512 篇和 64 条。未保存的搜索不会作为搜索记录写入本机设置。旧版重新保存同一份设置时可能丢失新版字段。机器之间分享知识库不会传递这些本机偏好。

## 0.6 大库、版本历史和资料同步

[纸屿 0.6.0](dist/0.6.0/纸屿.app) · [安装镜像](dist/PaperIsle-0.6.0-arm64.dmg) · [目录、整理与导入](Documentation/Organization.md) · [分享与恢复](Documentation/Storage.md) · [检索与订阅](Documentation/LocalIndex.md)

| 入口 | 行为和边界 |
| --- | --- |
| 文件 → 知识库用量… | 查看文档、内容和清单容量。按大小列出原件及被几篇文档共用，可点击打开引用文档。原件只按实际存储路径计一次 |
| 文档右键或阅读菜单 → 版本历史… | 对比正文、标题、属性、链接和附件，恢复为一个新版本。保留当前归属和手动顺序。编辑前自动保存，恢复前也会留一份。每篇通常保留最近 20 份，目录批量操作不逐篇记版本。[记录范围和恢复规则](Documentation/History.md) |
| ⌘O 或编辑器添加资料 | 导入常见图片、DOCX、XLSX、PPTX 及原有文字资料。可从原文和编辑器快速查看，编辑时移除或撤销移除。Office 可检索提取的文字，图片可按文件名查找。0.9.3 增加了本机图片识别。仍不读取旧版二进制 DOC、XLS、PPT。[格式和预览限制](Documentation/Attachments.md) |
| 可写目录 → 同步访达文件夹… | 首次选择来源，预览并勾选变动。以后打开面板或点“重新检查”时按内容摘要检测。修改后另存为新文档，移除只更新本机记录。原文、旧文档及批注保留。没有双向写回和后台监听。[关联和异常处理](Documentation/FolderSync.md) |

**容量与存储**　每库最多 5,000 篇文档，正文生成的 Markdown 与原件合计 512 MiB，清单另限 16 MiB。单批仍限 200 份、64 MiB。来源提取文字计入 96 MiB 和 250,000 段预算。打开库仍逐份验完整性，校验后按需重新读取原件字节。可复用已提取文字，满足校验条件时 SQLite 仅重写变化的文档。这个设计保留了直接交付文件夹的能力，大库首次打开和完整校验仍需时间。

**兼容与隐私**　挂载旧库不会自动改写清单。保存图片或新 Office 附件后使用清单版本 4，需要纸屿 0.6。超过 0.5 容量的库也需新版。旧版兼容导出遇到不兼容的内容会停止。历史版本包含完整原件的明文副本，访达关联保存路径及摘要，索引包含可检索文字。三者都只在本机保存，额外占用磁盘，不参与应用内分享。

## 知识库目录

**子文件夹数量和层级已取消固定上限。** 目录使用稳定 ID 和上级 ID，展开、计数和路径查找通过迭代完成。实际规模受清单容量、可用资源和导入时的系统路径限制。目录、简介和文档属性共用清单容量。自动化测试分别验证了 2,048 层嵌套和 2,048 个同级目录后继续新建。

| 入口 | 操作与结果 |
| --- | --- |
| ⇧⌘N、⌘P | 在可写库的当前位置新建子目录。按名称或 `上级/下级` 检索已挂载的目录。常用文件夹可置顶，退出保存展开状态 |
| 文件夹首页 | 单击进入下一层，可用顶部路径返回。可编辑简介、维护人、颜色和图标。快捷方式单列，只打开原文，不计入本层文章。右上角「… → 打开目录与筛选」切到原目录，未筛选的列表仍有最近更新和收藏 |
| 文章卡片与列表 | 只列本层文章。单击在标签里打开，右键可选择「打开阅读」。每个目录单独记忆显示方式和文章排序，侧栏数字仍包含下级文档 |
| 拖放与回收站 | 拖到侧栏目录可移动，同级条目在主列表中拖放可排序。移除整棵树时先确认数量并保存本机副本。“文件 → 回收站…”可恢复原目录、所有子文件夹、文档和原件。原上级不存在时恢复到库根目录，有冲突则拒绝覆盖 |
| 文件 → 新建智能文件夹 | 可按库、关键词、标签、类型、近 7 天更新或 90 天未维护、属性名与值组合筛选。规则保存在本机，所有条件同时成立才显示文档 |
| 编辑文档 | 选择故障案例、项目交付、会议纪要、操作手册模板，或复用同库文档正文。可设置类型、项目、状态、作者、版本和自定义文本属性 |
| `[[文档标题]]` | 保存时只绑定同库中标题唯一的其他文档。目标改名后仍按 ID 打开。未解析的标题在重新保存正文时再次尝试匹配。属性面板展示引用和反向链接 |
| 列表、表格、卡片、图谱 | 按同一组结果切换视图。图谱最多显示前 48 篇文档和 144 条有向关联。选集未包含的目标无法打开 |
| 分享文件夹 | 在确认页全选，保留当前文件夹及全部子目录，包括空目录。部分勾选只保留选中文档和所需路径。输出是独立可挂载的库，排除原来的上级和旁支目录记录 |
| 只读库 → 订阅更新 | 启动或按 ⌘R 刷新，对比同一路径、同一库 ID 的新增、修改、移除记录。标记已读只改变本机基准。另行导出的独立快照没有自动更新通道 |

**旧版边界**　读取和挂载本身不会升级原库。保存文件夹首页、手动排序、文档属性或已解析的链接需要清单版本 3 或以上，纸屿 0.4 无法读取。清单版本 2 超过 8 层或 500 个文件夹时也需要 0.5。旧版兼容导出会生成全库的独立副本，移除目录、标签、属性、手动顺序和链接绑定，保留全部正文和原件。

## 目录与导入

首次打开显示文档目录。已有阅读记录时优先恢复上次的目录或文章。⌘1 返回目录，点击标题或按 ⌘2 进入阅读。⇧⌘F 切换阅读布局。

| 操作 | 结果及边界 |
| --- | --- |
| 选择一个可写库，按 ⇧⌘N | 在当前位置新建文件夹。通过侧栏的更多菜单重命名、移动或将整个文件夹移入回收站。可在同一库内拖动文档到目录。路径导航可以返回上级 |
| ⌥⌘O 选择普通文件夹 | 先预览 Markdown、TXT、PDF（0.9.3 起支持纯扫描件）、图片和现代 Office 文档。可取消勾选、统一加标签、保留层级或平铺。每份一篇模式保留可检索全文和原件，未写正文时直接阅读来源。合并模式先进入编辑器，保存时生成一篇专题 |
| 侧栏标签和目录工具栏 | 标签与关键词、资料类型、归档状态和指定目录同时生效。可只查当前层。标签旁的数字是库内总量，筛选栏数字是本次结果数。可按更新时间、标题、资料数量排序，示例始终位于用户文档之后 |
| 勾选文档，或按住 Shift 连选 | 同库批量移动、添加或移除标签、分享选集。跨库列表先选一篇，全选仅覆盖该篇所在库。只读挂载仅开放阅读和导出 |
| 目录上方的“分享” | 当前文件夹与下级文档进入确认列表。筛选时按钮变为“分享结果”，只带入命中项。勾选文档后使用“分享选集”。目录菜单中的“分享文件夹”仍按完整子树取文档 |

每篇归属一个文件夹，可有多个标签。标签允许中文逗号、英文逗号或井号分隔，自动合并重复项。每篇最多 24 个标签。逻辑目录保存在清单里，访达中的原件位置稳定。移动和改标签保留文档 ID 和正文时间，已有回链、续读和摘录仍可定位。手工单独复制 Markdown 会丢失库里的目录和标签。

普通文件夹预览会跳过隐藏项、链接、应用包、已识别的知识库和不支持的文件，提供跳过原因。扫描上限为 10,000 项、200 个候选文件、256 MiB 预检量。实际所选原件总量在去重前最多 64 MiB。按目标目录和原件内容去重，同目录重复项不更新标签，不同目录可分别收录。没有资料的空目录不会自动创建。提交前再次检查文件和库修订，若选中的文件失效、越界或发生写入冲突，本批不会发布新清单。

[清单字段、容量和异常处理](Documentation/Organization.md) · [目录和筛选](Sources/PaperIsle/LibraryBrowser.swift) · [文件夹预检](Sources/PaperIsle/ImportScan.swift) · [目录与标签校验](Sources/IsleCore/Organization.swift)

## 0.3 摘录与批注

这一版借鉴了 [Zotero 的批注与出处回跳](https://www.zotero.org/support/pdf_reader)、[Readwise Reader 的划线与笔记](https://docs.readwise.io/reader/docs/faqs/highlights-tags-notes) 和[摘录导出](https://docs.readwise.io/reader/docs/faqs/exporting)。交互适配纸屿的离线阅读和部门文件夹分享，未接入这些服务。

| 操作 | 结果 |
| --- | --- |
| 从正文或原文选择一段文字，按 ⇧⌘H | 打开摘录窗口，自动带入资料名称和起始行、页码或最近的章节。可以添加批注，⌘S 保存。也可用选区按钮或右键菜单 |
| ⇧⌘L 或侧栏“我的摘录” | 查看全部本机摘录。可按引文、批注、文档标题、文件名或出处搜索。阅读器顶部荧光笔图标直接筛选当前文档 |
| “回到原文” | 按知识库、文档和来源标识切换到对应位置。阅读器用淡青色标记已存引文，查找高亮优先显示。原文变化后只在引文仍唯一匹配时重新定位 |
| “整理导出…” | 初始勾选当前一条，可再选其他条目或全选筛选结果。按摘录时间从新到旧，复制 Markdown、另存独立文件，或生成待编辑的个人笔记。转为笔记后再次保存才写入知识库 |

**两种分享方式的区别**。分享知识库时会带出所选文档关联的完整资料，私人摘录和批注文件不随包导出。通过“整理导出”只带出勾选的引文、文档标题、库名、文件名、出处和文档回链，默认不带批注，不附原件。勾选“包含个人批注”后，批注会成为输出正文的一部分。转为笔记的内容与其他笔记一样可以被分享。回链指向原库和文档 ID，接收者需要挂载同一库才能打开，只有独立选集时仍可阅读文字。

**保存范围**。单条引文最多 2,000 字，批注最多 1,000 字，最多 2,000 条且文件总量不超过 16 MiB。引文来自渲染的连续正文，不能跨过自动生成的页码或控件。摘录窗口保留保存当时的出处。原库断开、文档移除或内容无法唯一定位时，引文与批注仍可检索和导出。移除一条摘录会同时移除其批注，不能通过文档恢复副本还原。

**存储取舍**。`~/Library/Application Support/PaperIsle/clippings.json` 是独立的本机明文文件，权限为 0600。`schema` 为摘录文件版本，`items` 为记录数组。每条记录包含库、文档与可选来源 ID，保存时的标题、库和来源名、定位文字、引文、批注、创建时间、原文修改时间及 UTF-16 起始偏移。这样只读库不会被修改，代价是换设备后不会自动同步。文件损坏、链接异常、内容被其他进程更改或锁冲突时拒绝覆盖。日志只记录操作和结果，不记录引文与批注。

[选区与回跳](Sources/PaperIsle/ClippingAnchor.swift) · [本机存储](Sources/PaperIsle/ClippingStore.swift) · [摘录本](Sources/PaperIsle/ClippingNotebook.swift) · [Markdown 输出](Sources/PaperIsle/ClippingMarkdown.swift)

## 0.2 阅读与续读

- **直接读原文**。没有手写正文且只有一份资料时，首次打开直接显示该资料的可提取全文。“专题”返回概览，点文件名再读原文。已写正文或附带多份资料时，先显示专题。来源之间可通过目录切换。
- **目录与定位**。⌥⌘T 显示当前目录和所有来源。Markdown 识别一至六级井号标题，代码块里的标题不参与目录。纯文本和无标题 Markdown 每 50 个非空段落提供一个定位点。PDF 依据实际含文字的页码定位，空白页不重新编号。顶部行号或页码打开原文核对窗口。专注阅读时也能操作。
- **查找**。⌘K 检索当前范围，⇧⌘K 跨库检索。阅读器按命中的正文或原件片段定位。⌘F 在当前显示的文章或原文里查找，⌘G 和 ⇧⌘G 循环切换，Esc 退出。查找忽略大小写，使用不重叠的连续匹配，最多高亮前 2,000 处，超限时计数后带加号。命中可见时顶部显示命中行或页，滚离后显示窗口首行或页。正文经过排版，Markdown 标记本身可能只在原文核对窗口可查。
- **续读**。底部细线表示当前滚动位置。切换字体和布局时以可见文字为定位依据，换行后同一行可能略有偏移。重新启动时恢复上次的文档、阅读布局和该文档最后查看的正文或来源。普通退出会刷新进度，强制结束进程可能丢失最后一次滚动。文档修改或资料失效后，旧进度不再使用。
- **本机数据**。旧库及清单版本保持不变。`desktop.json` 兼容旧设置，新增可选字段 `lastFocus`。独立文件 `reading.json` 最多保留最近 256 篇的记录。每条按库与文档 UUID 区分，保存文档修改时间、来源 UUID 与正文排版后的 UTF-16 偏移，不含正文、路径和搜索词。停止滚动约 450 毫秒后写盘，损坏时保留原文件、本次会话只在内存记录。挂载只读库也可续读，分享文件夹不包含这些记录。

[阅读页面](Sources/PaperIsle/ReadingPage.swift)负责生成标题、原文定位和搜索范围，[阅读视图](Sources/PaperIsle/ReadingText.swift)使用原生 NSTextView 支持跨段复制与临时高亮，[进度文件](Sources/PaperIsle/ReadingHistory.swift)独立于共享库。相比逐段视图，连续排版便于选择文本和精确定位，首次打开或重排长文需要更多计算。阅读器展示提取的文字，系统快速查看可打开原件。0.9.3 起可[识别扫描件](Documentation/Recognition.md)，Markdown 仅支持常用子集。

## 使用

将纸屿.app 放进系统「应用程序」目录后打开。DMG 内包含应用和“应用程序”快捷方式。本地构建的版本位于 `dist/`，已发布的版本见 [GitHub Releases](https://github.com/geyihan/PaperIsle/releases)。当前构建设定最低 macOS 14，采用本机临时签名，未经 Apple 公证。另一台 Mac 可能阻止启动。构建脚本不会安装应用，也不会上传文件。

首次打开时若提示无法验证开发者，先核对下载来源和对应版本的 SHA-256。确认无误后可按 [Apple 的说明](https://support.apple.com/zh-cn/102445) 在「系统设置 → 隐私与安全性」中点「仍要打开」。[发行说明](https://github.com/geyihan/PaperIsle/releases/latest)末尾也提供了仅针对纸屿的终端命令。若系统提示应用已损坏或含有恶意软件，请勿继续。

左栏选择知识库、文件夹、标签或收藏。目录视图展示文件夹和文档表格，阅读视图保留正文与出处。首次启动内置三个文件夹、六篇只读示例，可在设置中隐藏。个人库“我的笔记”独立保存。

| 操作 | 输入与结果 |
| --- | --- |
| ⌘N 新建，⌘E 编辑，⌘S 保存 | 在主窗口的笔记标签中输入标题，回车进入即时排版的 Markdown 正文。正文留空时至少需要一份资料。保存后继续编辑，⌘W 关闭当前标签 |
| ⌘O 导入或拖入文件 | 单份进入编辑器，多份进入导入预览。每批最多 200 份，合成单篇时最多 12 份。支持 UTF-8 文本、Markdown、PDF（含扫描件）、图片及 DOCX、XLSX、PPTX。保留原件副本，原文件位置和内容不变 |
| ⌘K 搜索 | 在当前范围内按标题、标签、属性名与值、正文、来源文件名、提取的原文及本机识别文字查找，最多 120 字。跨库结果为挂载文档标明文件夹名，进入单库后隐藏重复标记 |
| 点击原文摘录 | 文本按原行号、PDF 按页码打开原文定位。专题概览在未写正文时展示各份来源前 3 条摘录，每条最多 220 字。点击文件名可阅读全文 |
| ⇧⌘T 重新打开关闭的标签 | 按关闭的逆序找回本次运行内最近关闭的 12 篇笔记。拖动标签标题或用右键菜单调整顺序 |
| [启动时恢复笔记标签](Documentation/MarkdownEditor.md#重新打开上次的笔记) | 正常退出后默认恢复最多 64 篇笔记，正文一致时恢复编辑位置和视图。只读、原文冲突及草稿缺失时跳过，撤销历史不跨重启保留 |
| Control + Tab 切换笔记 | 加 Shift 反向切换。⌘0 返回知识库。写作时 ⇧⌘F 开关专注，⌥⌘T 开关标题大纲 |
| ⇧⌘F 专注阅读 | 隐藏知识库侧栏和文档列表，保留标题、正文、摘录。⌘↑ 和 ⌘↓ 切换篇目，Aa 切换字体和字号。专注阅读与三栏浏览各自记住字体偏好 |
| 移除与恢复 | 移除前生成本机副本。“文件 → 回收站…”可还原到已连接、可编辑的原库。移除挂载会撤回该库的 MCP 授权并断开本机连接，磁盘文件保留 |

## 部门分享

### 固定目录，后续持续更新

例如只发布“交接资料 / 存档”，接收者看到“存档”和该目录的全部下级。仍在编辑的“内部讨论”放在分支外。文档移出“存档”后，在下一次确认更新时才从共享库移除。共享范围内的完整原件、链接文字、文件名、属性和目录简介可能含内部信息。移除不能撤回同事另存的副本。发布者预览统计包括目录与库名，接收者的未读数只统计文档，两者可能不同。

“知识库 → 管理发布…”可定位共享文件夹、复制路径或解除本机关联。每个来源范围只能绑定一个目标，整库和子文件夹可分别绑定。解除关联不会删除共享文件，也不会自动撤销同事的读取权限。再次发布需另选空目录。原文件夹删除时保留关联，不会改发整库。原库和共享库可在发布者本机同时打开，已关联的目标仅供只读挂载。

### 一次性副本，按次交付

1. 发布者从“分享 → 分享文件夹副本…”或勾选多篇后的“分享选集…”进入确认窗口，核对文档数、所在目录和原件数后选择保存位置。选集使用新库 ID，能与原库并存。整库副本保留库 ID，同一客户端不能重复挂载。
2. 导出的完整文件夹包含 `paperisle.json` 清单、`Wiki/` Markdown 文档和 `Sources/` 原件。**所选文档引用的原件整份带出，含未摘录页面、原文件名和元数据。“分享结果”和普通选集会保留上级目录名及简介、维护人。“分享文件夹”排除上级目录记录。两者都保留导出范围内的标签、属性、链接文字和绑定目标 ID。** 文件夹没有加密或自动脱敏。个人收藏、文档置顶、已存搜索、访问记录、阅读设置、私人摘录与恢复副本留在本机。纸屿只在磁盘生成文件夹，不会代发给同事。
3. 接收者通过“知识库 → ＋ → 挂载已有文件夹…”或 ⇧⌘O 选择清单所在目录，默认只读。没有纸屿时也可在 `Wiki/` 查看文档并在 `Sources/` 找到原件。⌘R 重新读取各个已连接的库。导出是当次快照，原库后续编辑不会自动传入选集。

适合一人整理、多人阅读。只读设置约束应用内操作，文件权限由系统管理。共享磁盘上的并发写入、网盘冲突合并和实时协作不在首版范围。外部改写受校验的 Markdown 或原件可能导致整个库无法加载。外部编辑应在独立副本上进行，恢复需使用相互匹配的清单和文件。详见[存储、输入限制与恢复](Documentation/Storage.md)。

## 结构与取舍

- `Sources/PaperIsle` 使用 SwiftUI 处理阅读、编辑和选择，AppKit 处理原生文件面板、退出保护和访达定位。分栏与专注阅读共享文档选择。使用系统字体和组件，当前仅支持 Mac。
- `Sources/IsleMCP` 编译为独立的 `Contents/Helpers/paperisle-mcp`。各客户端用 stdio 按需启动它，授权记录 `mcp-access.json` 留在应用数据目录。每次读取均独立核验授权、库身份和原始内容。主应用关闭后可用，大库重复读取会增加校验开销。
- `Sources/IsleCore` 处理解析、去重、校验、原子提交、导出和还原。清单最后提交，批量输入失败不发布半成品。原件与生成文件按摘要校验，代价是打开和修改大库时需要重新校验。存储操作在系统日志 `local.paperisle.mac` 中按操作编号关联开始、完成和失败。
- `Catalogue.sqlite` 是本机可重建的 SQLite 全文索引。三字及以上通过 FTS5 缩小范围，短词扫描，再核对原始字段。索引锁冲突或不可用时回退至内存检索。可移植的数据仍保存在原库，便于文件夹交付，启动时仍需读取和校验。索引包含只读资料的明文，文件权限为 0600，导出不携带索引。当前不支持语义召回。机器识别结果独立存入 `OCRCache/`，检索时在内存中补充匹配。单份文本限 2 MiB，单份 PDF 限 24 MiB 和 300 页。
- 默认数据目录是 `~/Library/Application Support/PaperIsle/`。`Library/` 为个人库，`drafts.json` 保存最多 64 条本机草稿，合计上限 16 MiB。`publications.json` 独立保存本机发布关联，`desktop.json` 记录挂载、订阅基准、收藏、智能文件夹、快捷方式、已存搜索、最近访问、文档置顶、阅读偏好、上次打开的目录范围和排序方式，`reading.json` 记录续读位置，`clippings.json` 记录个人摘录和批注，`Recovery/` 保存移除副本。绝对路径环境变量 `PAPERISLE_HOME` 可切换到独立测试目录。容量和解析规则集中在 [Config.swift](Sources/IsleCore/Config.swift)，桌面配置在 [Design.swift](Sources/PaperIsle/Design.swift)。
- [多文档专题](Documentation/Topic.md)每篇最多摘录 3 条，确认后一次生成。请求不单独附加库名、标题、路径或文件名，原句与整理重点仍可能包含敏感信息。导出的专题会列出原文信息。
- 单篇文档中可选的“预览 Codex 整理内容”调用单独安装的 Codex CLI。只有“确认发送并生成”会发起请求，可能联网并使用账户额度。可用 `PAPERISLE_CODEX` 指定可执行文件。有可提取文字的原件时输入为指令、来源名称、定位和摘录，纯笔记或只有无文字附件时取正文前 3 个非空行。返回摘要与引用序号通过格式和范围校验后进入草稿，用户选择“追加并保存”才改写正文。引用序号有效不能保证事实准确。CLI 缺失、超时、取消或输出无效时保留本地文档。

## 构建与验收记录

2026-12-16 在 Apple Silicon、macOS 27.3、Swift 6.4.2 和 Command Line Tools 环境验证。SwiftPM 采用 Swift 5 语言模式，无需下载外部 Swift 包。以下命令均在仓库根目录执行。

| 步骤 | 作用与本次结果 |
| --- | --- |
| `Scripts/test.sh` | 215 组 1570 项通过。本版新增 13 项，覆盖图片预览、来源匹配、授权变更、越权拒绝和回传校验。0.59.0 新增 10 项，覆盖图标与颜色、明暗对比、本机外观验证和跨库隔离。0.58.0 新增 17 项，覆盖代码块配对、相邻围栏、退出、退格、强制换行、撤销重做及输入法保护。0.57.0 新增 22 项，覆盖分层存储、图片去向与确认、跨目录导入、备份恢复、外部修改和中断回滚。0.56.0 新增 19 项，覆盖列表原地输入、任务层级、按键处理、冲突与外部写回。0.55.0 新增 47 项，覆盖任务树、已有库校验、图片粘贴与草稿、目录导入导出和代码排版。0.54.0 新增 46 项，覆盖参考栏读写隔离、展开区批选、标签固定和保护、链接匹配、历史与首页设置。0.53.0 新增 16 项，覆盖后台选项、首访记录、标签顺序与恢复、预览目录权限和失效位置。0.52.0 新增 22 项，覆盖父子目录与跨库隔离、过期预览、直属文章排序及滚动位置恢复。0.51.1 新增 12 项，覆盖跨库命令、草稿改库、同名目录与失效位置。0.51.0 新增 24 项，覆盖逐层浏览、偏好恢复和只读标签。0.50.1 新增 20 项，覆盖整理时的多篇编辑、已关闭草稿、草稿箱不可读、冲突和保留旧稿后的重试。0.50.0 的 27 项覆盖多篇笔记重启恢复、长文定位、重排、最近关闭和草稿复查。0.49.0 的 25 项覆盖多标签状态、连续保存、草稿排队和锁冲突、标题大纲、划词工具及表格保护。0.48.0 的 29 项覆盖表格识别、单格写回、所有行列组合、点击与阅读定位。0.47.0 的 26 项覆盖即时排版、光标、任务、续写、输入法组合、撤销与 4 万字长文。0.46.0 的 27 项覆盖七日负荷、风险归因、日期切换、范围、分组、原任务核验和首次保存监听。0.45.0 的 18 项覆盖客户范围、待办排序、交付时间、同名项目、文档关联和过期保护。0.44.0 的 14 项覆盖合并客户、成果精选、搜索、输出范围与存档变化。0.43.0 的 19 项覆盖跨周排期、截止日、实时报告、甘特图操作与跨时段预览。0.42.0 的 20 项覆盖工作范围、目录排除、预览与报告输出。0.41.0 的 11 项覆盖跨期索引、同名识别、恢复范围、撤销和过期保护。0.40.1 的 11 项覆盖甘特图项目隐藏、恢复、进度与筛选联动。0.40.0 的 13 项覆盖清理范围、保护条件、并发写入、撤销和再次同步。0.39.1 的 7 项覆盖失联隐藏、分类筛选、同步失败与恢复。0.39.0 的 16 项覆盖实际完成周报、客户分组、写作素材和输出检查。0.38.0 的 13 项覆盖日报取数、周报八种勾选组合、日历范围、授权、素材上限和写作稿输出。0.37.0 的 16 项覆盖扩展开关与旧设置、能力判断、选区与草稿、报告核对、周复盘写回和后台同步隔离。0.36.0 的 14 项覆盖客户来源筛选、目录变动、项目进度、文档归并和混合报告输出确认。0.35.0 的 17 项覆盖甘特图拖动、截止拦截、改期保存、层级保护、外部写回和回读冲突。0.31.2 的 10 项覆盖完整标签目录、多级计划继承、改期与重启、项目和今日任务筛选、写回保护。此前 12 项覆盖项目显示、同名路径、旧设置、未排期子任务、多选与报告、失联副本和一万项同名阶段。此前 11 项覆盖文档主题、对比度、设置兼容性、链接和高亮、换行、选区、撤销及输入法标记。此前 17 项覆盖多级子任务、日期与筛选、取消项、刷新、折叠、统计和报告。此前 26 项覆盖专题输入与引用、局部读盘、取消、重试、过期拦截和独立输出。此前 19 项覆盖 MCP 文件夹授权。此前 27 项覆盖实际完成日报、跨日和未排期任务、筛选、日期边界、待办调整、输出隐私、存档冲突和 1 万项任务。此前 22 项覆盖双向关联、跨库同名、重复任务历史、并发、离线重载和选区保护。此前 2 项覆盖示例列表阅读顺序和普通库隔离。此前 13 项覆盖今日任务的日期边界、分组、项目与标签筛选、重复实例、旧版兼容、预填、异常输入与 1 万项任务。此前 21 项覆盖同步变更、失联恢复、同秒提交、异常输入、取消核对、进程互斥和缓存解锁。此前 18 项覆盖重复实例跟进、写入核对、筛选范围、长改期历史和回收恢复。此前 12 项覆盖整周取消、原任务恢复、项目与筛选计数、历史快照、报表和临时工作。此前 18 项验证重复周期和日期、读取与旧版兼容、创建与移除、复杂规则保护、上下级冲突、回执和重新打开后的恢复。此前 17 项覆盖父任务层级、有效完成时间、重复实例标识、回执及下一次任务核对、旧目录兼容、继承状态、历史保护和排期保存。此前 11 项覆盖直接完成和重开、保护任务组和本机排期、过期副本、重复点击、读写互斥、回执丢失、回读失败和重新打开后的恢复。此前 14 项验证后台授权迁移、计时器触发、休眠补读、单次读取、编辑和写回保护、失败与取消、终止及本机版本核对。此前 29 项验证完整标签目录、精确时间、异常标题、收件箱、选择器、子任务、写入与回读冲突。此前 25 项验证扩展开关、定时读取、目录层级、存档升级、项目统计和文档关联。此前 13 项验证跟进匹配、搜索、草稿保护、进度更新和撤销。此前 17 项验证周报、复盘检索与存档版本保护。此前 25 项验证快照、排期、历史汇总、草稿恢复和冲突保护。此前 12 项验证计划报告、文件保护和笔记一致性。MCP 连接测试已改为验证标准路径、打包信息与多客户端格式。此前 2 项验证导航蓝色和任务完成标记的区分。此前 11 项覆盖界面偏好迁移和异常输入、颜色、选区、视口还原、章节跳转、侧栏和知识库首页。此前 41 项覆盖计划中心的读取、权限、归档、合并、筛选、日历、改期、原文定位和表单验证。此前 21 项验证任务脚本适配器、创建流程、选区、回链、私有归档、异常回执和恢复。另有 2 项校验侧栏图标、选中状态和动态计数的布局。另有 9 项覆盖外观兼容、材质优先级、文字对比度、排版和查找高亮。42 项覆盖 MCP 授权、协议队列、检索和原文、多客户端配置、设置与两种握手探针。另有 42 项覆盖识别引擎、记录与缓存、扫描 PDF、摘要、检索、重试和取消。原有 37 项备份测试，覆盖损坏、过期、空间边界、目录替换、无原库恢复、差异计算与原件。包含双链预览、选择来源和目标、标签复用、深层引用和循环、过期预览、草稿冲突、原文和历史恢复验证。覆盖旧库兼容、目录深度与宽度、排序、同名与循环、整树回收、四种导出、属性与引用、阅读和摘录、导入、摘要、全文索引、订阅及设置持久化。测试使用隔离目录 |
| `Scripts/package.sh debug` | 生成 `.build/纸屿-debug.app` 用于检查界面，调试包不覆盖发布版。早期版本已在独立 `PAPERISLE_HOME` 中实测新建中文笔记、保存、搜索、收藏、导入 `Examples/访谈摘记.md`、摘录定位、取消摘要、重启、两篇选一导出、重新挂载、移除和恢复 |
| `Scripts/package.sh release` | 优化构建，生成图标和六篇示例，校验示例后打包、临时签名并生成 `dist/` 下的应用及 DMG。0.3 起应用放在按版本命名的子目录中，旧版保持不变。0.2 版在独立目录运行与发布版逐字节一致的应用副本，载入旧版测试库与 16 节 Markdown。⌘K 从专注阅读切回列表并聚焦。⌘F 找到 3 处“蓝色山茶”，⌘G 依次定位原文第 37、119、233 行。点击第 233 行核对原句。目录跳至第四节，退出再启动仍为专注阅读、第 51 行、进度 24% |
| 0.3.0 桌面验收 | 在独立测试目录加载旧版个人库和只读选集，选取原文第 3、15 行，验证按批注搜索、过滤、转笔记、重启及编辑。发布版从只读选集摘录后转为笔记，确认默认不含私人批注且可点击出处回到选集。重启后有三条记录，跨库定位到长文第 15 行。只读选集全目录 SHA-256 验证前后均为 `c9152be5de3aa71e079de7792037a533778362375e23ebf1aa5feaa3bbca72c3`。独立文件写入由自动化测试覆盖 |
| 0.4.0 桌面验收 | 在独立测试库中导入 5 个文件，预览忽略 1 个不支持格式，提交跳过 1 个同目录重复项，写入 3 篇。关闭递归仅余 1 篇。验证重名被拒绝，添加新目录，给 2 篇加标签，按标签筛选后全选并移动。导出含 2 篇的目录选集和含 3 篇的兼容副本 |
| 0.4.0 读取复核 | 界面自动化在挂载窗口超时。另用本次编译的 Workspace 在隔离环境调用实际挂载逻辑，确认两库均只读，查询原件“项目经理”返回 1 篇且分享结果只选该篇，写入被拒绝。重新创建 Workspace 后恢复 2 个挂载和上次目录下的 2 篇。分别核对两个导出清单、Markdown 与原件的 SHA-256。兼容副本使用版本 1，未在旧版应用中打开 |
| 0.5.0 桌面验收 | 调试包在 0.4 测试库副本中按原件内容“项目经理”命中 1 篇。⌘P 按“交接资料 / 存档”跳转，设置简介和维护人，移除再恢复目录和其中 2 篇，核对首页与标签。保存标签规则“验收资料”命中 2 篇。在示例图谱进入“日志断流排查手记”，从链接打开复盘并核对反向引用。三节点连线调整后通过布局单元测试 |
| 0.5.0 读写联测 | 使用本次编译的 Workspace 在独立目录挂载 0.4 的选集和兼容副本，重建工作区保留两库。按目录导出两篇文档，确认副本顶层没有原上级，能和原库同时只读挂载。向测试副本写入新文档后刷新，新增数为 1，标记已读后再刷新为 0。强制占用索引锁时自动用内存检索属性，解锁后下一次检索恢复索引 |
| 0.5.0 发布版首次启动 | 在临时目录中打开 0.4 清单版本 2 的测试库副本。索引包含 2 个库、9 篇文档、7 个目录及 9 条全文记录，原件关键词“项目经理”命中 1 篇，SQLite 快速完整性检查通过。旧库全部文件按相对路径与内容计算的 SHA-256 在启动前后保持为 `87a01efbc8e767b50807954f7c13b6bd8478242ee04868c2dfee49c727495de9` |
| 0.6.0 存储验收 | [容量测试](Tests/IsleCoreTests/CapacityTests.swift)构造 501 篇文档，正文总量超过 64 MiB，清单超过 2 MiB。完成加载、编辑、重开、查询、选集导出，核对旧版导出拒绝。共享原件只计一次，最后一条引用移除后仍可从历史找回 |
| 0.6.0 资料联测 | 在独立目录批量导入 DOCX、XLSX、PPTX、PNG，分别按文中关键字和图片文件名命中。四份预览临时文件与原件逐字节一致。移除 DOCX 后恢复，验证恢复前记录也存在 |
| 0.6.0 桌面验收 | 用独立应用标识的调试副本打开五篇测试资料。访达同步检测一份新增、一份修改，确认后列表为七篇，两期周报同时保留。打开版本面板核对三份历史、正文和属性差异。在用量面板查看七份原件，点击 PNG 进入系统图片预览 |
| 0.6.0 发布版验收 | 隔离目录生成 5,000 篇合成笔记，Markdown 共 78,415,012 字节，清单 2,200,186 字节。另挂载格式 1 至 4 的四份只读测试库。首次索引含五库 5,015 篇，SQLite 快速完整性检查通过，六个短语各命中指定文档。五库文件指纹前后一致。此项验证文档数量上限，未把附件总量填满至 512 MiB |
| 0.6.1 搜索和阅读 | 用 0.5、0.6 测试库副本验证只读挂载。按“交接资料/存档”路径、实施标签和项目经理关键词找到 TXT 第 1 行。输入跨库查询后立即回车打开 DOCX 第 2 段。验证超长、非法日期与未完成查询，恢复已存条件及访问列表。重新选中、刷新与自动选中不重复记数。断开临时挂载后刷新，保留原范围且无结果，重连后恢复一条 |
| 0.6.1 发布版验收 | 沿用 0.6.0 规模测试，生成 5,000 篇并挂载格式 1 到 4 的四份只读测试库。五库合计 5,015 篇，全文记录 5,015 条。SQLite 快速检查、六个指定词和五库指纹验证均通过 |
| 0.6.2 桌面验收 | 固定临时数据目录的测试副本加载八篇文档与七份原件。同名两组、相同正文和相同原件各一组。校验通过，原件无文字分类列出一份图片。从会议纪要复制自定义模板并保存文档，重启后恢复模板、阅读位置和布局。专注模式按标题切换，验证摘要可区分两期周报 |
| 0.6.2 兼容及规模验收 | 挂载四种清单格式测试库，发布版五库索引 5,015 条。独立联测对其中 5,000 篇运行健康、重复和文件校验，确认同一组有 4,999 篇正文一致。五库指纹前后一致。只读库套用模板生成个人库草稿，保存后识别未绑定链接，分享选集不包含模板文件 |
| 0.7.0 发布与接收 | 临时整库发布 7 篇和 7 份原件，文件夹发布 2 篇和 2 份原件。校验原库编辑不会自动传出，手动更新保持目标 ID，旧列表确认被拒绝。3 条变化中确认 1 条，重开后保留 2 条。只改目标清单空白也被拒绝。解除关联后共享目录仍能读取 |
| 0.7.0 桌面验收 | 隔离测试版从“我的发布”进入已发布分支，新增“值班清单”，确认后目标为 3 篇、1 份原件。订阅中心将两条新增标记已读，刷新仍有一条移除，整库已读后侧栏计数清空。再次预览显示内容已是最新 |
| 0.7.0 规模与兼容 | 发布版启动读取 5,000 篇合成文档及清单格式 1 到 4 的四份只读库，索引共 5,015 条，六个关键词各命中一次，SQLite 快速检查通过。另在隔离测试构建下发布全部 5,000 篇，目标合计 80,700,208 字节。修改其中一篇再发布，接收端只计一次修改，确认后归零。原始五库指纹前后一致 |
| 0.8.0 草稿联测 | 在隔离目录载入旧资料，未填完的标签和属性能暂存。连续输入 80 次立即关闭后，重开时保留最后一次输入。校验失败保留草稿，保存成功后草稿清空，目录与原件不变，生成历史快照。合并标签后过时草稿被拦截，另存新笔记保留原稿及已保存文档 |
| 0.8.0 桌面验收 | 用独立应用标识和临时目录实测分栏预览、中文查找、两处批量替换、加粗、快捷键撤销与重做。退出重启后，⇧⌘D 继续草稿并用 ⌘S 保存。测试库中合并标签涉及 3 篇，预览识别其中 2 篇已有目标标签，确认后筛选结果为 3 篇 |
| 0.8.0 兼容与检索 | 发布版使用独立临时数据目录打开 5,000 篇笔记并挂载格式 1 到 4 的四个测试库。全文索引 5,015 条，SQLite 快速检查通过，六个关键词各命中一次。五个原始库的文件指纹保持一致 |
| 0.9.0 真机操作 | 在单独应用标识和临时数据目录内验证路径及标签搜索、方向键选中目录、三行混合任务、勾选、重启后从附件精确跳回对应正文行并高亮。看板菜单更新生效，拖到空列和已有卡片的列均更新计数。自定义状态拦截末尾空格，合法输入可生成新列 |
| 0.9.0 读写联测 | 旧库副本中同名任务仅改变最后一项，围栏样例不计入。过期提交被拒绝。状态可用全文索引检索，移出已筛选结果后保留原条件并回到目录。重启核对正文、目录、标签、原件、修改时间及四份历史 |
| 0.9.0 规模 | 内存合成 5,000 篇、50,000 项任务，未完成 25,000 项，首页与未完成末页均显示 100 条。看板两列各 2,500 篇，路径、标签和关键词组合命中唯一目标。发布版另用 5,000 篇和格式 1 到 4 的四个只读库验证，索引 5,015 条，SQLite 快速检查通过，六个关键词各匹配一篇。五个库的文件指纹不变 |
| 0.9.0 发布镜像 | 构建号 11。只读挂载后校验 DMG、应用临时签名和 Info.plist，镜像内可执行文件与独立应用逐字节相同，主程序架构 arm64 |
| 0.9.1 桌面操作 | 使用独立应用标识和五篇文档的测试库。在健康检查筛选周会纪要并给两处同名链接选择“上线”目录的手册，保留分类和筛选词。孤立文档从五篇变为三篇。给另一份手册建立引用时拒绝覆盖原绑定，改用别名后孤立文档变为两篇。阅读器出现三个可点位置，双链面板验证新增循环被拒绝，改用另一来源后入链刷新并可跳回 |
| 0.9.1 读写联测 | 旧库副本中确认重定向不改变原文和修改日期，保留原件及其他绑定。反向添加沿用 CRLF。拒绝过期提交。全文索引可搜索新别名，重启后从来源历史恢复，原有两处链接与原件保持不变 |
| 0.9.1 发布验收 | 构建号 12，arm64。只读挂载验证 DMG、应用临时签名、Info.plist 和主程序二进制一致性。发布版索引 5,000 篇加四个旧库共 5,015 篇，六个探测词各命中一次，SQLite 快速检查通过，五个库的文件指纹不变 |
| 0.9.2 预览与恢复 | 隔离的 3 篇文档、4 个文件夹、3 份原件的旧库副本。一次修改、一次新增后，比较得到 1 篇变化、1 篇仅当前、2 篇相同。旧计划被拒绝。恢复后新库独立，只读挂载重启有效。备份中的原件被替换时阻止提交，原库和已恢复库仍可读取 |
| 0.9.2 中断与重试 | 生成 5,000 篇文档、78,415,012 字节正文。复制途中强制结束隔离进程，确认目标未出现且原库文件指纹未变。重试后校验、恢复并比对 5,000 篇文档通过。空间不足使用模拟边界，未实际填满磁盘 |
| 0.9.2 界面 | 锁屏期间运行 SwiftUI 离屏渲染。核对创建、选择备份、浅色与深色差异预览、无效目录共五种状态，面板 762 × 526 点。未实际点击系统文件选择器、快捷键或访达按钮 |
| 0.9.2 发布验收 | 构建号 13，arm64。发布版在隔离目录加载 5,000 篇和四个旧库共 5,015 篇，六个检索词各命中一次，SQLite 快速检查通过，五个库文件指纹不变。只读挂载镜像并核对 Info.plist、应用签名与主程序 |
| 0.9.3 本机识别 | 真实 Vision 处理 4 条引用、3 份不同原件，识别出 3 页。识别前 ORBIT 零命中，识别后英文 ORBIT 和中文“知识管理”各 4 篇。组合 PDF 类型与标签命中 2 篇，排除词过滤后图片零命中，混合 PDF 定位第 3 页。重启复用，清空后零命中，原清单不变 |
| 0.9.3 容量与界面 | 合成同一原件的 5,000 条引用，调度一次，5,000 个结果分别返回自己的来源标识。另测 512 份缓存的跨实例读写和清理。锁屏期间在 822 × 524 点和 404 × 524 点离屏渲染，核对待处理、已识别、单件、原页对照及窄窗。未实际按键或点击 |
| 0.9.3 发布验收 | 构建号 14，arm64。隔离目录加载 5,000 篇与四个旧库共 5,015 篇，六个检索词各命中一次。另用格式 5 的原库和只读恢复库共 14 篇验证，原始文字 NATIVE 命中 2 篇，扫描文字 ORBIT 未写入 SQLite，启动未自动识别。两组 SQLite 快速检查通过，全部库指纹保持不变 |
| 0.10.0 MCP 协议 | 对只读挂载镜像内的服务运行 [93 帧联测](Scripts/test_mcp.py)。校验双协议、6 个工具、异常输入、格式 5 扫描件、子树与翻页、修订和身份变化、权限撤回及源文件指纹 |
| 0.10.0 Codex | [Codex CLI 0.177.1 联测](Scripts/test_codex_mcp.py)使用临时 `CODEX_HOME`、`PAPERISLE_HOME` 和示例副本。实际发现并调用六个工具，按“14:36”检索并对应来源位置，撤回后同一会话零命中。未使用模型和日常配置 |
| 0.10.0 授权与界面 | 应用内服务检测通过。命令和 TOML 分别加载到隔离的 Codex 配置目录，读回结果一致。业务联测覆盖只读授权、重启、移除挂载、离线撤回和全部清除。698 × 518 点浅色、深色离屏渲染通过，未逐项人工点击 |
| 0.10.0 容量与发布 | 构建号 15。旧格式五库 5,015 篇、六个检索词各命中一次，SQLite 快速检查通过。5,000 篇授权库取消请求后搜索命中最后一篇，末页返回两篇。读取途中撤权不返回文档，五个库指纹不变。独立复核 arm64 主程序与 MCP 服务的签名、Info.plist 和镜像内外程序字节 |
| 0.10.1 配置与界面 | 18 个接入项共 26 份输出。校验 6 条终端命令、17 份 JSON、1 个服务项、1 份 TOML 及 1 份手填清单。主程序测试壳与发布版服务通过双握手、授权重启、离线撤回和移除挂载验证。776 × 536 点浅色与深色离屏渲染，未逐项人工点击 |
| 0.10.1 客户端 | [CLI 验证](Scripts/test_other_cli_mcp.py)中 Claude Code、Gemini CLI 和 OpenCode 报告已连接，GitHub Copilot CLI 回读六个工具名单。[VS Code](Scripts/test_vscode_mcp.py)通过隔离注册与回读，独立程序按其配置重放 93 帧。其余预设按配置结构验证 |
| 0.10.1 工具与协议 | [Codex](Scripts/test_codex_mcp.py)、[Python 与 TypeScript SDK](Scripts/test_mcp_clients.py)实际调用六个工具，验证来源定位和原会话撤权。两份 SDK 各通过两种协议。服务在只读镜像内通过 93 帧测试 |
| 0.10.1 容量与发布 | 构建号 16。旧格式五库 5,015 篇建索引和六个词检索通过，5,000 篇授权库测试取消、末页和读取中撤权，五库指纹保持不变。镜像内外应用、服务和版本信息一致，主程序及服务均为签名通过的 arm64 二进制 |
| 0.10.2 雾青玻璃 | 36 组纯色背景与前景实测，最低对比度 4.92∶1。两种外观的正文约 13.27∶1 与 12.89∶1。9 份原生离屏渲染，核对专注、三栏、设置、目录、查找和最小窗口，覆盖关闭玻璃与重启后偏好恢复。未在旧系统实机逐项操作 |
| 0.10.2 发布 | 构建号 17。只读挂载、版本、签名、镜像内外二进制、93 帧 MCP 测试、Codex 六工具实测通过。服务程序与 0.10.1 逐字节一致。5 库 5,015 篇检索、取消、末页及读取中撤权复核通过，源文件指纹不变 |
| 0.10.3 侧栏 | 构建号 18。检查 10 种图标的固有尺寸和 16 种选中与计数组合。使用隔离示例在 1120 × 716 与 878 × 566 点窗口渲染。两倍图中 8 行文字中心间距均为 66 像素，深色文字左缘一致，浅色字形墨迹左缘最大相差 1 像素 |
| 0.11.0 任务与界面 | 构建号 19。新增 21 项测试。系统脚本解释器运行模拟对象，验证任务创建、状态与异常，未连接真实 OmniFocus。7 份原生离屏图覆盖深浅创建、关联、高亮、最小三栏及目录。冷启动与运行中回链定位准确。取消关联后仅打开文档，知识库清单、个人摘录与 MCP 授权未变化 |
| 0.11.0 发布 | 应用、服务签名与镜像内外文件一致性通过。MCP 程序与 0.10.3 逐字节相同。93 帧联测、Codex 六工具调用和在线撤权通过。五库 5,015 篇成功建索引，六个词各命中一次，取消后检索、末页及读取中撤权通过，五库指纹不变 |
| 0.12.0 计划中心 | 构建号 20。系统解释器使用模拟任务验证读取、空库、授权失败、上限与响应异常。12 个原生视图覆盖深浅色、最小窗口、单日复盘和标签设置。重启恢复任务与分组，选区和 Markdown 待办能回到原文。未访问个人 OmniFocus 数据库 |
| 0.12.0 发布 | 镜像和签名复核通过，MCP 可执行文件与 0.11.0 逐字节相同。93 帧联测和隔离 Codex 六工具调用成功。五库 5,015 篇完成索引，6 个关键词各命中一次。取消后检索、末页及读取时撤权均通过，五库指纹不变 |
| 0.13.0 全局界面 | 构建号 21。32 份原生离屏渲染覆盖雾青与简白、明暗、空库、最小窗口、编辑器、计划中心和应用内面板。同一窗口内切换风格及收放目录，选区未变，切回后视口恢复。重新启动后保留风格、收藏、分组与任务，Markdown 待办和原文选区回跳通过 |
| 0.13.0 发布 | 镜像、主程序与内置服务签名验证通过。服务与 0.12.0 逐字节一致，93 帧协议检查和隔离 Codex 的六工具联测通过。5 库共 5,015 篇完成索引，6 个测试词各命中 1 次。取消后检索、末页、读取中撤权和清空授权均符合预期，5 库内容指纹保持不变 |
| 0.13.1 简白配色 | 构建号 22。9 个示例库场景验证深浅色、知识库、目录、文件夹和最近访问，另有 32 份跨页面渲染和 2 份设置局部渲染。雾青深浅色首页与 0.13.0 基准一致。主程序和内置服务签名通过，MCP 程序与 0.13.0 逐字节一致。93 帧联测、隔离 Codex 六工具调用及撤权检查通过，5 库 5,015 篇文档建索引后原库内容未变 |
| 0.13.2 MCP 配置分享 | 构建号 23。18 个入口共 26 份配置通过隔离验证，12 份原生界面渲染完成。两处测试应用生成相同的分享 JSON。模拟接收方和只读挂载镜像内均通过 93 帧协议测试。Codex 六工具、实时撤权与 5 库 5,015 篇索引验证通过 |
| 0.14.0 计划报告与标准路径 | 构建号 24。测试周报计划内 16/20，临时完成 1 项，完成率 80%。核对 8 个原生界面、转为笔记时的标题和正文、18 个入口的 26 份 MCP 配置。模拟安装与镜像服务分别通过 93 帧协议检查，隔离 Codex 六工具和撤权通过。5 库共 5,015 篇索引与查询验证通过 |
| 0.15.0 周复盘与下周排期 | 构建号 25。原生窗口批量调整 4 项，关闭再打开后快照仍为 16/20。独立写入后保留草稿，文件占用解除后直接重试成功。7 个原生渲染场景、5 库共 5,015 篇文档、模拟安装、镜像、隔离 Codex 读取和撤权验证通过 |
| 0.16.0 复盘检索与周报 | 构建号 26。11 个原生渲染场景，核对按日期切换历史周、两类报告转为个人笔记、外部副本清除后的旧报告保护。模拟安装、镜像、隔离 Codex 与五库 5,015 篇文档验证通过 |
| 0.17.0 复盘跟进 | 构建号 27。14 个原生渲染场景，验证跨年周、任务改名、跨周改期、返回复盘保留草稿、排行跳转、状态撤销和冲突保护。周报转笔记、模拟安装、镜像、隔离 Codex 和五库 5,015 篇文档验证通过 |
| 0.18.0 OmniFocus 扩展 | 构建号 28。隔离窗口切换扩展、检查开关持久化、文件夹汇总、按实际日期查完成记录和手动关联文档。独立测试覆盖模拟脚本、10,000 条任务及 32 层嵌套。镜像、模拟安装、隔离 Codex 本地 MCP 和五库兼容性通过 |
| 0.19.0 OmniFocus 写回 | 构建号 29。使用 Mac 版 OmniFocus 4.10.2 临时项目验证父子任务创建、改名、添加和移除标签、设置与清除日期、完成、重开、移出和移回父任务。外部改名后，旧稿被拒绝，刷新保留外部名称和父子关系。清理测试记录后复查。界面使用隔离示例，不包含个人数据。镜像、模拟安装、隔离 Codex 和 5 库 5,015 篇文档复测通过 |
| 0.20.0 后台自动同步 | 构建号 30。隔离目录实测后台启动，未打开计划中心也读到真实 OmniFocus 数据。独立窗口模拟任务数据，取消确认时无请求，确认后定时生效。关闭最后一个窗口后触发一次到期读取并重新打开窗口，退出和撤销授权阻断后续读取 |
| 0.21.0 直接勾选 | 构建号 31。原生窗口在隔离数据下实点项目子任务、周历和收件箱，核对每次点击只写一次、今日完成、重新打开和标题进入详情。真实 OmniFocus 独立临时项目验证子任务完成及重开、回读、本机落盘和层级，清理后核对测试项目及两条任务均已移除 |
| 0.22.0 父任务与重复任务 | 构建号 32。真实 OmniFocus 验证普通父项的完成与重开、独立完成时间、单次重复、重复父子任务的历史和下次任务。临时项目及其测试记录清理后复查为零。隔离原生窗口使用模拟数据实点圆圈，核对请求次数和今日完成 |
| 0.23.0 重复规则 | 构建号 33。隔离窗口实点周期、星期、时间基准、应用、取消与移除。真实 OmniFocus 临时项目验证隔周多日、完成后 3 天、移除规则、工作日子任务及本次完成和下一次待办。清理后复查临时项目和任务均为零 |
| 0.24.0 取消任务 | 构建号 34。只读核对两周已放弃任务的隐藏、复盘与统计。隔离原生窗口验证取消项显示、隐藏、项目筛选、复盘和窄窗口布局，计划文件与知识库内容保持不变 |
| 0.24.1 修复 | 构建号 35。隔离重放六个故障，三进程重启保护、两轮全量回归、只读镜像、模拟接收端和 Codex CLI 通过 |
| 0.25.0 同步详情 | 构建号 36。模拟任务验证两处入口、类型筛选、旧名查找、失联恢复、长列表定位及失败重试。三进程验证写入互斥与异常退出恢复。只读镜像、接收端、Codex 本机 MCP 和 5 库 5,015 篇检索验证通过 |
| 0.26.0 今日任务 | 构建号 37。实机只读核对任务分组及去重。隔离窗口模拟勾选、重开、到期换组、筛选、新建预填与定位。三进程验证同步互斥与恢复。只读镜像、接收端、Codex 本机 MCP 和 5 库 5,015 篇检索验证通过 |
| 0.26.1 示例知识库 | 构建号 38。六篇教程逐篇打开、返回，个人库与同名挂载库保持原样。只读镜像内 18 个文件未检出受检客户名、历史示例或构建机路径。安装模拟、MCP 与五库检索通过 |
| 0.27.0 任务与知识库双向关联 | 构建号 39。隔离原生窗口验证两端关联、解除、计划详情与选区往返。关联前后知识库和计划文件不变。使用合成任务与示例文档 |
| 0.28.0 工作日报 | 构建号 40。原生窗口用隔离数据核对跨日、组合筛选、手写总结、调整下一工作日待办、隐藏附加资料与转笔记。浅色及深色小窗通过。未读写真实 OmniFocus 数据库 |
| 0.29.0 MCP 文件夹授权 | 构建号 41。120 组 834 项通过。隔离库中核对整库收窄、两个文件夹覆盖 12 / 19 篇、日报移入移出、混合导入与撤权。浅色、深色原生视图离屏检查通过 |
| 0.30.0 AI 多文档专题 | 构建号 42。125 组 860 项通过。使用隔离目录与离线模拟 CLI 核对发送文本、三篇文档的六条引用、原生明暗界面和新笔记回读。未验证远端模型 |
| 0.30.1 OmniFocus 子任务 | 构建号 43。127 组 877 项通过。使用隔离数据验证父任务、子任务和下一级之间的切换、折叠、未保存保护及排期独立性 |
| 0.31.0 文档主题 | 构建号 44。130 组 888 项通过。隔离窗口验证五套主题与跟随界面的切换、阅读位置、分栏编辑及设置回读 |
| 0.31.1 项目显示 | 构建号 45。132 组 900 项通过。隔离窗口验证同名项目、五种显示、子任务、窄窗口和长路径 |
| 0.31.2 完整标签与子任务排期 | 构建号 46。132 组 910 项通过。隔离窗口验证零任务标签、跟随时刻、任务详情和新建子任务 |
| 0.31.3 计划中心稳定性 | 构建号 47。132 组 912 项通过。隔离窗口验证单项目、多项目和长路径下的重复打开、辅助功能读取及子任务折叠 |
| 0.32.0 OmniFocus 文件夹筛选与客户工作视图 | 构建号 48。134 组 930 项通过。隔离窗口验证常用筛选、客户工作视图、今日任务与工作日报 |
| 0.33.0 原生甘特图与客户项目时间轴 | 构建号 49。137 组 949 项通过。隔离窗口验证日、周、月刻度、父子折叠、任务详情和客户工作视图入口 |
| 0.33.1 甘特图时间块与项目配色 | 构建号 50。138 组 954 项通过。模拟任务验证明暗外观、窄窗口、日周月刻度、切换配色、折叠及打开详情 |
| 0.33.2 甘特图项目分组修复 | 构建号 51。138 组 956 项通过。覆盖混合来源、同名不同项目、旧路径、项目选择器、配色和进度 |
| 0.34.0 统一任务创建入口与项目智能预填 | 构建号 52。140 组 979 项通过。隔离窗口验证日期加号、甘特图工具栏和项目行新建、切换保存位置及本机文档关联 |
| 0.35.0 甘特图交互式排期 | 构建号 53。142 组 996 项通过。16 个隔离界面场景覆盖日周拖动、取消、冲突、连续改期、滚动位置和模拟写回。未操作真实 OmniFocus 数据库 |
| 0.36.0 多来源客户工作视图 | 构建号 54。142 组 1010 项通过。18 组隔离回放覆盖来源切换、同名项目隔离、四处新建、文档去重和报告输出确认。未操作真实 OmniFocus 数据库 |
| 0.37.0 Apple 智能扩展 | 构建号 55。144 组 1026 项通过。28 组隔离界面回放通过。另用示例文字验证系统写作面板可以打开，未执行模型生成 |
| 0.38.0 日报和周报一键写作 | 构建号 56。145 组 1039 项通过。84 组隔离界面回放通过。四个入口均验证了系统面板弹出与准确选区，写作结果使用模拟文字 |
| 0.39.0 实际完成工作周报 | 构建号 57。148 组 1055 项通过。142 组隔离界面回放通过，其中 58 组覆盖工作周报。已验证系统面板和素材选区，写作结果使用模拟文字 |
| 0.39.1 失联副本自动隐藏 | 构建号 58。149 组 1062 项通过。163 组隔离界面回放通过，其中 21 组覆盖来源消失和恢复 |
| 0.40.0 失联副本清理 | 构建号 59。151 组 1075 项通过。211 组隔离界面回放通过，其中 48 组覆盖选择、保护、冲突、撤销和重新导入 |
| 0.40.1 甘特图项目显示 | 构建号 60。152 组 1086 项通过。57 组甘特图隔离界面回放通过，覆盖跨期隐藏、恢复、同名及过期设置 |
| 0.41.0 跨时段恢复隐藏项目 | 构建号 61。153 组 1097 项通过。96 组甘特图隔离界面回放通过，覆盖跨期清单、批量恢复、切换页签、撤销和外部修改 |
| 0.42.0 工作范围 | 构建号 62。156 组 1117 项通过。覆盖目录层级、项目排除、统计预览、工作报告和撤销失效 |
| 0.43.0 跨周排期 | 构建号 63。159 组 1136 项通过。18 个排期场景和 39 个甘特图与工作范围场景使用隔离数据完成原生界面验收 |
| 0.44.0 多客户合并周报 | 构建号 64。160 组 1150 项通过。54 个原生界面场景和 1 次独立子进程替换验收通过，覆盖同名客户、成果精选、输出确认和旧预览失效 |
| 0.45.0 客户工作台 | 构建号 65。163 组 1168 项通过。80 个隔离原生场景覆盖同名项目、混合来源、实际交付、关联文档、任务详情、报告入口和跨进程重载 |
| 0.46.0 工作负荷与延期风险 | 构建号 66。167 组 1195 项通过。78 次原生离屏验收通过，覆盖客户与日历入口、日期口径、容量调整、截止自动刷新、首次空计划和存档失效 |
| 0.47.0 知识库即时编辑 | 构建号 67。170 组 1221 项通过。112 次隔离原生验收，包含 9 次正式保存、重开和草稿清理，另测 6 组 4 万字正文。中文输入通过 AppKit 的组合输入接口模拟 |
| 0.48.0 知识库表格 | 构建号 68。173 组 1250 项通过。128 项原生离屏验收通过，含 45 次表格弹窗和 20 次保存重开。另用制表符文本覆盖 240 种行列组合，未读取系统剪贴板 |
| 0.49.0 主窗口多笔记编辑 | 构建号 69。176 组 1275 项通过。三轮原生离屏验收按场景去重后共 173 项通过，最终构建复核其中 49 项。覆盖多篇切换、连续保存、撤销、快速打开、表格和大纲。额外验证目录短暂占用、持续占用和外部改写草稿时的处理 |
| 0.50.0 恢复笔记标签 | 构建号 70。180 组 1302 项通过。52 项原生离屏场景通过，使用 111 个独立进程核对重启、后台标签、长文选区、滚动和冲突处理。连续三次启动，第二次未访问的后台长文在第三次打开时仍保留位置 |
| 0.50.1 整理知识库后继续写 | 构建号 71。183 组 1322 项通过。37 组原生离屏场景使用 107 个独立进程。覆盖快速保存、批量整理、冲突另存、草稿箱满和延长目录锁，35 组重启两次复核 |
| 0.51.0 逐层浏览文件夹 | 构建号 72。186 组 1346 项通过。60 组原生界面、4 组拖放处理使用 66 个独立进程。核对当前层计数、跨层命中路径、子目录记忆、同名跨库、只读保护和主窗口标签切换 |
| 0.51.1 跨库操作跟随当前标签 | 构建号 73。187 组 1358 项通过。15 组隔离跨库场景通过。45 个独立进程核对新建、切换、退出暂存和重启保存 |
| 0.52.0 文件夹原地展开 | 构建号 74。189 组 1380 项通过。模拟目录验收覆盖卡片、列表、窄窗、读写标签、返回和重启。四组长列表从 39 篇切换到 2 篇的场景通过 |
| 0.53.0 后台打开文章与原地新建笔记 | 构建号 75。191 组 1396 项通过。模拟知识库连续打开三篇文章，核对首次访问、重复打开、草稿与子目录保存位置 |
| 0.54.0 双文档对照写作与知识库整理 | 构建号 76。198 组 1442 项通过。模拟库原生窗口核对换边保存、批选三篇、固定项恢复、中文组字与撤销、历史往返和首页偏好 |
| 0.55.0 多级任务、打开已有知识库与 Markdown 图文写作 | 构建号 77。205 组 1489 项通过。隔离窗口核对连续新建四层任务、可写与只读打开、图片撤销和分享、浅深色代码排版 |
| 0.56.0 在任务列表中直接输入 | 构建号 78。208 组 1508 项通过。25 个隔离窗口场景通过，覆盖日、周、未排期、今日任务和项目列表，外部读写使用模拟接口 |
| 0.57.0 分层保存 Markdown 和配图 | 构建号 79。210 组 1530 项通过。6 次隔离窗口操作通过，覆盖升级、取消关闭、保留图片、上级改名和批量移动的取消与重试 |
| 0.58.0 代码块自动补齐与列表退出 | 构建号 80。211 组 1547 项通过。原生按键验证通过，覆盖 Go 输入、连续代码块、引用、长文、容量上限和有序列表退出 |
| 0.59.0 自定义知识库和文件夹图标 | 构建号 81。213 组 1557 项通过。隔离窗口验证卡片、列表、最小窗口、颜色控件回传、保存、取消和重启 |
| 0.60.0 MCP 图片预览 | 构建号 82。215 组 1570 项通过。授权面板覆盖六个离屏场景，MCP 进程通过 153 帧检查，隔离 Codex CLI 及两套 SDK 能读取图片并验证撤权 |
| 只读挂载复核 | `hdiutil verify` 校验镜像通过，`codesign --verify --deep --strict` 验证镜像内应用签名通过，`cmp` 确认可执行文件和发布版一致。应用的 `Contents/MacOS/` 只有 `PaperIsle` 一个 arm64 可执行文件 |

0.26.0 的本机验证记录位于 `.build/release260/`。两轮全量测试见 `full.log` 和 `regression.log`，真实只读核对见 `live.log`，模拟窗口见 `qa/`，进程互斥见 `process.log`。构建、镜像、接收端、Codex 本机调用和索引回归分别见 `release.log`、`disk.log`、`recipient.log`、`codex.log` 和 `scale.log`。Codex CLI 发现并调用 6 个本机工具，云端 Responses WebSocket 未连接成功，本轮未验证远端模型响应。

0.25.0 的本机验证记录位于 `.build/release250/`。一次 OCR 缓存锁异常及修复后的两轮全量测试见 `suite.log`、`regression.log`。专项和进程检查见 `lock.log`、`processfinal.log`。隔离窗口见 `uifinal.log`、`postUI.log`。打包、镜像、安装模拟、Codex CLI、索引检查分别见 `finalbuild.log`、`disk.log`、`recipient.log`、`codex.log`、`scale.log`。Codex 的 Responses WebSocket 连接报错，本地 6 个 MCP 工具的发现和调用通过，未验证云端模型响应。实现和限制见[同步详情](Documentation/Development.md#0250-同步详情)。

0.24.1 的本机验证记录位于 `.build/release241/`。全量测试见 `retry.log` 和 `final.log`，复盘、写入、重启、筛选和恢复见 `occurrence.log`、`omni-write.log`、`relaunch.log`、`audit.log`、`order.log`。镜像、接收端、Codex CLI 和索引检查见 `disk.log`、`recipient.log`、`codex.log` 和 `scale.log`。详细规则见[修复与兼容性](Documentation/Development.md#0241-复盘跟进与同步修复)。

0.24.0 的本机测试记录位于 `.build/release240/`。首次测试修正了一项空分组预期，文字识别缓存测试曾发生锁竞争，单独复测通过。两次完整回归结果见 `rerun.log` 和 `final.log`。原生窗口交互与真实 OmniFocus 的只读核对分别见 `ui.log` 和 `LiveCancelled.log`。未替换已安装的应用。

0.23.0 的本机测试记录位于 `.build/release230/`。首次回归的文字识别缓存测试遇到锁竞争，后续完整回归结果见 `test2.log`。`ui.log` 记录隔离原生窗口交互，`LiveRule.log` 和 `cleanup.log` 分别记录实机写入与清理。发布验证包含 5 个库的 5,015 篇文档、MCP 标准路径和镜像签名。未替换系统「应用程序」中的纸屿。

0.22.0 的本机测试记录位于 `.build/release220/`。`test.log` 记录全部回归，`script.log` 记录模拟脚本与模型测试，`ui.log` 记录隔离窗口点击。`LiveSeries.log` 和 `cleanup.log` 分别记录应用写回流程的实机验证与临时数据清理结果。未更换已安装的应用。

0.21.0 的本机测试记录位于 `.build/release210/`。`test.log` 记录完整回归，`tap.log` 和 `inboxTap.log` 记录原生窗口和模拟读写，`LiveCheck.log` 及 `cleanup.log` 记录实际调用应用写回流程以及清理结果。未改动已有任务和正式设置。

0.20.0 的本机测试记录位于 `.build/release200/`。`test.log` 为回归结果，`consent.log` 为设置窗口和编辑保护，`WindowProbe.log` 为关闭窗口和重新打开的隔离测试，`LiveBackground.log` 为无窗口启动时的实机只读检查。测试未修改正式设置和现有任务。

0.19.0 的本机测试记录位于 `.build/release190/`。`test.log` 为回归测试，`ui.log` 为原生窗口测试，`Live.log`、`Conflict.log` 和 `CheckRead.log` 分别记录临时任务往返、外部改名冲突与清理后只读核对。实机写入由本机自动化适配器执行，未更换已安装的应用或修改个人插件设置。

0.17.0 本机记录位于 `.build/release170/`。`test.log` 记录完整测试。`render.log`、`route.log`、`guard.log`、`rank.log` 覆盖原生界面、复盘往返、排期与外部状态保护、改期排行。`archive.log`、`calendar.log`、`stale.log` 覆盖两类报告和过期保护。`release.log`、`disk.log`、`recipient.log`、`codex.log`、`scale.log` 分别记录构建、镜像、模拟安装、隔离客户端和大库验证。链接器提示命令行工具的两个搜索目录缺失，发布构建与镜像内程序验证均通过。

0.16.0 记录位于 `.build/release160/`。`test.log` 对应完整测试。`render.log`、`archive.log`、`calendar.log`、`stale.log` 分别覆盖原生界面、历史检索与周报转笔记、日历报告和过期保护。`release.log`、`disk.log`、`recipient.log`、`codex.log`、`scale.log` 对应构建、镜像、模拟安装、隔离客户端和大库测试。原有的 SwiftPM 参数弃用与链接器查找路径警告仍在。

0.15.0 记录位于 `.build/release150/`。`test.log` 对应 91 组 556 项测试，`render.log`、`route.log`、`retry.log` 分别覆盖原生渲染、多选排期和占用后重试。`release.log`、`disk.log`、`recipient.log`、`codex.log`、`scale.log` 分别记录构建、镜像、模拟安装、客户端和大库测试。SwiftPM 的原生构建参数弃用提示和链接器的搜索路径警告仍在，发布版启动及签名检查通过。

0.14.0 记录位于 `.build/release140/`。`test.log` 记录完整测试。`render.log` 和 `route.log` 对应隔离渲染和转为笔记流程。`release.log`、`disk.log`、`recipient.log`、`codex.log`、`scale.log` 对应构建、镜像校验、模拟安装、隔离 Codex 和大库验收。SwiftPM 和链接器的既有提示仍在，签名及启动校验通过。

0.13.2 记录位于 `.build/mcp132/`。`parallel-first.log` 记录一次并行 OCR 缓存锁冲突，`ocr.log` 和 `test.log` 分别记录 8 项专项复测和 519 项完整回归通过。`render.log`、`bundle.log` 和 `recipient.log` 分别记录原生渲染与输出校验、两处应用位置和模拟接收方验收。`release.log`、`disk.log`、`codex.log` 和 `scale.log` 对应构建、镜像校验、隔离 Codex 与大库验收。SwiftPM 提示 native 构建选项将弃用，链接器提示命令行工具中两个搜索目录不存在。构建与签名验证完成，发布应用已启动并通过索引检查。

0.10.3 记录位于 `.build/sidebar103/`。`test.log`、`render.log`、`alignment.log`、`release.log` 和 `disk.log` 分别记录回归测试、原生窗口渲染、文字位置测量、发布构建和安装镜像校验。

0.10.2 记录位于 `.build/mist102/`。`test.log`、`test.stderr` 记录全套测试，`render.log` 记录窗口尺寸与重启检查，`release.log`、`disk.log`、`codex.log`、`scale.log` 分别记录打包、镜像、客户端及容量验证。

0.10.1 的记录位于 `.build/mcp101/`。`test.log` 与 `test.stderr` 记录最后一轮全套验收，`release.log` 和 `disk.log` 记录发布与镜像复核，`generated.log`、`generated-env.log` 和 `verify-bundle.log` 记录默认配置、自定义目录与特殊路径核验、界面集成，`cli.log`、`copilot.log`、`vscode.log`、`codex.log`、`sdk.log`、`scale.log` 分别记录客户端和容量测试。与构建同时运行的一轮测试有一项 OCR 缓存目录锁占用，详见 `test-lock.log`。该组单独连续 10 轮通过（`lock-recheck.log`），全套重跑也通过，未确认占锁原因。

0.10.0 的记录位于 `.build/mcp10/`。`test.log` 与 `test.stderr` 记录全套测试和编译信息，`verify-bundle.log` 记录含发布版服务的测试应用壳联测，`release.log` 记录打包，`disk.log`、`codex.log` 和 `scale.log` 分别记录镜像内协议复核、Codex 联测和容量验收。

0.9.3 的验证记录见 `.build/test-v93.log`、`.build/test-v93.stderr`、`.build/verify93.log`、`.build/vision93-cold.log`、`.build/cache93-stress.log`、`.build/release-0.9.3.log`、`.build/scale93.log`、`.build/schema93.log` 和 `.build/disk93.log`。直接核验 SQLite 英文检索时，查询词与应用一样先归一化，FTS5 的三元组索引区分大小写。

0.9.2 的验证记录见 `.build/test-v92.log`、`.build/verify92.log`、`.build/interrupt92.log`、`.build/render92.log`、`.build/release-0.9.2.log`、`.build/scale92.log` 和 `.build/disk92.log`。

0.9.1 的验证记录见 `.build/test-v91.log`、`.build/verify91.log`、`.build/scale91.log` 和 `.build/release-0.9.1.log`。0.9.0 的验证记录见 `.build/test-v90.log`、`.build/verify90.log`、`.build/scale-workbench90.log`、`.build/scale90.log` 和 `.build/release-0.9.0.log`。本机 SwiftPM 提示原生构建选项已弃用，CLT 链接器报告两个未使用的搜索路径不存在，构建和运行通过。

0.8.0 的验证记录见 `.build/test-v80.log`、`.build/verify80.log`、`.build/scale80.log` 和 `.build/release-0.8.0.log`。0.7.0 的验证记录见 `.build/test-v70.log`、`.build/verify70.log`、`.build/scale70.log` 和 `.build/release-0.7.0.log`。0.6.2 的验证记录见 `.build/test-v62.log`、`.build/verify62.log`、`.build/scale62.log` 与 `.build/release-0.6.2.log`。0.6.1 的验证记录见 `.build/test-v61.log`、`.build/verify61.log`、`.build/scale61.log` 与 `.build/release-0.6.1.log`。0.6.0 的本机测试日志为 `.build/test-v6.log`、`.build/verify6.log`、`.build/scale6.log` 和 `.build/release-0.6.log`，重新构建后可能变化。Command Line Tools 报告额外的链接搜索路径不存在以及测试构建参数即将弃用，当前工具链下编译、链接和启动均成功。测试脚本在该环境中显式提供 Testing 框架和宏的位置。

- 0.60.0 的源码指纹为 `80d3012278811c988a0d38d1643e16cddd06add7154843069c984f73b970c955`。取 `Package.swift` 及 `Config/`、`Examples/`、`Scripts/`、`Sources/`、`Tests/` 下的文件，忽略 `.DS_Store`，按 UTF-8 相对路径字节排序。每个路径后拼接零字节和该文件 SHA-256 的原始 32 字节，再对全部内容计算 SHA-256。
- 0.60.0 的 DMG SHA-256 为 `ef0dfbd2fbdae65c8b0b08de0265853b37bdee3e433afee81002cae6a6bcc392`。打包时会生成示例标识，重新构建的镜像摘要可能不同。
- 界面验收期间系统记录了窗口移动警告，未观察到崩溃。未实际向模型服务发送请求。摘要 CLI 使用受控本地进程模拟，MCP 客户端联测使用真实本地程序。未覆盖其他 macOS 版本、另一台 Mac 的安装、网络盘断线或断电。跨设备发布仍需验证签名、公证和接收端权限。

## 参考边界

- HtoDk 0.25.0 的只读检查提供了原文、专题、出处的工作流参考。没有引入安装包代码或素材。
- [FSNotes](https://github.com/glushchenko/fsnotes) 的原生文件管理与 Markdown 可迁移性。
- [Microsoft LLM Wiki](https://github.com/microsoft/llmwiki) 的原始资料与长期维护的专题分层。
- [QMD](https://github.com/tobi/qmd) 的本地检索和原文定位。首版采用有容量边界的内存关键词检索，避免模型下载和索引服务的部署成本，大型语料的相关性排序和性能有限。
- 上述三个 GitHub 仓库的许可证字段均为 MIT，仅参考设计，未引入代码。Codex 为可选的外部命令行依赖。
