# ClipShelf 维护指南

适用于整个仓库。先读 [README](README.md) 了解用户操作、权限和数据边界，再看 `git status -sb` 和 `git log -5 --oneline`。版本号和构建号以 `Resources/Info.plist` 为准。不要用旧安装包的文件名判断源码版本。

## 从哪里改

源码在 `Sources/ClipShelf/`。应用用 AppKit 管理菜单栏、窗口和事件，用 SwiftUI 绘制面板。

| 要改的行为 | 入口 |
| --- | --- |
| 单实例、快捷键呼出、窗口焦点、返回原应用 | `App.swift` 的 `ClipApp`，重点看 `show`、`checkPanelFocus`、`hide` 和 `use` |
| 解锁、采集、筛选、置顶、清理、OCR 回写 | `Model.swift` 的 `@MainActor Shelf`，由 `ClipApp.poll` 调用 `tick` |
| 剪贴板格式与敏感标记、缩略图、Vision、全局热键 | `System.swift` 的 `PasteboardIO`、`ThumbnailCache`、`Imaging`、`HotKey` |
| 密文、密钥、去重与占用统计、指纹绑定 | `Vault.swift` 的 `Vault`、`KeyStore` 和 `TouchUnlock.swift` 的 `TouchEnvelope`、`TouchUnlock` |
| 操作文案、自动粘贴时机 | `Paste.swift` 的 `ShelfAction`、`PasteDelivery.run` |
| 页面、预览、材质、位置和时间显示 | `Views.swift`、`PanelLayout.swift` |

## 需要保留的行为

- **只在空目录初始化历史库**。随机密钥保存在本机登录钥匙串，关闭同步，无需另设主密码。历史内容和元数据先用 AES-GCM 加密再写盘，临时文件也只接收密文。库头或密钥异常时停止写入，单条损坏时跳过并保留原文件。改动 `vault.v1`、`touch-id.v1`、`<UUID>.clip` 的 Codable 结构、认证数据、Bundle ID 或钥匙串服务名时，先设计迁移并用旧格式样本验证。
- **收起面板后仍可记录**。已有库在应用启动或「暂停并锁定」后需要用户主动解锁。Touch ID 封装同一把登录钥匙串密钥，取消验证保持锁定，恢复由用户主动选择。锁屏、睡眠、切换用户只收起面板并取消待粘贴操作。保留 `epoch` 对迟到的认证和 OCR 回调的检查，以及 `seen` 对暂停期间内容和自身写入的过滤。
- **默认保留 30 天，置顶项受保护**。所有模式均不设条数、总容量或单条大小上限。有限期限只按时间清理，「永不清理」不自动删除记录。按已加载记录的密文文件大小统计占用，新增、去重、置顶、OCR 回写和删除成功后同步更新，锁定时清空统计。删除文件历史只删记录，保留原文件。
- **历史、设置、锁定页都用普通窗口层级**。失焦或离开当前桌面时用 `hide(restore: false)`，避免抢回焦点。等 AppKit 完成焦点交接后再判断，豁免自己的弹窗和认证。用 `PanelPresentation.id` 防止旧回调关闭刚重开的面板。短暂的粘贴失败提示有独立窗口。
- **主按钮文案跟随自动粘贴开关**，辅助功能授权单独判断，⌘C 始终只复制。等原应用稳定回到前台且修饰键松开，发送前复查剪贴板版本和目标，最多发一次 ⌘V。切到第三个应用、剪贴板变化或重开面板时放弃发送。系统无法确认目标是否收到，勿自动重试。
- **默认 ⌃⇧V，保留自定义快捷键**。单击立即预览，双击只执行一次。切换选中项时复用筛选结果和缩略图。默认跟随系统外观，100% 不透明度仍保留系统材质。列表用固定时间，避免每秒刷新。「暂停并锁定」留在菜单栏和设置。

## 安全验证

需要 macOS 26+、Swift 6.2+ 和 macOS 26+ SDK，`Tools/compile` 使用 Swift 5 语言模式。

- 运行 `./test.sh`。`Tests/Checks.swift` 是独立检查程序，`Package.swift` 没有测试目标。新增测试依赖的源文件要加入 `test.sh` 的编译列表。脚本不编译 `App.swift` 或 `Views.swift`，改动窗口或界面后还要运行 `./build.sh`。
- 自动化测试使用虚构内容、临时目录、内存 `KeyStore` 和注入的 `ClipboardClient`，捕获按键事件。不要读取真实历史、改动登录钥匙串、向前台应用发送测试按键，或在日志和截图中暴露剪贴板内容。
- `./build.sh` 会写入同级 `../ClipShelf-Releases/ClipShelf.app`。多个同级工作副本共用这个位置。`./package.sh` 直接打包该位置已有的应用，不重新编译，也不查找版本子目录。验证时可用下面的隔离流程，避免覆盖日常使用的副本。

在仓库根目录运行。`git checkout-index` 导出当前暂存区快照，包含已跟踪且未改动的文件。先用 `git diff --stat` 和 `git diff --cached --stat` 确认待测修改已暂存，未暂存的修改不会参与验证。

```sh
(
  set -eu
  scratch=$(mktemp -d)
  mkdir "$scratch/ClipShelf"
  git checkout-index --all --prefix="$scratch/ClipShelf/"
  cd "$scratch/ClipShelf"
  ./test.sh
  ./build.sh
  ./package.sh
  cd ../ClipShelf-Releases
  shasum -a 256 -c ./*.zip.sha256
  printf '%s\n' "$PWD"
)
```

## 发布与交接

- 发布前用 `cmp Resources/Info.plist ../ClipShelf-Releases/ClipShelf.app/Contents/Info.plist` 比较配置，核对 `CFBundleShortVersionString` 和 `CFBundleVersion`。同版本重新编译也要重新打包并校验。默认构建按本机架构进行 ad hoc 签名，未公证。GitHub 保留源码和文档，应用、归档、校验和、签名材料和历史库留在本机。
- 变更用户可见行为时同步 README，变更维护流程或关键约束时同步本文件。交接时分开列出自动检查、实机验证和未测项，注明本地提交及远端同步情况。

### 实机回归清单

脚本无法验证系统弹窗和跨应用焦点。按改动范围在独立测试账户中用虚构内容检查以下场景。

| 操作 | 预期 |
| --- | --- |
| 首次启动、绑定 Touch ID、重启、取消解锁、主动选择钥匙串恢复 | 取消后仍锁定，恢复后能读回原记录 |
| 锁屏或睡眠后返回，再主动暂停、复制、解锁 | 唤醒后继续记录，暂停期间的内容不补录 |
| 分别从三个页面切到其他应用或桌面，再快速呼出 | 旧面板收起，新面板保持可见，应用内确认框和认证能完成 |
| 在文本编辑器用回车或 ⌘1 粘贴，再试切走、改写剪贴板或重开面板 | 正常只插入一次，中断后不误贴，关闭自动粘贴时只复制 |
| 复制文本、图片和多个文件，搜索、单击预览、切换深浅色和不透明度 | 结果和预览对应，切换选择无明显等待，两种外观下文字均清晰 |
