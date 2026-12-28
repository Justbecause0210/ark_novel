# Ark Novel 开发指南

## 一项任务，一个分支

长期保留 `main`。用 `feat/`、`fix/`、`docs/`、`ci/`、`test/`、`refactor/`、`perf/` 或 `chore/` 加简短主题命名。更换开发工具时可以继续同一分支。分支名说明任务，提交首行决定是否发版。

开始前先看工作区，再更新远端引用。

```bash
git status --short --branch
git worktree list
git fetch --prune origin
```

- **T3 Code** 中并行处理多个任务时，分别选择独立工作区，以 `origin/main` 为基线。在本任务的新工作区里核实 `git status -sb` 和 `git log -1 --oneline`。如果分支名由工具自动生成，在创建时指定任务名，或只重命名自己刚创建、尚未推送的分支。
- **当前目录干净且空闲**时，执行 `git switch --no-track -c fix/shelf-sync origin/main`。首次推送再用 `git push -u origin HEAD` 绑定同名远端分支，避免把任务分支的上游设成 `main`。
- **当前目录还有其他工作**时，保留它。若没有 T3 管理的独立工作区，可用 `git worktree add --no-track -b fix/shelf-sync ../ark-shelf-sync origin/main`，随后在新目录开发。
- **接手现有任务**时，先看 `git diff`、`git diff --cached` 和未跟踪文件。确认该任务归属和进度后继续，避免重新开分支把未提交改动留在旧目录。

## 本地开发

使用 Flutter stable **3.47.4**，应用入口为 `lib/next/main.dart`。Android 需要 JDK 17 和 Android SDK，macOS 需要 Xcode 及 CocoaPods，Windows 需要 Visual Studio 2022 的「使用 C++ 的桌面开发」工作负载。

```bash
flutter pub get --enforce-lockfile
flutter run -t lib/next/main.dart --dart-define=cronetHttpNoPlay=true
./tool/build.sh test test/next/sentences_test.dart   # 迭代时只跑指定测试
./tool/build.sh check     # 静态分析和全部 Flutter 测试
./tool/build.sh android   # Android arm64
./tool/build.sh macos     # Apple 芯片 Mac
```

调试时可在 `./tool/build.sh test` 后一次列出多个测试文件。首次运行或依赖清单、锁文件有更新时，脚本先按锁文件准备依赖。测试遇到首个失败即停，输出失败详情和汇总。切换 Flutter SDK 或移除本地依赖覆盖后，先运行 `flutter pub get --enforce-lockfile`。提交前仍要执行 `./tool/build.sh check`，完成静态分析和全量测试。

在 Windows 的 PowerShell 中运行以下命令。

```powershell
flutter pub get --enforce-lockfile
flutter build windows --release --split-debug-info=build/app/outputs/symbols -t lib/next/main.dart
```

本机 Android 构建优先使用 `android/key.properties`，没有时使用本机调试签名。脚本不会自动安装。保留原签名以便覆盖升级。调试符号输出到 `build/app/outputs/symbols/`。

### 更新界面截图

README 使用正在运行的 macOS 版 Ark Novel 截图。先用 `./tool/build.sh macos` 构建，在 Finder 中打开 `build/macos/Build/Products/Release/Ark Novel.app`。拍摄前核对版本，避免误开已安装的旧版。

1. 记下书架排序、显示方式、所选书目和窗口尺寸。选择要展示的书，进入正文前打开「我的 → 无痕模式」，避免改变阅读进度和统计。
2. 按 `⌘ Shift 4` 后按空格选取应用窗口，按住 `Option` 点按可去掉窗口阴影。侧栏出现账号时可收窄窗口隐藏账号。分卷页可用区域截图避开读完日期。窄窗口的截图仍标为 macOS。
3. 只保留需要的画面，检查账号、个人笔记和其他隐私信息。恢复原设置和窗口大小，核对阅读位置。
4. 按原始像素尺寸转成 WebP，去掉个人元数据，放入 `readme/`。更新 README 里的版本、图片说明和作品来源，避免把原始书封、额外正文或个人缓存放入仓库。

## 提交和合并

在仓库内用 `git diff --check`、`flutter analyze` 和 `flutter test` 检查改动。每项用户能感受到的变化用一条中文首行，补充说明放在提交正文。常规修复和功能分别用 `fix:` 和 `feat:`，两者默认都升补丁版本。较大版本的处理见 [AGENTS.md](./AGENTS.md)。

提交后可用以下命令开 PR。将示例标题和说明替换成本次任务的实际内容。

```bash
git push -u origin HEAD
gh pr create --base main --title "fix: 修复书架同步失败" --body "说明改动、测试结果与版本判断"
gh pr merge --auto --merge --delete-branch --body ""
```

PR 用合并提交保留用户可见的更新条目。合并正文留空，避免日志重复。CI 对纯说明文档、截图和校验通过的发版元数据跳过 Flutter 步骤，业务变更按路径选平台。发布脚本、依赖及关键平台适配层改动检查三端，定时任务每周全量编译。

合入 `main` 后，只有 `pubspec.lock`、Gradle 构建配置、Podfile 或 CMakeLists.txt 等缓存输入变化时，才会自动重跑 Check 预热三端缓存。只改工作流或检查脚本的 PR 仍会检查三端。单独升级 Flutter SDK 或更换缓存键时，可在 Actions → Check → Run workflow 选择 `main` 主动预热。

