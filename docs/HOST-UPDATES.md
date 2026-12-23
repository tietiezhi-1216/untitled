# 软件本体更新面板

设置 → **软件更新**，与插件商店独立。显示运行中的 `CFBundleShortVersionString` / `CFBundleVersion`；只有非应用包开发环境缺少版本字段时才使用源码版本。设置保留“通用”和“权限管理”，不改变既有外观、插件或授权配置。主窗口底部提示条与菜单栏弹窗共用同一个更新模型，可直接显示更新状态并完成安装。

## 行为

- 手动检查：只在点击“检查更新”时请求发布列表；发现新版本后有匹配架构的 ZIP 与 `SHA256SUMS.txt` 时显示“下载并更新”，不会因手动检查自动开始下载。
- 后台检查与自动下载：仅对当前位于可写位置、非 App Translocation、相同 `com.untitled.app` 身份、Developer ID 签名且启用 Hardened Runtime 的已安装 `Untitled.app` 启用。应用启动后立即检查一次，之后在运行期间每 6 小时检查一次；检查失败在后台保持静默，不改变已有结果，也不显示错误提示。手动检查、开发构建、临时签名或不可自动更新的运行环境不启动后台轮询。
- 后台检查发现更高的正式宿主版本且发布同时具备匹配当前架构的 ZIP 与 `SHA256SUMS.txt` 时，自动在临时目录下载、校验 SHA-256、解压并验证候选包，准备好后保留在临时目录，不退出应用、不替换应用，也不自动安装。后台预下载每个时刻只允许一个任务；失败后不立即循环重试，等待下一次后台检查或用户点击“重试更新”。手动点击“重试更新”或“下载并更新”会在同一次操作中完成准备并继续安装。
- 手动检查发现新版本时不会自动下载；只有点击“下载并更新”才在同一次操作中开始下载、校验并安装。准备完成后，设置面板和主窗口底部提示条/菜单栏弹窗中的按钮变为“安装并重启”，一次点击直接使用已准备的更新进入备份、替换和重启，无需重新下载。
- 主窗口底部提示条与菜单栏弹窗在下载/准备中显示进度，准备好后显示“新版本 x.y.z 已就绪”和“安装并重启”，手动发现但尚未下载时显示“下载并更新”，失败时显示“重试更新”，不可自动安装时显示“前往下载”。更新说明与发布记录链接仍保留在设置面板。提示条不遮挡或替换应用内容，不单独发起网络请求。
- 默认只显示应用名、当前版本、检查按钮和一行结果；不展示渠道、检查时间、重复版本信息或长篇提示。只有发现新版本才出现操作入口与默认折叠的“更新说明”。底部保留一个发布记录链接。
- 检查或下载中可以点击“取消”请求取消并清理临时下载／解压目录；取消实际结束前不会积累新的检查或下载任务，迟到的已取消结果不发布。关闭设置面板或主窗口不再取消共享的后台检查、预下载或已准备更新；正常退出应用会取消后台任务并删除已准备在临时目录的更新。系统强制终止或崩溃时，临时目录留给系统清理；已准备更新不跨重启持久化，下次启动会重新后台检查并下载。
- 三段数字版本按数值比较，GitHub 的 Pre-release 和 Latest 标记均不参与比较。当前版本更高时显示“当前版本较新，无需更新”；相等时不提供更新；未知开发版本只提供发布记录。构建号用于显示，不作为同一发布版本的另一次更新。
- 只有发布列表中最高宿主版本高于当前版本且存在匹配当前 Mac 架构的本体资产时，才显示“下载并更新”或“前往下载”：
  - 发布同时包含匹配架构或 `universal` 的 ZIP 与同发布的 `SHA256SUMS.txt`、资产均为已上传且 URL 精确匹配该仓库标签，且当前运行的是可写位置上的 Developer ID 签名、Hardened Runtime 应用包时，允许自动准备并在下载或校验失败后显示“重试更新”，同时在设置面板旁边保留“前往下载”。
  - 缺少校验文件、只有 DMG、ZIP 超过大小上限，或当前为开发／临时签名构建、App Translocation、非 `Untitled.app` 或应用所在目录不可写时，仅显示“前往下载”，在默认浏览器打开该版本的 GitHub 发布页；后台检查与自动下载不会启动。
  - 后台检查触发自动下载准备；手动检查只有在点击“下载并更新”后才开始下载。准备好后点击“安装并重启”才会退出并替换应用；不会在仅下载或准备后自动退出。
