# Untitled · Agent 开发约定

Untitled 是由用户通过 agents 持续定制的原生 macOS 软件。功能以可选择、可安装、可共享和可二次开发的插件提供；宿主承担插件安装、界面组合、配置、权限和生命周期。需求没有预设的功能类别限制。

## 入口

- 插件开发、调试与打包：先读 [.agents/skills/untitled-plugin-development/SKILL.md](.agents/skills/untitled-plugin-development/SKILL.md)。这是随仓库分发的项目 skill。
- [Plugins/README.md](Plugins/README.md)：清单、UI 槽位、provider、默认动作和包格式。
- [CONTRIBUTING.md](CONTRIBUTING.md)：接收插件、独立分发、许可证和二次开发规则。
- [docs/PERMISSIONS.md](docs/PERMISSIONS.md)：权限及完全接管的实现要求。
- [docs/PERFORMANCE.md](docs/PERFORMANCE.md)：每个插件的性能预算、内存 / CPU / GPU / I/O 排查与回归验证。
- [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)：构建、签名、界面约定及平台验证。

## 技术边界

- 只支持 macOS。Swift 6、SwiftUI / AppKit，部署最低 macOS 14；较新 API 保留相应 availability 检查。开发和打包使用所选工具链的 macOS 26 或更新的 SDK，并校验产物实际链接的版本。不增加其他系统适配层。
- 清单在 `Plugins/<slug>/`；通用清单模型在 `Sources/UntitledPluginSDK/`，宿主存储和系统接口在 `Sources/Untitled/`，内置模块只在 `Sources/Untitled/App/PluginComposition.swift` 组装。
- 原生插件的源码、资源和专用工具归 `Plugins/<slug>/`。插件注册自己的视图、动作、状态与生命周期；宿主只做通用调度和系统能力授权，不按插件 ID 硬编码页面、操作或启停逻辑。见 [宿主与插件边界](docs/PLUGIN-BOUNDARY.md)。
- 当前 ZIP 是声明式包，仅允许根目录 `manifest.json`、`README.md`、`LICENSE`。新增原生能力随宿主编译。任意代码加载、agent 执行器及完全接管是独立的运行时工作，未实现时不得宣称可用。
- 命令行与 Xcode 构建均不启用 App Sandbox，保留系统授权与 Hardened Runtime。系统能力通过统一 driver 和绑定插件身份的客户端接入。
- 原生 provider 同进程运行；权限声明是宿主接口约束，不是对恶意原生代码的隔离沙盒。共享与独立分发不代表自动获得系统权限。

## 实现与兼容

- 开始前看 `git status --short`。保留已有未提交改动，不用 reset、clean 或整文件回退覆盖其他工作。
- 产品、Swift package、应用 target / scheme 和可执行文件统一为 `Untitled`，内部 Swift 模块用 `Untitled` 前缀，仓库名 `untitled`，工程 `Untitled.xcodeproj`。应用命名空间 `com.untitled.app`，内置插件 `com.untitled.*`，环境变量 `UNTITLED_*`；不新增旧命名别名。历史身份仅用于显式的数据迁移与驱动清理，规则见 [迁移说明](docs/IDENTITY-MIGRATION.md)。
- 新插件使用自己的命名空间；fork 独立分发时换插件 ID，保留作者与许可。版本、模板 ID、命令 ID 稳定，升级不重置用户配置。
- 安装、启用、打开界面不自动启动采集、远端控制、安装 helper 或申请整套权限。长任务可取消；禁用、卸载和退出释放自身热键、监听、连接与任务。
- Swift 6 的 actor 和 Sendable 问题按真实所有权解决，不靠普遍添加 `@unchecked Sendable` 或忽略错误。
- 密钥放 Keychain；源码、清单、包和日志不含个人路径、配对信息或用户内容。错误提供恢复路径，输出与配置有原子替换或等效的失败保护。
- Xcode 直接链接同一 Swift Package 组合产品；新增 App 源码放入其所属 target，不在 Xcode 重复加入。独立实验输入法 target 仍需同步工程。新增字段、动作、权限同步 Swift 校验、JSON Schema、说明和相关验证。
- 每个插件都检查空闲与停用后的开销；高内存、模型、图像、音视频、批处理等路径先定义输入、并发、缓存和队列预算，测量基线、峰值与释放后的多轮趋势。无界增长、停用后持续工作等回归先修复；未测指标明确标注，不凭编译或单元测试宣称性能合格。具体工具与复现记录见性能规范。

