# 纸屿 PaperIsle

纸屿是 Apple Silicon Mac 上的本地 Markdown 知识库。把笔记、原件和摘录放在一起检索，在多标签页中写作，也可以让本机 MCP 客户端只读指定文件夹，或把文中的待办关联到 OmniFocus。

[下载 0.64.0](https://github.com/geyihan/PaperIsle/releases/tag/v0.64.0) · [使用指南](Documentation/Home.md) · [开发计划](Documentation/Roadmap.md) · [更新日志](CHANGELOG.md)

![在多个笔记标签之间切换，回到知识库查看文件夹与文章卡片](Documentation/Images/Navigation-Library-Light.png)

## 安装与第一次使用

需要 Apple Silicon 和 macOS 14 或更高版本。下载发布页的 DMG，核对 SHA-256 后，把「纸屿.app」拖到「应用程序」。当前试用版为本机临时签名，尚未经过 Apple 公证。首次启动受阻时按发布页说明处理。系统报告损坏或恶意软件时停止安装。

1. 打开内置示例浏览资料，或在「我的笔记」中新建一篇笔记。
2. 用[即时编辑](Documentation/MarkdownEditor.md)编写正文、粘贴配图。需要带走资料时，连同配图一起导出或[备份整库](Documentation/Backups.md)。
3. 已有纸屿库可[打开文件夹](Documentation/FolderOpening.md)。默认格式会校验库内文件，外部直接修改受管正文、原件或清单可能导致校验失败。使用 iCloud 时先等同步与下载完成，避免两台设备同时写入。

**可选的 Markdown 库**　新建知识库时可勾选「以 Markdown 文件为准（实验性）」。挂载后会自动刷新 `Wiki` 中的外部修改，改名时保留文档头的 `paperisle-id`。两边同时修改时保留磁盘原文和本机草稿。外部新增文件和目录可在知识库菜单中确认身份。此选项默认关闭，已有库可从「…」选择[迁移到 Markdown 库](Documentation/Storage.md#迁移与回退)。切换前先备份并核验，旧版无法打开迁移后的库。[存储格式](Documentation/Checks.md#阶段-05-的-markdown-库与身份) · [自动刷新与冲突处理](Documentation/Checks.md#阶段-06-的自动刷新与冲突保护)

**[写作工作区](Documentation/MarkdownEditor.md#写作工作区)**　写作时从侧栏查找笔记与草稿，按 ⌥⌘S 分库保存已改标签。可拖入单张图片、调整显示宽度、直接编辑表格，导出当前文章为 HTML、PDF 或打印。

本地笔记与[计划中心](Documentation/Planner.md)可独立使用。[OmniFocus 扩展](Documentation/OmniFocus.md)按需启用，访问外部应用时按系统提示授予自动化权限。

**0.64.0 的导航与外观**　[文档标题与关闭按钮](Documentation/Appearance.md)各有独立的点击区域。标签过多时可以横向滚动。文件夹展开箭头和计划中心的视图切换按钮也更大了。选择简白后，启动时直接显示简白背景。

本版沿用 0.62.0 的计划格式。从更早版本升级时，保存新字段或同步 OmniFocus 扩展信息可能升级本机计划。首次升级会留存旧计划，[回退说明](Documentation/Planner.md)列出了备份范围。

## 让本机客户端读取资料

**从 0.60.0 或更早版本升级 MCP**　助手 2.0.0 采用独立授权。先停止旧助手，打开「知识库 → MCP 访问…」。在「连接客户端」为每个客户端生成专属配置，更新个人设置并重启服务。到「知识库授权」选中客户端，逐库确认转入旧授权或重新选择文件夹。图片预览单独授权。客户端可能将读取的文字或图片发给模型。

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