- 发布记录不存在、网络失败、请求受限、来源不匹配或信息过大在手动检查时有明确提示，可手动重试。后台检查失败不会变成“已是最新版本”，也不会在失败后替换应用。若新的检查结果不再是同一发布版本，已准备好的旧临时更新会被清理。

## 应用内下载、校验与安装

后台自动准备和用户点击“下载并更新”共用同一准备流程，按阶段显示进度（下载百分比、校验、解压、验证签名、安装并重启），准备阶段可取消；只有用户点击“安装并重启”或“下载并更新/重试更新”后才进入暂存、替换和重启：

1. 在临时目录创建本次更新的独立工作目录，只下载该发布声明的 `SHA256SUMS.txt`（上限 **16 KiB**）和匹配当前架构的 ZIP（上限 **300 MiB**，来自发布元数据声明的大小）。后台自动准备只保留这一个工作目录；下一次检查替换版本、取消、安装失败、正常退出或对象释放时删除。
2. 严格解析 `SHA256SUMS.txt`：只接受单行 `<64 位小写十六进制 SHA-256>  <文件名>`，文件名必须与所选 ZIP 完全一致；拒绝额外行、其他文件名、损坏 UTF-8 和大小不符。
3. 流式计算 ZIP 的 SHA-256 并与校验文件比对；校验失败、大小不符、解压失败、目录结构异常或签名验证失败都会删除整个工作目录并停止安装。
4. 使用系统 `/usr/bin/ditto -x -k` 解压到工作目录的独立子目录，并要求解压结果恰好只包含一个常规目录 `Untitled.app`。不执行包内脚本或二进制。
5. 验证候选包：
   - `Contents/Info.plist` 的 `CFBundleIdentifier` 必须是 `com.untitled.app`、`CFBundleExecutable` 为 `Untitled`、`CFBundleShortVersionString` 与发布版本一致、`CFBundleVersion` 为数字；主可执行文件存在且可执行。
   - 使用 Security.framework 校验完整代码签名（所有架构、嵌套代码、严格校验、限制符号链接），要求指定要求为 Apple 锚定、同一 `com.untitled.app` 标识和与当前运行应用相同的 Developer ID Team ID（`certificate leaf[subject.OU]`），并校验签名信息中的标识、Team 与 Hardened Runtime 标志（`CS_RUNTIME`）。
   - 若系统提供 `/usr/bin/syspolicy_check`，额外执行 `syspolicy_check distribution` 作为分发校验。
6. 用户点击安装后，在应用同目录复制一份隐藏暂存包（`.Untitled-update-<UUID>.app`），并在用户 `~/Library/Application Support/Untitled/InstallBackups/` 保留当前版本的完整备份（`Untitled-<旧版本>-<随机后缀>.app`）；备份与暂存均使用 `ditto` 保留包结构和权限。已准备好的更新直接复用临时包，不再下载。
7. 通过宿主 `prepareForQuit` 停止功能并确认可以退出。若宿主拒绝退出（例如有未保存工作），立即删除暂存和备份、清理更新工作目录，并显示提示，不替换应用。
8. 启动独立 `/bin/sh` helper（不依赖应用进程存活）等待当前进程退出（最多 60 秒）。退出后 helper 将旧应用包重命名为同目录隐藏位移目录、将暂存包移动到原路径并调用 `/usr/bin/open -n` 启动新版本：
   - 启动成功：删除位移目录和原更新工作目录；当前版本完整备份保留在 `InstallBackups`。
   - 启动失败或移动失败：恢复位移目录到原路径并尝试重新打开旧版本，清理暂存与工作目录后退出；旧版本备份仍保留。
   - 当前进程超过时限仍未退出：不替换应用，删除暂存和工作目录后退出。
