# 纸屿 PaperIsle

纸屿是 Apple Silicon Mac 上的本地 Markdown 知识库和计划工具。把笔记、原件和摘录放在一起检索，将文中的待办加入计划，排期时随时回到相关资料。笔记和计划都可独立使用，接入 OmniFocus 或 MCP 需单独授权。

[下载最新版](https://github.com/geyihan/PaperIsle/releases/latest) · [知识库首页](Documentation/Home.md) · [计划中心](Documentation/Planner.md) · [更新日志](CHANGELOG.md) · [开发计划](Documentation/Roadmap.md)

![在左侧切换笔记，在正文编辑 Go 代码，在右侧查看文档信息](Documentation/Images/Writing-Panels-Light.png)

## 从笔记到计划

**[快速捕获、菜单栏、统一快速打开与本机重复任务](Documentation/QuickActions.md)**　首次保存重复规则会升级计划格式，1.0.13 无法打开含本机重复记录的存档。

- **写作与检索**　在[写作工作区](Documentation/MarkdownEditor.md#写作工作区)打开多篇笔记，拖入配图、编辑表格，按 ⌥⌘S 分库保存所有改动。用 [⇧⌘K 跨库搜索](Documentation/Search.md)查找正文和附件文字，从[引文](Documentation/Topic.md#核对已保存的引文)回到原文。
- **安排今天的任务**　按 ⇧⌘Y 打开[计划中心](Documentation/Planner.md)，将任务拖到[今日时间轴](Documentation/Planner.md#今日任务与时间轴)的空档。按项目分节整理任务，在[排期负载](Documentation/Planner.md#排序和负载)中查看哪天超出可用时长。
- **跟踪项目**　在[看板](Documentation/Planner.md#任务看板)上预览卡片、批量移动任务，按估时或截止日排序。把常用筛选保存为智能视图，或用[列模板和视图模板](Documentation/Planner.md#列模板和视图模板)切换布局。用[四象限](Documentation/Planner.md#四象限)查看优先级，用[甘特图](Documentation/Planner.md#甘特图)检查依赖。
- **管理周期目标**　在计划中心用 [12 周模板](Documentation/Goals.md)设定验收条件，把笔记大纲或已有任务拆成每周行动。周末分别核对成果、承诺和工时，复盘后可将未完成的任务带入下一轮。
- **整理进展**　把[笔记和摘录关联到任务](Documentation/Planner.md#任务与资料)，记录实际用时，在[周复盘](Documentation/Planner.md#智能周复盘)中核对完成情况和下周安排。在[报告草稿](Documentation/Planner.md#报告草稿与版本历史)中比较和恢复历史版本。

## 安装与第一次使用

需要 Apple Silicon 和 macOS 14 或更高版本。下载发布页的 DMG，核对 SHA-256 后，把「纸屿.app」拖到「应用程序」。当前试用版为本机临时签名，尚未经过 Apple 公证。首次启动受阻时按发布页说明处理。系统报告损坏或恶意软件时停止安装。

1. 打开内置示例浏览资料，或在「我的笔记」中新建一篇笔记。
2. 用[即时编辑](Documentation/MarkdownEditor.md)编写正文、粘贴配图。需要带走资料时，连同配图一起导出或[备份整库](Documentation/Backups.md)。
3. 已有纸屿库可[打开文件夹](Documentation/FolderOpening.md)。默认格式会校验库内文件，外部直接修改受管正文、原件或清单可能导致校验失败。使用 iCloud 时先等同步与下载完成，避免两台设备同时写入。
4. 按 ⌘, 打开[设置中心](Documentation/Appearance.md#设置中心)。[OmniFocus 扩展](Documentation/OmniFocus.md)默认关闭，启用后按系统提示授予自动化权限。

**可选的 Markdown 库**　新建知识库时可勾选「以 Markdown 文件为准（实验性）」。挂载后会自动刷新 `Wiki` 中的外部修改，改名时保留文档头的 `paperisle-id`。两边同时修改时保留磁盘原文和本机草稿。外部新增文件和目录可在知识库菜单中确认身份。此选项默认关闭，已有库可从「…」选择[迁移到 Markdown 库](Documentation/Storage.md#迁移与回退)。切换前先备份并核验，旧版无法打开迁移后的库。[存储格式](Documentation/Checks.md#阶段-05-的-markdown-库与身份) · [自动刷新与冲突处理](Documentation/Checks.md#阶段-06-的自动刷新与冲突保护)

**计划升级与回退**　首次保存项目分节、补充资料或客户目录等内容时，已有计划可能需要升级格式。升级前纸屿会保留对应的计划备份。1.0.10 及更早版本无法读取含分节的计划。回退应用前先另存当前计划与回执，按[计划升级和回退](Documentation/Planner.md#计划升级和回退)恢复目标版本能读取的备份。恢复旧副本不会带回之后的本机修改，也不会撤销已同步到外部的变更。

## 让本机客户端读取资料

**[计划快照授权](Documentation/MCP.md#计划快照授权)**　默认关闭。选定项目后可分别授权任务读取、排期与估时、复盘统计和任务提案。任务提案核准后进入本机草稿，需再次确认才创建本机任务。计划快照不会随同步自动更新，计划文件变化后需重新授权。

**[AI 协作](Documentation/MCP.md#笔记提案与来源)**　按标签和修改时间筛选文档。笔记提案按客户端和知识库单独授权，核准后存入本机草稿箱。任务与笔记提案均可附带获准读取的来源，纸屿核对版本后生成关联。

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
Scripts/test.sh --no-parallel
Scripts/package.sh debug
```

第一条串行运行 Swift 测试，第二条生成 `.build/纸屿-debug.app`，不替换已安装的版本。应用、助手、示例生成器和所有测试均使用 Swift 6 语言模式。[模块边界与持续集成](Documentation/Checks.md#第四阶段模块与持续集成)列出了独立测试入口及回归条件。

[存储说明](Documentation/Storage.md) · [开发记录](Documentation/Development.md) · [历史截图与验收](Documentation/VersionHistory.md#构建与验收记录)

仓库目前未附开源许可证。已发布的应用供下载试用，源码授权、修改后分发及商业使用范围待作者明确。[分发状态与验收](Documentation/Distribution.md)