### 合并后清理

**每个项目/任务收尾前必须清理自己创建的所有临时 worktree**（包括并行子进程生成的工作区和临时分支）。先确认改动已完整合入当前任务分支且目标目录干净，再执行 `git worktree remove <工作区路径>` 并删除对应临时分支，最后运行 `git worktree prune`。严禁触碰其他任务或仍有未提交改动的工作区。

PR 合并后继续回收本任务工作区：T3 管理的工作区在对应任务结束且目录干净后从 T3 回收；手动创建的工作区先运行 `git -C <工作区路径> status --short` 检查，再用 `git worktree remove <工作区路径>`。有本地改动时保留工作区。

回到空闲的主工作区，按需执行以下命令。

```bash
git fetch --prune origin
git switch main
git merge --ff-only origin/main
bash tool/branches.sh           # 只列候选
bash tool/branches.sh --apply   # 再次核对、备份并删除本地候选
```

脚本只处理符合任务命名、已完整合入 `origin/main`、远端无同名分支、未被工作区占用的本地分支。跳过跟踪其他分支的任务，不改 stash。提交被变基、压缩或拣选后需要另行核对差异。恢复单条分支可用 `git fetch <脚本输出的备份路径> refs/heads/fix/shelf-sync:refs/heads/fix/shelf-sync`。

## 正式安装包

[Release Please](./.github/workflows/release-please.yml) 在 `main` 上管理发版 PR，合并后创建标签和 GitHub Release。[Release packages](./.github/workflows/packages.yml) 收到新标签后验证它位于主线、已有正式 Release 且与应用版本、发版清单一致。三端使用同一个提交构建。仅最后的发布任务持有写入 Release 的权限。临时包在 Actions 保留一天，安装包和符号文件不进入 Git。

### 首次配置 Android 签名

发行版使用专用且长期保管的签名密钥。请在安全位置备份密钥和密码，避免丢失后无法为已安装的版本提供更新。不要上传个人调试密钥，不要把私钥、密码或编码后的内容贴到聊天、工单和构建日志。

在仓库的 **Settings → Secrets and variables → Actions** 配置以下项目。仓库设置变更需要维护者明确授权。

| 类别 | 名称 | 用途 |
| --- | --- | --- |
| Secret | `ANDROID_KEYSTORE_BASE64` | 对整个正式密钥库文件做 Base64 编码 |
| Secret | `ANDROID_KEYSTORE_PASSWORD` | 密钥库密码 |
| Secret | `ANDROID_KEY_ALIAS` | 正式签名密钥别名 |
| Secret | `ANDROID_KEY_PASSWORD` | 该密钥的密码 |
| Variable | `ANDROID_CERT_SHA256` | 正式签名证书 SHA-256 指纹，可包含冒号 |
| Secret | `RELEASE_PLEASE_TOKEN` | 已有的发版机器人令牌，用于版本 PR 和创建 Release |

用 `keytool -list -v -keystore <正式密钥库> -alias <别名>` 在本机核对证书。不要把密码写在命令行。打包任务只在签名步骤解码密钥，并用 `apksigner verify` 对照预先登记的指纹。缺少配置、证书不匹配或使用调试证书都会阻止分发。详见 [Android 签名文档](https://developer.android.com/studio/publish/app-signing)。

### 发布与补发

- **自动发版**随新版本运行。只有文档、操作脚本和 CI 的提交不触发新版本。版本页和安装包分两步生成，发布完成以三个包和 `SHA256SUMS` 齐全为准。
- **补发已有版本**时，从 Actions → Release packages → Run workflow 选择 `main`，输入完整标签，如 `ark_novel-v1.13.0`。也可在得到发布授权后运行 `gh workflow run packages.yml --ref main -f tag=ark_novel-v1.13.0`。脚本来自当前主线，应用代码来自指定标签。
- **故障处理**先检查失败任务。下载失败可重跑相关任务。上传中断时，在临时包有效期内仅重跑失败的发布任务。已上传且 SHA-256 一致的文件会跳过，内容不同或无法校验的同名文件会阻止上传。重新编译可能改变文件摘要，切勿直接覆盖。
- **发布范围**为 Android arm64 APK、macOS 12+ Apple 芯片 DMG、Windows x64 便携 ZIP。Mac 使用本地临时签名，未配置 Developer ID 和公证。Windows 包保留完整运行目录，未配置代码签名。正式使用前还需分别在目标设备验证安装与升级。
- **第三方许可**随包保留项目和上游的 MIT 声明、字体与 OpenCC 许可，Android 额外包含 [Real-ESRGAN 的 BSD 许可](https://github.com/xinntao/Real-ESRGAN/blob/0573f32dd04a6ff9dbafff67df23f808dffc8811/LICENSE)。发布仅使用本项目的名称和构建，不转载上游安装包。

修改打包或清理逻辑后，在仓库根目录执行以下离线测试。

```bash
bash .github/scripts/test-pr-platforms.sh
bash .github/scripts/test-release-metadata.sh
bash .github/scripts/test-branches.sh
bash .github/scripts/test-build.sh
python3 -B -m unittest discover -s tool/release
```