9. 如果宿主已为退出停止功能但 helper 启动失败，会通知宿主恢复快捷键注册和功能事件状态，并显示失败提示。

当前运行应用只有在是 `Untitled.app` 常规目录、非 App Translocation、包身份匹配、可写位置且有 Apple Developer ID 签名与 Hardened Runtime 时才提供自动更新；开发构建、临时签名构建、来自磁盘映像或下载目录的受限运行环境都退回“前往下载”。不修改系统代理、TCC、Keychain、插件配置、听写／截图历史或用户文档；仅替换应用包并保留上述旧版备份，成功安装或退出时清理临时预下载目录。

## 发布来源与包命名

使用 `HostInfo.repository` 对应的公共 GitHub 仓库，手动调用：

```text
GET https://api.github.com/repos/<owner>/<repo>/releases?per_page=100&page=1
Accept: application/vnd.github+json
X-GitHub-Api-Version: 2022-11-28
```

使用独立 ephemeral URLSession，不携带认证、cookie、设备标识、插件列表或用户内容，不使用本机 `gh` 凭据；元数据请求不跟随 HTTP 重定向，不改变 TLS 默认验证。返回地址必须仍是原 API 地址；跳过草稿（`draft`）、`plugin-*` 插件发布与非三段数字标签，对合法非草稿宿主标签校验发布页精确属于该仓库与对应标签，并按三段数字版本号选出最高版本（同版本优先选择适合本机架构的安装包）。

安装包元数据仅接受 `uploaded`、非空且下载 URL 精确匹配同一仓库/标签的资产。支持：

```text
Untitled-macOS-arm64-v1.2.3.zip
Untitled-macOS-x86_64-v1.2.3.zip
Untitled-macOS-universal-v1.2.3.zip
```

也支持 `.dmg`；不带 `v` 的合法 `1.2.3` 标签使用相应同名文件。`universal` 可用于两种架构。其它名称、其它仓库、旧身份包、插件 ZIP 或仅有源码的发布不显示为本体下载入口。应用内自动安装只接受 ZIP，并要求发布同时声明同标签的 `SHA256SUMS.txt`（`uploaded`、非空、不超过 16 KiB、URL 精确匹配 `https://github.com/<owner>/<repo>/releases/download/<tag>/SHA256SUMS.txt`）；`dmg` 或缺失校验文件仍只提供发布页入口。

下载校验文件与 ZIP 时仅允许 HTTPS 从 `github.com` 的精确资产地址重定向到 GitHub 内容分发域名（`github.com` 或 `*.githubusercontent.com`，最多 5 次，禁止降级和非 HTTPS，不携带凭据）；最终响应必须是 200。这里不访问其它域名，不执行发布包内任何内容。

