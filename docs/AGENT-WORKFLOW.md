# Agent 合并与发布

默认流程为 **拉取主线并在项目内创建 worktree → 开发、验证、提交和推送 → 经受保护 PR 合并并验证 → 完成必要发布 → 归档交付并移除任务 worktree → 同步本地 main**。用户明确要求只改本地、暂停或不发布时，按其范围保留工作现场。

宿主原生改动（含随宿主编译的插件实现）仍需按 [本机安装与回退](DEVELOPMENT.md#本机安装与回退)验证 `/Applications/Untitled.app`。源码合并、公开发布和本机安装分别核对。

## 开发与交付

1. **拉取最新代码并创建 worktree。** 开始前先检查主目录状态，保留已有工作；执行 `git fetch origin`，以最新 `origin/main` 创建本任务唯一的 `agent/<task>` 分支和独立 worktree，兼容已有 `codex/<task>`。无论主目录是否干净都使用独立 worktree，不在主目录直接开发。每个项目把任务工作树集中在自己的主检出下：`.worktrees/<task>/`，不要散放在项目同级目录或 `/tmp`。`.worktrees/` 由根 `.gitignore` 忽略；`<task>` 使用小写短横线命名，不建常驻 `.worktrees/main/`。若工具不能指定项目内路径，新任务用普通 Git 创建；已有托管工作树仍由原工具管理，不擅自移动。记录本任务路径 / 分支、起始提交和 main 工作区位置。从仓库主检出执行，示例名称换成本任务名称：

   ```bash
   set -e
   git fetch origin
   REPO_ROOT="$(git rev-parse --show-toplevel)"
   TASK_BRANCH='agent/my-task'
   TASK_WORKTREE="$REPO_ROOT/.worktrees/my-task"
   git worktree add -b "$TASK_BRANCH" "$TASK_WORKTREE" origin/main
   ```

2. **只在本任务 worktree 开发、验证并提交。** 先运行相关验证，检查暂存差异，只提交属于本任务的改动。准备 Markdown PR 说明，记录需求、行为、真实检查结果、风险和未验收项，不含个人路径或凭据。不要暂存主目录 / 其他任务的修改，也不 reset、clean 或 force-push。

3. **推送任务分支并等待交付。** 从实际检出 `main` 的干净工作区运行收尾命令。优先使用已有检出，仅在本地 `main` 尚未检出、确需集成或运行收尾命令时，从主检出执行 `git worktree add .worktrees/my-task-integration main` 临时检出；不切换有并行改动的主检出。收尾命令推送任务分支、创建或复用 PR，并按准确的 head SHA 登记自动合并。不直接推送 `main`；只提交到本地或只推送分支都不算交付完成。举例中的路径用本任务记录替换。

   ```bash
   python3 "$TASK_WORKTREE/scripts/deliver-agent-task.py" \
     --worktree "$TASK_WORKTREE" --body-file /path/to/pr-description.md
   ```

   PR 已建成时，使用 `--pr <编号>` 代替 `--body-file` 来恢复等待。默认等待 45 分钟，可用 `--wait-minutes` 调整。遇到 Draft、暂停标签、冲突、失败检查或发布阻塞时，命令报出相应的 PR 或 Actions 链接，并保留 worktree。新版本的正式发布只在明确满足相应渠道条件后进行。

4. **核对合并和独立发布。** 收尾命令要求 PR 已是 `MERGED`、目标为 main，且 GitHub 报告的合并提交已进入 `origin/main`。自动发布按该 SHA 计划宿主和插件各自的版本。计划中有新版本时重跑 CI，签名待发布的宿主，分别发包。收尾命令实际下载相应的独立 ZIP 和 `SHA256SUMS.txt`，核对标签提交与 SHA-256。纯流程、文档或目录条目的改动按空发布计划交付。宿主发行及签名配置见 [独立发布宿主与插件](DEVELOPMENT.md#独立发布宿主与插件)。

5. **归档交付、移除任务 worktree 并同步 main。** 确认任务交付通过、工作树没有未提交或未跟踪的工作，也没有其他会话继续使用；另核对被忽略的文件，先保存要保留的产物。对直接由 Git 创建的任务 worktree，收尾命令在 Git common directory 下的 `untitled-delivery/` 保存 PR、合并提交、发布记录及已有的 `dist/`，再从任务目录外执行普通的 `git worktree remove` 和 `git pull --ff-only origin main`。代码保存在 Git 历史和 PR 中，不另存一份整个检出目录。工具托管的 worktree 则用 `--keep-worktree` 先保留现场，通过原工具归档任务附件和工作区，再快进并核对本地 main。若有宿主发行，须先核对本机安装和启动。推送失败、PR 未合并、发布未完成或工作树有未保存内容时，不强制清理，保留任务现场并报告阻塞。本任务临时创建的 `main` 检出用完后，确认干净、无须保留的产物且无会话使用，再从目录外执行 `git worktree remove`。只移除临时检出，不删 `main` 分支、主检出或其他任务的工作树。

## GitHub 兜底

`.github/workflows/agent-pr.yml` 在默认分支监听 `macOS CI` / `Agent branch signal` 的 requested / completed、PR 元数据事件，并每 10 分钟补偿一次。它可以为正常推送漏建的 Agent PR 补齐自动交付；不是仅靠 Agent 记住命令。

自动创建仅限：

- 同仓库 `agent/*` 或 `codex/*` 分支，推送者当前有 write / maintain / admin 权限；
- 事件的 workflow ID 和路径确为本仓库 `ci.yml`，head repository 与当前仓库一致；
- 分支当前 SHA 与事件一致，且相对 main 确有新提交；
- 目标为 main，不是 Draft，也未添加 `no-automerge`。

定时和 PR 元数据事件只协调已登记 `agent-automerge` 的 PR，不批量接管历史 PR、普通人工分支或 fork。不同事件被串行协调，重复事件不重复创建 PR。GitHub 并发事件可能合并等待队列；Agent 收尾脚本是主路径，定时协调补偿已登记 PR。

编排为等待中的 PR 登记 GitHub auto-merge；当当前 SHA 的既定 CI 全绿、无在途 / 失败检查、基线最新且 GitHub 判定 clean 时，用带精确 SHA 的普通 Squash 合并接口完成落地，避免只排队不合并。此接口仍由受保护 main 判定，要求 `verify`、分支最新、无冲突及所有其他配置的规则；不使用管理员或强制绕过。检查失败不自动重跑来掩盖；冲突原样保留。落后基线且本 head 的 CI 已成功、没有仍运行或失败检查时，使用带 `expected_head_sha` 的正常 update-branch 合入 main，再检查新 SHA；不 force-push 或丢弃本分支提交。新 head 会重新接受完整 CI。

## Token 与事件边界

- 编排使用短期 `GITHUB_TOKEN`，不新增 PAT、复制本机 OAuth token 或读取发布 / 签名秘密。read-scoped token 的仓库元数据可能省略管理级合并设置，不能把字段缺失误判为关闭，也不为此扩大到管理员权限；实际登记 / 合并 API 始终按服务端设置和保护规则判定。
- 编排的 write 权限只在独立 job。`workflow_run` / `pull_request_target` **只检出受保护 main 的 `.github/scripts`**；不检出 head / merge ref，不执行提交消息或分支字符串，不下载 PR 产物 / 缓存，不运行 PR 的脚本。
- CI 仍只有 `contents: read`。打包和 Xcode 构建不会获得编排的 write token。
- GitHub 当前对 token 创建的 PR 可能将 CI 置于 approval-required。编排只批准已登记、受信任同仓库 PR 的准确 head 上、本仓库既定 CI workflow 的 `action_required` run；不批准 fork、部署 environment 或 PR review，不伪造检查。
- GitHub token 产生的 push 通常不会再触发 push 工作流。因此正常 update-branch 后显式 `workflow_dispatch` 只读 CI；该事件是 GitHub 明确支持的例外，新 run 绑定更新后的分支 SHA。普通 Agent 用本机 `gh` 建 PR 则正常触发 PR CI，无需此兜底。
- `macOS CI` 在 `pull_request` 上执行一次完整构建；更新提交、关闭或合并 PR 时由并发组取消旧运行。只有同仓库且作者为 `OWNER`、`MEMBER` 或 `COLLABORATOR` 的 PR 会在自托管运行器执行；通过守卫的可信 PR 与发布验证共用受信任构建缓存，fork PR 和外部 PR 的 `verify` 直接跳过，不运行其代码，也不接触发布缓存。Agent 分支 push 只触发独立的 `Agent branch signal` 轻量工作流（Ubuntu 空运行）以保留 PR 兜底，不占用 macOS 运行器，也不会产生可满足 `verify` 必需检查的状态；`main` 不再保留重复的 push CI。`Untitled release` 监听 main 的 push，PR 编排也会为受保护合并补发指向准确合并 SHA 的事件；同一次发布中的只读 `verify-release` 在合并 SHA 上唯一执行构建并归档应用，签名任务优先复用同一自托管运行器检出目录外的校验和校验归档，缺失时回退读取同次运行产物。仓库 Actions 变量 `UNTITLED_AUTO_RELEASES_ENABLED=true` 启用日常自动发布，macOS 构建和签名使用仓库 self-hosted 运行器 `untitled-mac`（步骤网络通过本机代理，默认 `http://127.0.0.1:12334`，可用 `UNTITLED_PROXY_URL` 覆盖），发布计划、插件打包和上传使用 GitHub 托管的 `ubuntu-latest`。
- 日常发版要求源码提交位于受保护 main 的第一父链。需要补发旧版本时，可在 main 经 PR 记录并审核固定的发行提交和标签，再手动启动该次发版。签名任务通过 `release` 环境读取凭据，独立的发布任务只在上传时使用写令牌。PR 检查和插件打包无签名凭据。发布重试验证已存在的标签和资产，继续自己的草稿或验证已公开的包。

官方事件说明：[触发工作流](https://docs.github.com/en/actions/how-tos/writing-workflows/choosing-when-your-workflow-runs/triggering-a-workflow)、[workflow_run 安全边界](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#workflow_run)。

## 仓库设置与暂停

需要启用仓库 Allow auto-merge、Squash merge，以及 Actions 创建 PR 的权限。保持默认 workflow token 只读，只有受信任编排 job 显式申请 `contents/pull-requests/actions: write`。GitHub 的“允许 Actions 创建及批准 PR”是同一设置，但本实现**不批准 PR review**。

main 的 PR、`verify`、strict up-to-date、管理员同样受保护、禁止 force-push / 删除的规则不放宽。

- **暂停单个任务**：设为 Draft 或加 `no-automerge`，会撤销已登记的 auto-merge；需要恢复时去除标签 / 退出 Draft。
- **暂停仓库的日常自动发布**。将 `UNTITLED_AUTO_RELEASES_ENABLED` 设为 `false`。需要补发暂停期间的指定版本时，按 [独立发布流程](DEVELOPMENT.md#github-自动发布)审核源提交后手动派发。
- **只推送不自动管理**：使用非 Agent 命名空间并不调用收尾脚本。Agent 默认不得用此方式规避用户要求的自动交付。
- **检查失败 / 冲突**：由原任务修复自己的分支，正常推送；不自动改业务代码或联系其他 Agent。
- **关闭整个机制**：禁用 `Agent PR automation` workflow，并关闭仓库 auto-merge；不必删除 main 保护。
- **观察与恢复**：看 `Agent PR automation` 日志、PR 标签与 `autoMergeRequest`；必要时手动运行该 workflow 重新协调。不能仅凭脚本退出成功就宣称 PR 已合并。

## 验证

仓库不保留自动化测试代码、测试目标或 CI 测试步骤。交付通过 `swift build`、`./scripts/build-app.sh`、版本发布计划、公开下载 SHA-256 核对、本机安装启动以及人工验收确认；`Agent PR automation` 仅按受保护 PR、CI 和发布状态执行编排。
