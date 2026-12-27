# Ark Novel 开发规范

Ark Novel 是轻小说文库（wenku8）的第三方 Flutter 客户端，面向 Android、macOS 和 Windows。项目由一人维护，T3 Code 中的不同线程和其他开发工具共用这套规则。

如果仓库根目录有 `AGENTS.local.md`，先读它。该文件只放本机信息，不入库。用中文回复，讲清楚。

## 开始和交付

1. 先核对当前分支、未提交文件、工作区和有关的 GitHub 进度。说明理解和大致方案，等用户确认再改。方案变更时重新说明并确认。
2. `main` 是唯一长期开发分支。一次任务用一个短期分支，按目的命名，如 `feat/reader-notes`、`fix/shelf-sync`、`docs/screenshots`、`ci/release-packages`。不按工具或模型命名。发布机器人和 Dependabot 沿用各自的命名。
3. 新任务从最新 `origin/main` 开始。T3 Code 已为本任务准备独立工作区时就在其中工作，先核实基线，勿重复创建。并行任务各用独立工作区。继续同一任务时复用原分支，不重置已有工作。
4. 按改动补测试并实际运行。交付时说明改了什么、测了什么、未验证的部分，涉及多工作区时给出路径。提交前必须跑 `flutter analyze` 和 `flutter test`。
5. 只有用户明确要求才提交、推送、开 PR 或对外发布。用户明确说「编译」「提交推送」「merge」时直接执行对应操作。用户说「开 PR」即授权完整 PR 流程，无需逐步询问。
6. 每个项目/任务收尾前必须清理自己创建的所有临时 worktree（包括并行子进程生成的 worktree 及其临时分支），先确认改动已完整合入且目录干净再移除；严禁触碰其他任务的 worktree。

具体命令、工作区回收和发布排错见 [开发指南](./CONTRIBUTING.md)。

## 工程约定

- Flutter stable **3.47.4**，与 CI 一致。优先使用本机已配置的工具链。环境跑不起来时停下并说明失败步骤，不自行另搭环境。
- 应用代码在 `lib/next/`，入口 `lib/next/main.dart`。`lib/main.dart` 只作转发。测试放 `test/`，开发工具放 `tool/`。逻辑改动要有对应测试。
- Dart 格式化宽度 160，只整理自己改的行，禁止对整个文件跑 `dart format`。

```bash
flutter pub get
./tool/build.sh check
flutter run -t lib/next/main.dart --dart-define=cronetHttpNoPlay=true
./tool/build.sh android
./tool/build.sh macos
./tool/build.sh windows
```

## 减少工具等待

- 调试时按[开发指南](./CONTRIBUTING.md#本地开发)先跑相关测试文件，依赖未变时复用已解析的依赖。同一工作区的 Flutter 分析、测试和构建依次运行，等结果时可并行查代码。提交前仍要完整校验，Bash 下用 `./tool/build.sh check`。
- 授权请求超时或被拒绝后，停止重复请求同一权限。子代理向主代理说明受阻操作和原因，继续不依赖该权限的工作。取得授权后再继续受阻操作，不绕过权限检查。
- 界面工具重连、会话重置或提示变量未定义时，重新获取应用或标签页并核对当前界面。重试点击、提交等操作前，先确认上次操作是否已经生效。
- 等待 CI 或后台命令时优先使用完成通知或已有的进程句柄。只能轮询时逐步延长间隔，任务结束即停止。远程排查时把同一主机上互不依赖的只读检查合并到一次连接中。

## PR 与版本

- PR 只提到本仓库的 `main`。检查差异，只暂存本任务文件，提交后 `git push -u origin HEAD`。PR 说明写清用户可见变化、验证结果、版本判断和原因。
- 使用合并提交并启用自动合并、删除远端任务分支。**合并正文必须为空**，避免 release-please 把合并正文里的 `fix:` / `feat:` 再计入更新日志。CI 失败先查原因并修复，修不好再找用户。
- 一项用户可见变化单独提交一次，首行用 `fix: 说明` 或 `feat: 说明`，细节放正文。改了 `lib/`、`android/`、`macos/`、`windows/` 或 `assets/`，CI 要求至少一个这样的提交。纯文档、CI、测试分别用 `docs:`、`ci:`、`test:`，不触发版本更新。
- 默认升补丁位。较大改动由 Agent 判断，先查 `origin/main:pubspec.yaml`，提交正文另起一段写 `Release-As: X.Y.0`，第 2 位加一。只有用户明确要求才能升主版本。
- release-please 管理版本号、构建号、更新日志、标签和 Release。禁止手改 `pubspec.yaml` 的 `version`、`CHANGELOG.md` 和 `.release-please-manifest.json`。
- 允许通过本仓库 GitHub Releases 分发正式签名的 Android arm64 APK、macOS arm64 DMG、Windows x64 ZIP 和 `SHA256SUMS`。正式发版自动执行，补发需用户明确要求。PR 检查不读取签名密钥、不上传安装包。发版任务可以短期中转已校验的包。

## 边界

新增依赖、更改数据库结构或备份格式等影响用户数据的设计，以及修改仓库设置、密钥或签名身份，**必须先征得用户同意**。

**禁止以下操作**

- 直接推送 `main`，更改仓库可见性，未经审阅同意向上游或其他仓库提 PR。
- 干预其他任务的分支或工作区，擅自清空工作区、丢弃 stash，凭分支名称或远端消失就删除分支。
- 把安装包、调试符号、密钥、本机路径、设备号、访问令牌、个人数据写进 Git，或把测试包当正式版本分发。
- 填写、保存或复述文库账号、WebDAV 密码。这些由用户自己在 App 里输入。
- 使用不同签名覆盖安装或为解决签名冲突卸载现有 App。保留原有数据与本机签名配置。
