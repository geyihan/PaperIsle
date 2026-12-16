# 纸屿版本交付

每次更新应用版本，在同一轮开发中完成以下步骤。日常调试构建不发布。

1. 同步更新 `Config/Info.plist` 中的版本号与构建号，在 `CHANGELOG.md` 顶部添加该版本的「更新」「修复」两节，逐条说明实际变化和影响。没有对应改动时写明。不得补造历史提交。
2. 运行 `Scripts/test.sh` 和 `Scripts/package.sh release`，只读挂载检查签名、文件内容及内置示例。核对本版 MCP 配置使用标准应用路径。示例、截图和日志不得包含真实客户、私人资料、凭据或开发机路径。
3. 复核本次文件清单，将源码、配置、文档和测试同步到 `Config/Release.json` 指定的公开 GitHub 仓库。排除本机数据库、工作区缓存和整个构建目录。发布前确认远端地址、仓库归属及公开状态与配置一致。禁止强推、覆盖旧版本或更改可见性。
4. 正式发布统一用 Git 和 GitHub CLI 命令行完成。先运行 `python3 -B Scripts/release.py` 校验构建、补齐缺失的标准 MCP 配置并预览本版说明。提交已复核的文件后运行 `python3 -B Scripts/release.py --publish`。脚本推送当前提交，并用 `gh release create` 创建版本标签和 Release，附带本版 DMG 与 MCP 配置。不要改用网页发布或把凭据写入仓库。
5. 用 `python3 -B Scripts/release.py --verify` 只读核对标签、说明、附件大小及 SHA-256，交付 Release 链接。失败时区分提交推送、版本创建和附件核对的状态。若授权失效，停止发布并报告原因，不重复创建同一版本。
6. 本机仓库的 `git config --local --bool --get paperisle.installAfterRelease` 为 `true` 时，正式发布核验通过后直接安装，无需再次确认。仅用已核验镜像内的纸屿替换 `/Applications/纸屿.app`，保留旧版以便回退。先核对应用标识、版本、构建号和签名，拒绝降级、符号链接或覆盖其他应用。若纸屿或 MCP 助手仍在运行，保留当前安装，不强制结束进程。不得改动用户资料。
7. 安装后复核版本、应用与 MCP 助手签名及文件内容。仅当应用包带有隔离属性时执行 `xattr -d com.apple.quarantine "/Applications/纸屿.app"`，再核对该属性已不存在。只处理此应用包本身，不递归清理或修改系统安全设置。替换失败时恢复旧版，分别报告发布与本机安装结果。
