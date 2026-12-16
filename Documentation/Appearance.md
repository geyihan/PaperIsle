# 纸屿 0.51.1 · 文档主题与全局界面风格

「设置 → 知识库与阅读」中的[启动时恢复笔记标签](MarkdownEditor.md#重新打开上次的笔记)控制正常退出后的标签与写作位置。专注阅读选项继续单独控制阅读页。

## 文档主题

在「设置 → 知识库与阅读 → 文档主题」里点选名称或右侧的 Aa 色样。也可以在菜单栏「显示 → 文档主题」、阅读页「Aa → 文档主题」或编辑器视图切换按钮旁的「Aa」中直接选择。主题在本机所有知识库共用，重启后保留。「跟随界面」恢复简白或雾青的排版和明暗设置。

![设置中的界面风格、外观与文档主题](Images/Theme-themes.png)

| 主题与实机预览 | 纸张与正文 | 主要特征 |
| --- | --- | --- |
| [OneLight 浅色](Images/Theme-oneLight.png) | 浅灰纸、黑字 | 一级标题居中，蓝色底线、竖线和深色代码块 |
| [OneLight 深色](Images/Theme-oneDark.png) | 蓝灰纸、浅灰字 | 轻体标题，蓝色引用栏和紫色链接 |
| [Mdmdt 浅色](Images/Theme-mdmdtLight.png) | 近白纸、黑字 | 一级标题细线，淡蓝引用和蓝色代码 |
| [Mdmdt 深色](Images/Theme-mdmdtDark.png) | 炭黑纸、浅灰字 | 深蓝引用和浅蓝代码，左对齐标题 |
| [Phycat Cherry](Images/Theme-cherry.png) | 白纸、深灰字 | 居中短线、红粉渐变二级标题、樱红竖线和浅粉引用 |

阅读页按正文字号缩放六级标题，文档标题采用一级样式。开启「宋体阅读」时优先使用宋体。[即时编辑](MarkdownEditor.md)使用主题正文字体、标题比例和强调色，行首靠左以便定位光标。源码与分栏左侧保留完整标记和编辑字号。分栏右侧、完整预览和草稿预览沿用阅读排版。中文输入法还在组合文字时，编辑区等上屏后再应用最后一次选择。

![Phycat Cherry 的源码与分栏预览](Images/Theme-split.png)

五套样式参考 Typora 的 OneLight、Mdmdt（cayxc）和 Phycat Cherry，由纸屿使用原生控件绘制。部分文字和渐变调过对比度。字体取自系统已安装字体，缺少时回退到系统字体。没有导入任意 CSS 的入口，也不附带原主题字体、动图、图标、脚本或网页。Typora 特有的编辑控件、代码语法着色和动画效果不在本版范围内。

主题只改变文档区域。侧栏、计划中心、目录、图片和原件预览保留各自的外观。选择不会写入 Markdown、导出文件或 MCP 返回内容。旧设置缺少主题、值损坏或无法识别时，按「跟随界面」打开，其他有效设置保留。

## 全局界面风格

**设置（⌘,）→ 界面风格** 可在「简白」与「雾青」间切换，立即生效。菜单栏的「显示 → 界面风格」和阅读页的「Aa」也能切换。首次使用且没有本机设置文件时默认简白。升级时保留已选风格，旧设置缺少界面风格时沿用雾青。两种风格都支持跟随系统、浅色和深色。

![简白专注阅读与本文目录](Images/Plain-focus.png)

[逐层浏览](Images/Folder-cards.png) · [深色卡片](Images/Folder-dark.png) · [紧凑列表](Images/Folder-list.png) · [原阅读概览](Images/Plain-home.png) · [旧版空库](Images/Plain-empty-home.png) · [三栏浏览](Images/Plain-columns.png) · [计划中心](Images/Plain-week.png) · [编辑器](Images/Live-edit.png) · [深色](Images/Plain-dark.png) · [窄窗口](Images/Plain-narrow.png) · [只读长标题](Images/Plain-long-title.png)

## 简白

0.13.1 统一了「首页 / 目录」、知识库侧栏、当前章节和操作链接的蓝色。选中行的标题加粗，展开箭头、默认图标和计数随选中状态更新。文件夹自定义图标颜色优先，切换知识库或主题不会覆盖它。

![简白首页的选中状态与操作链接](Images/Blue-home.png)

[深色模式](Images/Blue-dark.png) · [切到目录](Images/Blue-contents.png) · [选中自定义颜色的文件夹](Images/Blue-folder.png)

| 外观 | 选中底色 | 选中文字及默认图标 | 对比度 |
| --- | --- | --- | --- |
| 浅色 | `#DEEBFF` | `#1756AD` | 5.87∶1 |
| 深色 | `#203D63` | `#AECFFF` | 6.90∶1 |

「新建笔记」等主按钮保持黑白反色。已完成任务和进度条保持青绿色，进行中的任务使用蓝色半圆。蓝色随简白风格生效，明暗选项沿用原设置。

![设置里的界面风格、右侧目录和深浅色选项](Images/Plain-settings.png)

选择[雾青](Images/Mist-settings-0.13.png)后，同一位置显示「雾青玻璃」。简白下的「宽窗口显示右侧目录」仍保留上次选择。

| 区域 | 行为与取舍 |
| --- | --- |
| 侧栏与知识库 | 常驻全部文档、最近访问、收藏、计划中心和任务清单。草稿、摘录、模板和订阅在「更多选项」内，草稿与订阅仍有计数。首页减少常驻按钮，管理操作收进「…」，长库名可悬停查看。低频操作多一次点击，原有快捷键保留 |
| 阅读 | 参考[能用 AI 日报](https://nengyongai.cn/daily/2026-12-13)的版式。正文最大行宽 720 点，标题左对齐。专注阅读时，标题下可编辑文档或加入计划，只读库将编辑换成分享。分隔线和按钮只占排版空间，复制正文、查找、摘录与任务回链使用同一份原文 |
| 本文目录 | 有章节且阅读区宽度达到 892 点时显示编号目录。点击可定位，滚动时标记当前章节。可关闭「宽窗口显示右侧目录」。窄窗口让出正文空间，仍可用工具栏或 ⌥⌘T 打开目录与原文 |
| [计划中心](Planner.md) | 标签、项目和知识库共用一行筛选。周视图的每日加号在日期旁，临时完成独立列出。统计、改期与 OmniFocus 手动读取沿用原规则 |
| 其他界面 | 编辑器、搜索、任务清单、OmniFocus 与 MCP 面板等应用内页面共用所选配色。系统文件选择器、系统菜单及原生预览控件仍由 macOS 绘制 |

## 偏好和兼容

- 选择写入本机 `desktop.json` 的 `appearance`，随这台 Mac 的数据目录保存。`style` 为 `plain` 或 `mist`，`outline` 为是否允许显示右侧目录，`tone` 控制明暗，`glass` 只在雾青下使用。切换时保留另一种风格的专属开关。没有单独指定专注字体时，简白用系统字体，雾青用宋体。手动设置的字体和字号优先。
- 已有设置缺少 `style` 或该值不受支持时使用雾青。`outline` 缺失或类型错误时恢复自动显示。每个字段独立校验，整份设置无法读取时继续保护原文件。刷新知识库时暂时禁用外观入口，避免刷新读回旧偏好。
- [全局样式](../Sources/PaperIsle/PaperTheme.swift)由窗口传给各个页面和弹窗。[本文目录](../Sources/PaperIsle/PaperReading.swift)按 UTF-16 位置区分同名章节。切换风格会重新排版，行宽变化时文字在屏幕上的位置可能微调。知识库清单、MCP 权限和任务记录不包含界面风格。
- [偏好和阅读测试](../Tests/PaperIsleTests/PaperThemeTests.swift)覆盖旧配置、异常值、重启、颜色、目录阈值、重复标题、选区和链接。[对比度测试](../Tests/PaperIsleTests/MistPaletteTests.swift)覆盖两种风格的实色背景。按不透明 sRGB 颜色计算，简白浅色和深色的正文对比度分别约 16.82∶1 和 15.28∶1，实测六种背景上的正文、辅助文字和强调色最低约为 5.00∶1。截图使用隔离示例库和模拟任务，经原生视图离屏渲染，未使用个人资料。

## 雾青玻璃与专注阅读

![纸屿专注阅读，浅色雾青纸面](Images/Mist-focus.png)

[深色阅读](Images/Mist-dark.png) · [三栏浏览](Images/Sidebar-columns.png) · [查找高亮](Images/Mist-search.png) · [关闭玻璃](Images/Mist-solid.png)

以上是使用隔离示例库的 SwiftUI 与 AppKit 原生视图离屏渲染。图中不含系统窗口按钮，系统实时合成的高光和折射会随窗口状态和背后内容变化。

## 侧栏菜单

[深色侧栏](Images/Sidebar-dark.png) · [浅色侧栏](Images/Sidebar-light.png)

0.10.3 将之前混用的系统标签和自定义行合并为[统一侧栏标签](../Sources/PaperIsle/Navigation.swift)。图标占 19 点，图文间隔 8 点。标题从侧栏左缘第 47 点开始。计数只在大于零时显示并靠右。[布局回归测试](../Tests/PaperIsleTests/SidebarLabelTests.swift)验证不同符号和计数不会挤歪标题或撑高行。原有快捷键、禁用状态和知识库层级缩进保持不变。

0.11.0 合并原计划 0.10.4 的[界面调整](Images/Library-0.11.png)。同层入口共用行高、图标和反馈，文件夹树保留缩进。搜索弹窗、任务面板和空状态沿用统一配色。不同文档视图复用[右键操作菜单](../Sources/PaperIsle/LibraryRows.swift)，只读文档隐藏写入操作，部分空状态可直接清除筛选或进入子文件夹。阅读时从右上角“…”进入 [OmniFocus 任务](OmniFocus.md)。

## 雾青的切换方式

| 入口 | 行为 |
| --- | --- |
| 设置（⌘,）→ 外观 | 默认跟随系统，也可以固定浅色或深色。设置会保存在这台 Mac 当前纸屿数据目录中 |
| 阅读工具栏的月亮或太阳 | 切到相反的固定外观。在 Aa → 外观里选“跟随系统”可重新随 macOS 切换 |
| 设置或 Aa → 雾青玻璃 | 默认开启。关闭后隐藏雾岭，工具栏和侧栏改用实色，保留雾青文字和纸面配色 |
| ⇧⌘F | 切换专注阅读和三栏浏览。没有历史偏好时优先专注阅读。原有用户的选择保持不变 |
| 专注阅读的“目录”、顶部文档名、列表图标 | 分别返回知识库目录、在当前列表里切换文档、查看本篇目录与原文。属性与双向链接、本文任务、本文摘录收在右侧“…”内 |

## 雾青阅读与可访问性

正文位于实色纸面，专注阅读保持居中标题和最大 668 点行宽。顶部山形在工具栏底部渐隐，滚动时不会穿过文字。玻璃只用于导航和临时控件。macOS 26 及以上用 [SwiftUI 的原生玻璃材质](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views)，macOS 14、15 用系统磨砂材质。启用系统[减少透明度](https://developer.apple.com/documentation/swiftui/environmentvalues/accessibilityreducetransparency)或提高对比度时优先使用实色。不会改写用户的玻璃开关。

浅色正文为 `#173035`，纸面为 `#F8FAFA`。深色正文为 `#E1EAE9`，纸面为 `#162529`。以不透明 sRGB 相对亮度计算，两组正文对比度分别约为 13.27∶1 和 12.89∶1。工具和选中项使用青色，当前查找命中用深浅配对的青色，其他命中用淡黄，已有摘录用淡青。高亮只在显示期间存在，原始文本和链接不变。

## 雾青数据与验证

- `desktop.json` 中新增可选 `appearance`。`tone` 接受 `system`、`light`、`dark`，`glass` 接受布尔值。字段缺失或值无效时对该项使用默认值。旧版设置里的挂载、收藏、布局和宋体选择继续有效。整个设置文件损坏时仍沿用原有写入保护。
- [配色](../Sources/PaperIsle/Design.swift)、[外观与材质](../Sources/PaperIsle/MistAppearance.swift)、[雾岭](../Sources/PaperIsle/MistCoast.swift)、[文字与高亮](../Sources/PaperIsle/ReadingText.swift)分别维护。只改变深浅模式时重绘动态颜色，切换字号、字体或布局时才重新排版。未更改知识库格式、索引结构和 MCP 授权。
- `Scripts/test.sh` 包含[外观偏好与兼容](../Tests/PaperIsleTests/MistAppearanceTests.swift)、[纯色对比度](../Tests/PaperIsleTests/MistPaletteTests.swift)和[阅读文本](../Tests/PaperIsleTests/ReadingPaletteTests.swift)测试。覆盖六种偏好组合、十六种材质选择条件、明暗颜色和高亮覆盖与清除。实色数值不能代替不同桌面背景下的实际玻璃观感。
- 本机使用 macOS 27 和隔离数据目录核对原生布局及重启结果。旧系统验证了可用性判断，尚未在运行 macOS 14 或 15 的设备上目测。未修改日常资料或系统外观设置。