版本在公开资产上传后可被更新面板识别。发行包须通过签名与公证验证，参见 [开发说明](DEVELOPMENT.md#github-自动发布)。

## 资源与验证

- 应用级共享模型只持有一个后台检查循环、一个检查任务和一个下载／安装任务；取消也必须完成清理才允许再检查或下载。空闲时不运行网络任务或文件任务；后台只保留一个每 6 小时唤醒的休眠任务，不轮询、不使用系统定时器。后台准备完成后只有一个临时更新工作目录，正常退出和对象释放会清理；安装成功后由 helper 清理。手动检查/下载与后台共用互斥状态，准备中不并发检查或重复下载。
- 元数据请求超时 20 秒、总资源超时 25 秒，响应体最多 4 MiB（所有分页合计，每页 100 条，最多 20 页），流式读入，未知长度也执行上限；解码前再次检查。单个宿主条目最多 256 个资产；保留的说明最多 16 KiB UTF-8、标题最多 320 字节，并保持有效 UTF-8。说明按纯文本显示，不加载远程图片或执行嵌入内容。
- 下载请求超时 30 秒、总资源超时 10 分钟，不等待网络恢复，不自动重试下载；后台检查间隔 6 小时，单次检查仍受 20 秒请求超时、25 秒总资源超时与 4 MiB 元数据上限约束。校验文件上限 16 KiB、ZIP 上限 300 MiB，下载后严格核对元数据声明大小并流式计算 SHA-256。后台预下载会在临时目录同时保留 ZIP 与解压后的候选应用，磁盘开销不超过本次 ZIP 与解压包之和（受 300 MiB ZIP 上限约束），不常驻内存；更新工作目录、暂存包与解压目录均使用唯一名称并在成功安装、取消、失败、退出或对象释放时清理；备份最多随每次成功更新在新版本下增加一份旧版本副本，不自动删除用户目录中的历史备份。
- 离线回归使用 fake HTTP／下载器／解压器／验证器／安装器及隔离临时目录，覆盖惰性、串行分页、取消排空、迟到结果、错误、按版本号选最高版（含预发布与正式版共存、忽略草稿和插件发布）、禁止降级、架构／本体包筛选、来源拒绝、正文预算、ZIP 与校验资产筛选、下载进度、校验文件和 SHA-256 拒绝、大小不符、解压／验证失败清理、退出阻断与安装失败恢复、取消下载清理、旧包备份与暂存、真实 `/bin/sh` helper 的成功替换／备份保留／启动失败回滚与工作目录清理、后台检查立即运行与间隔、不可用运行环境不启动后台检查、后台自动准备但不自动安装、一键安装复用已准备更新、下载失败后重试、取消后台准备、新版本报告清理旧准备、退出清理与无保留环。不创建或显示真实窗口，不操作真实鼠标、焦点、音频或系统权限。
- 可选公开下载校验：`UNTITLED_HOST_UPDATE_NETWORK_TEST=1 swift test --no-parallel --filter publishedReleasesCanBeCheckedByVersionNumberWithoutDownloadingAnApplication` 只读取元数据，不下载应用。
- 可选真实下载／校验（不安装）：`UNTITLED_HOST_UPDATE_DOWNLOAD_TEST=1 swift test --no-parallel --filter publishedHostReleaseDownloadsVerifiesAndValidatesWithoutInstalling`，会下载公开最新宿主 ZIP、校验 SHA-256、解压并验证 Developer ID／Hardened Runtime／分发校验；默认跳过。
- 可选本机 Developer ID 应用上下文校验：`UNTITLED_HOST_UPDATE_LOCAL_APP=/Applications/Untitled.app swift test --no-parallel --filter installedDeveloperIDAppExposesAutomaticUpdateContext`；默认跳过。

响应字节预算、流式下载和流式哈希不等于整个进程的内存峰值。受控负载下的完整应用 CPU、physical footprint、GPU、I/O 峰值与十轮真实设置窗口启闭回收尚未测，不凭编译、fake 测试或短时离屏渲染宣称性能合格。首次引入本功能时，已用真实公开的 0.22.3 发布包验证下载、SHA-256、解压与签名校验，并用隔离临时目录验证 helper 替换与回滚；从已安装的 0.23.0 自动升级到下一公开版本的完整应用内替换／重启仍需在下一次发布后实际观察。完整 Swift Package / Xcode / Release 构建结果与本机安装记录按本次实际 CI、交付回执另行说明。

参考：[GitHub releases API](https://docs.github.com/en/rest/releases/releases#list-releases)、[API 请求次数限制](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api#about-rate-limits)、[Apple Code Signing Guide](https://developer.apple.com/library/archive/documentation/Security/Conceptual/CodeSigningGuide/Introduction/Introduction.html)。