## 界面与插件介绍

- 宿主和插件的界面图标统一使用 Apple SF Symbols，通过 SwiftUI 的 `Image(systemName:)`、`Label(_:systemImage:)` 或 AppKit 的 `NSImage(systemSymbolName:accessibilityDescription:)` 显示。使用最低支持系统可用的符号，新增符号需要提供适用于 macOS 14 的系统符号回退。
- 商店、插件简介和 README 用文字介绍功能。禁止添加宣传图、装饰插画、图片徽章、自制界面图标或清单中的内嵌图片。截图、录屏、贴图等功能可以显示用户实际操作的内容。
- Dock 和 Finder 使用独立的应用品牌图标。应用品牌图标与界面符号的使用范围见 [Apple SF Symbols 指南](https://developer.apple.com/design/human-interface-guidelines/sf-symbols)。

## 分支、自动 PR、合并与发布

- 默认交付流程为 **拉取最新主线并创建独立 worktree → 开发、验证及提交 → 推送并经受保护 PR 合并 → 自动签名和独立发布有新版本的产品 → 验证公开下载 → 归档交付记录并移除任务 worktree → 同步本地 main**。这是正常开发任务的持续授权。用户要求只改本地或暂停时，按其范围保留现场。需要暂缓发布的产品改动留在 Draft 或带 `no-automerge` 的 PR。
- 每项任务先 `git fetch origin`，从最新 `origin/main` 创建独立分支 `agent/<task>` 和工作树 `<项目主检出>/.worktrees/<task>/`，兼容已有 `codex/<task>`。`.worktrees/` 不纳入版本控制，不保留常驻 `.worktrees/main/`。新任务不在主检出、项目同级目录或 `/tmp` 开发。记录本任务路径、分支和 main 工作区位置，只暂存、提交并推送本任务改动；不直接推送 main、force-push、关闭保护或使用管理员绕过。
- 推送前在干净、已同步的本地 `main` 检出串行试合和构建；不提交试合，不安装或运行任务产物。没有干净 `main` 检出时临时使用项目内 `.worktrees/<task>-integration/`，不切换有其他工作的主检出。结束试合再走受保护 PR。
- 完成必要验证并提交本任务改动后，从 main 工作区运行 `python3 <任务worktree>/scripts/deliver-agent-task.py --worktree <任务worktree> --body-file <PR说明.md>`。说明实际行为、验证及未验收项。收尾命令使用本机 `gh` 登录推送、创建 PR、登记受保护自动合并，随后验证合并和发布，保存交付记录。已有 PR 用 `--pr` 恢复。工具托管的 worktree 使用 `--keep-worktree`，交付验证后通过原工具归档，再同步本地 main。
- GitHub 对同仓库、有写权限作者的 Agent 分支提供自动 PR 兜底；只处理已登记的 PR，不接管旧 PR 或 fork。CI 只读运行；自托管构建仅允许同仓库 `OWNER` / `MEMBER` / `COLLABORATOR` PR，fork 和外部 PR 在自托管 `verify` 直接跳过；有写权限的编排工作流只运行受保护 `main` 的代码，不检出或执行 PR 代码。受信任构建缓存只对通过该守卫的同仓库可信 PR、发布验证和所有者手动派发开放；fork 和外部 PR 不运行、不接触 Runner 或缓存。Agent 分支 push 由独立轻量 `Agent branch signal` 工作流触发 PR 兜底，不产生 `verify` 检查。
- `verify` 等必需检查通过且无冲突才会合并；基线落后时正常合入 `main` 后重跑检查。失败不伪造成功，冲突不强合。需要暂停时设为 Draft 或添加 `no-automerge` 标签。
- 自动合并后核对 PR 确为 `MERGED`、目标为 main，记录合并提交并确认它已进入最新 `origin/main`。仅推送、排队或 CI 通过不能报告“已合并”；Squash 后也不能仅凭原功能提交是否为 main 祖先判断交付。失败或冲突时保留 worktree，报告阻塞，不进入清理。
- 仓库 Actions 变量 `UNTITLED_AUTO_RELEASES_ENABLED` 默认设为 `true`。每次 PR 合入受保护 main 后，`Untitled release` 按准确的合并 SHA 生成 [独立发布计划](docs/DEVELOPMENT.md#独立发布宿主与插件)，计划中有新版本时对同一 SHA 重跑只读 CI。macOS CI 和宿主构建签名使用仓库 self-hosted 运行器 `untitled-mac`（标签 `self-hosted`、`macOS`、`ARM64`、`untitled-mac`），发布计划、插件打包、Agent PR 自动化和 Release 上传验证使用 GitHub 托管的 `ubuntu-latest`。签名凭据由受保护的 `release` 环境提供。
- 宿主原生或随宿主编译的能力变更时递增宿主版本和构建号，同步 `HostInfo.version`，并在 `Resources/UpdateLog.json` 追加本次更新日志（仅保留最新 100 条，运行 `python3 scripts/update-log.py --check`），发布 `v<宿主版本>` 和应用 ZIP。宿主自动用 Developer ID 签名，正式版另完成 Apple 公证，Release 标明渠道。声明式插件包有变更时递增该插件的清单版本并发布独立 ZIP，同仓插件用 `plugin-<slug>-v<版本>`，独立仓库使用自己的标签。需要新宿主能力的插件声明最低兼容版本，流水线验证已公开的兼容宿主。纯文档和流程改动按空发布计划交付。
- 流水线验证 Release 已公开，并从公开链接下载资产核对 SHA-256。本机 Agent 收尾时再次核对对应标签、版本、下载与 SHA-256，按本机应用交付规则完成验收，再保存产物和交付记录。确认任务 worktree 已交付、干净且没有会话继续使用后，归档必要记录与产物，再从 worktree 外用普通 `git worktree remove` 移除自行创建的工作树，不用 `--force`，不动别的任务。推送、合并、发布或归档受阻时保留现场并说明原因。
- 在干净、确实检出 `main` 的工作区执行 `git pull --ff-only origin main`，核对与最新 `origin/main` 一致。优先用已有的干净 `main` 检出；没有时，仅在集成或收尾需要时临时创建项目内的 `main` 工作树，用完确认干净后从目录外移除。保留 `main` 分支，不切换有并行改动的主检出。交付分别核对源码、发布资产、本机安装及真机验证。
- 配置、权限、事件安全边界和恢复流程见 [Agent 自动交付](docs/AGENT-WORKFLOW.md)。

## 本机应用交付

- 修改宿主原生代码或随宿主编译的插件功能，或用户明确要求更新已安装的宿主时，在相关验证通过后默认替换本机 `/Applications/Untitled.app`，从该路径重启并核对正在运行的是新构建。`dist/` 是构建暂存，不以生成包、打开副本或合并源码代替安装。纯文档、仅声明式插件改动，以及用户明确要求不安装或只做预览时，不自动替换宿主。
- 按 [本机安装与回退](docs/DEVELOPMENT.md#本机安装与回退)核对路径、应用身份、版本和签名，保留完整旧包，正常退出后可回退地替换。不强退，不清除用户数据或权限。若不能沿用现有签名，先说明影响并取得用户确认，不静默用临时签名覆盖证书签名的应用；安装受阻时保留旧版并报告。
- 本机只安装和运行 `/Applications/Untitled.app`。`dist/` 仅用于构建签名与校验，不启动预览副本；安装串行并以确切合并提交和已验证产物为准，临时回退包在成功启动后立即删除。本机安装由开发机执行。公开发布及插件目录更新依据独立发布流程。驱动安装和需要实际输入的功能由用户验收。交付记录源码合并、Release 链接、安装版本和运行路径。

## 验证与发布

```bash
swift build
python3 scripts/update-log.py --check
./scripts/build-app.sh debug
python3 scripts/package-plugins.py --tag v0.10.0
```

仓库不保留自动化测试代码、测试目标或 CI 测试步骤。按改动完成必要的构建、签名、发布流程与人工验收；不把编译通过当成真机功能验收通过。只在相关改动、失败或未解决疑虑存在时扩大检查范围。

修改 `Resources/Brand/AppIcon.png` 后执行 `scripts/build-icon.sh`，同步 Xcode 使用的 `Resources/AppIcon.icns`。选定图形是黑白「裂变」，来源见 [品牌说明](docs/BRANDING.md)。

宿主和插件按[版本规范](docs/VERSIONING.md)各自递增三段数字；宿主构建号独立递增，插件最低宿主版本不跟随宿主发行号。预览与正式渠道分开，不重用已发布标签或资产。插件 ZIP 打包默认只写 `dist/`，对应资产实际发布后才更新在线目录。报告真实完成的检查，不把编译通过当成真机跨设备验收通过。
