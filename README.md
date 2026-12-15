# TokenBar

TokenBar 在 macOS 菜单栏和桌面小组件中显示 AI 编程工具的用量。可以按工具、入口、模型或机器查看明细。新安装默认只统计本机。

支持 **Claude Code、Codex、Devin、pi、Gemini CLI、OpenCode、Magpie、Antigravity（含 T3 Code 归因）**。用量采集只读日志和数据库。Codex 账号管理单独处理登录凭据。

## 快速开始

需要 macOS 14 或更高版本和 Swift 6 工具链。安装 Xcode Command Line Tools 后，在仓库根目录选择一种构建方式。

```bash
./Scripts/build_app.sh                # 构建 dist/TokenBar.app 与 dist/tokenbar-cli
./Scripts/build_app.sh --with-widget  # 同时打包桌面小组件扩展
open dist/TokenBar.app
```

## 添加远程机器

TokenBar 使用系统 OpenSSH。远程机器需要 Python 3.8 或更高版本，无需安装 TokenBar 或常驻服务。只添加自己信任并有权访问的机器。

1. 在本机配置 SSH，确保无需交互输入密码即可登录。已有可用别名时跳过此步。下面是 `~/.ssh/config` 的示例，请替换为自己的主机名和用户名。

   ```sshconfig
   Host build-box
       HostName build.example.org
       User developer
       Port 22
   ```

2. 首次连接时核对主机指纹。随后运行 `ssh -o BatchMode=yes build-box 'python3 --version'` 验证非交互式登录和 Python 环境。
3. 点击菜单栏图标 → 设置 → 远程机器。输入 `build-box` 或 `user@host`，点击「添加」。主机名输入框不接受 SSH 命令或端口参数。自定义端口和密钥路径请写入 SSH 配置。
4. 刷新完成后，在「按机器」中核对本机和远端用量。如果远端离线，面板会标明状态，并保留该主机上次成功的汇总。

可以保存多台机器，点击名称切换。每次只合并本机和一台选中的远端。关闭「统计所选机器」可暂停采集。点击减号仅将机器从列表移除，移除当前机器会停止远端扫描。SSH 配置、源日志和历史缓存均保留。

刷新时应用通过 SSH 标准输入发送随包的 Python 采集器。远端按本机时区聚合，返回主机名、模型用量和诊断信息。原始对话和凭据留在来源机器。自动刷新默认复用十分钟内的远端汇总，面板刷新按钮可立即重取。

## 数据隐私

本机偏好、SSH 目标、计价规则和扫描缓存保存在用户目录中。文件位置为 `~/Library/Application Support/TokenBar/`。应用不需要把这些文件放进源码目录。请勿公开登录文件、原始会话日志、真实账单或未脱敏的截图和诊断输出。`--dump-json` 会包含主机、路径及用量信息。

## Codex 账号与剩余额度

点击菜单栏 TokenBar 面板底部的双人图标。邮箱旁显示订阅套餐，蓝色勾表示当前账号。悬停邮箱可看更新时间。此页单独管理本机使用文件登录的 ChatGPT 账号，与按时间统计的 token 和估算费用分开。

- TokenBar 启动时向 `https://chatgpt.com/backend-api/wham/usage` 查询额度，随后在自动刷新和 Mac 唤醒时按账号检查。每个账号的成功结果在内存中复用 5 分钟，到期后在下一次检查时静默更新。打开账号页只展示已有结果，不触发查询。登录变更或到达重置时间会提前失效。网络临时故障时用时钟图标标记上一次的额度。按响应中的周期显示，只返回周额度时仅显示一行。此接口可能随服务端更新而变化。
- 点击右上角的「＋」添加账号时，应用在独立临时目录内运行官方 `codex login`。在浏览器中选择另一个账号，完成后重新打开菜单即可查看。备用账号失效时从该行菜单重新登录。本机当前账号失效时请在 Codex 内重新登录。
- 点“切换”即请求退出这台 Mac 的 ChatGPT，退出后保存原登录、原子替换 `$CODEX_HOME/auth.json`（默认 `~/.codex/auth.json`），再自动打开 ChatGPT。切换会打断运行中的任务。若应用拒绝退出或超时，不强制结束，也不更换登录。切换不重启终端、IDE 或远端服务，不隔离本地聊天历史。
- 备用登录以明文文件存放在 `~/Library/Application Support/TokenBar/CodexAccounts/`（目录 0700，文件 0600）。请像密码一样保护这些文件。移除只删除本机备用登录。凭据不进入统计缓存、小组件、SSH 采集或 JSON 导出。此功能不管理钥匙串或 API key，使用文件模式时请勿同时在其他客户端更换登录。

## 项目结构

- `Sources/TokenBarCore/` — 纯核心库（数据模型、SQLite 增量缓存 `scan-cache.sqlite`、各 CLI 采集器含原生 Swift Antigravity/T3 解析、计价与聚合、JSON 导出）
- `Sources/TokenBarSharedUI/` — 菜单栏面板与桌面小组件共用的 SwiftUI 组件
- `Sources/TokenBarAppUI/` — `AppModel` 与弹窗界面视图
- `Sources/TokenBar/` — 正式菜单栏应用入口（仅保留 `--open-popover` 与 `--dump-json`）
- `Sources/TokenBarCLI/` — 开发者诊断与渲染 CLI（`tokenbar-cli`：`--verify`、`--render`、`--dump-json`）
- `Sources/TokenBarWidget/` — macOS WidgetKit 桌面小组件扩展
- `Tests/TokenBarTests/` — 原生 Swift Testing 单元测试套件（`swift test`）
- `Scripts/remote_collector/` — 远端 SSH 采集器模块化 Python 源码，通过 `Scripts/bundle_remote.py` 打包为单文件 `Sources/TokenBarCore/Resources/remote_collect.py`

## 统计与费用

- Token 分为普通输入、输出、缓存读取、5 分钟缓存写入、1 小时缓存写入；推理 token 按各来源的语义处理，避免重复相加。
- **估算费用**按模型、提供商、缓存期限和日志中已有的计费档位计算；没有可验证费率时显示未计价。计价覆盖率仅针对已采集用量。
- **日志记录费用**单独显示。pi 等客户端记录的费用可能只是客户端估算，既不替代真实账单，也不叠加到牌价估算。
- **已导入账单**单独显示，支持订阅、网关实际扣款、工具服务费、退款等。按账单发生日期筛选，不和 token 估算相加。
- Magpie 中 CLI 转发镜像不再次加入；仅明确标记为 Magpie 自身调用的记录纳入。来源不明记录在设置中提示。
- 已采集的本机日志消失后保留历史，重新解析仍存在的日志时保留这些记录。缓存升级会重扫可用原始日志。
- 远端扫描在 `$XDG_CACHE_HOME/tokenbar/antigravity.json`（默认 `~/.cache/tokenbar/antigravity.json`）缓存 Antigravity 用量元数据，不保存聊天正文。数据库和 WAL 均未变化时复用解析结果，每次仍重新去重并判断 T3 归属。缓存缺失可自动重建，无法写入时照常统计。
- 远端汇总按主机保存，离线或应用重启时仍可查看上次结果；成功刷新以远端现有日志为准，目前不能恢复远端已删除且未保存的历史。

设置中显示已知采集缺口。Codex 索引里的累计计数不是可安全相加的调用记录，不能用它补齐已删除的 rollout。Cursor、网页聊天及其他未接入机器的 token 仍不自动计入。

## 数据来源

| 来源 | 默认路径 | 处理方式 |
|---|---|---|
| Claude Code | `~/.claude/projects/**/*.jsonl` | 按消息与请求身份合并流式快照，跨文件去重，区分缓存期限 |
| Codex | 默认或指定的 `CODEX_HOME` 以及 T3 各 Codex 实例下的 `sessions/`、`archived_sessions/` | 跨目录去重、新旧事件、累计重置、父会话重放、断点续扫 |
| Devin | `~/.local/share/devin/cli/sessions.db` | SQLite 只读，按请求去重，读取生成模型和真实生成时间 |
| pi | `~/.pi/agent/sessions/**/*.jsonl` | 跨文件响应去重，保留实际模型、提供商和日志费用 |
| Gemini CLI | `~/.gemini/tmp/*/chats/session-*.json` | 缓存输入不重复加入，输出加独立 thoughts |
| OpenCode | `~/.local/share/opencode/opencode.db`、旧版消息 JSON | 只读数据库与 WAL 更新，按消息身份去重 |
| Magpie | `~/.config/magpie/usage.jsonl` | 自身调用计入，CLI 镜像排除 |
| Antigravity / T3 | `~/.gemini/antigravity*/conversations/*.db`、`~/.t3/userdata/` | 原生 Swift SQLite + Protobuf 增量解析，跨库去重并标记 T3 入口 |
| SSH 主机 | 同上 | 远端聚合，按本机时区归日，仅回传汇总 |

本机扫描缓存使用 WAL 模式 SQLite（`~/Library/Application Support/TokenBar/scan-cache.sqlite`），仅增量更新变动文件，首次运行会自动从旧版 `scan-cache.json` 无损迁移（完整保留已删除日志的历史用量）。

Mac 和 SSH 远端各自从 `$T3_HOME/userdata/settings.json`（默认 `~/.t3/userdata/settings.json`）读取 Codex 实例的 `config.homePath`。所有目录的 Codex 原始日志一起去重。只有 T3 数据库明确关联的 Codex 会话才在「按入口」中归入 T3 Code。未读到原始用量的关联会话才用 T3 扫描缓存补齐。

Codex 同时写入新旧格式时，优先按响应 ID 去重。旧记录缺少响应 ID 且延迟超过两秒时，还会比较同一轮内两套累计计数器的增量。只有两边的增量和本次用量各分项都一致时，才合并这对记录。

支持现有 `CLAUDE_CONFIG_DIR`、`CODEX_HOME`、`PI_CODING_AGENT_DIR`、`XDG_DATA_HOME`、`GEMINI_CLI_HOME`、`MAGPIE_CONFIG_DIR`、`T3_HOME` 路径设置。

## 价格与账单配置

公开价来自随应用打包的 `model_prices.json`；内置价格只补缺，不覆盖已有目录。`~/.pi/agent/models-store.json` 的网关费率按提供商匹配，避免同名模型跨网关串价。没有明确来源的模型继续标为未计价，不虚构价格。`swe-2` 的历史代理费率仍标为估算。

[GPT-6.3 Astra](https://developers.openai.com/api/docs/models/gpt-6.3-astra) 的标准价按每百万 token 计算，输入 $8、缓存读取 $0.40、30 分钟缓存写入 $10、输出 $40。日志明确标记长上下文、Fast 或 Batch 时使用对应费率。不会用汇总用量推断单次请求是否超过 272K。模型行的缓存读取占比以该模型的全部 token 为分母。

设置中“供应商价格”和“订阅与实际账单”的“打开文件”分别打开以下文件；首次打开创建空数组，不填入虚构金额：

- `~/Library/Application Support/TokenBar/pricing-overrides.json`
- `~/Library/Application Support/TokenBar/billing.json`

自定义费率每百万 token 计价，日期边界包含当天。以下只是格式示例，费率须替换为自己的合同值：

```json
[
  {
    "model": "your-model",
    "provider": "your-provider",
    "effectiveFrom": "2026-10-01",
    "currency": "USD",
    "price": {"input": 1, "output": 2, "cacheRead": 0.1, "cacheWrite": 1.25, "cacheWrite1h": 2}
  }
]
```

可选限定字段还有 `effectiveUntil`、`pricingTier`、`serviceTier`、`speed`、`inferenceGeo`。未提供 1 小时缓存价格时，这部分不能被当作免费。无效日期、负费率和非 USD 价格会提示。重叠规则优先匹配供应商限定、生效日期较新的规则，再取文件中靠后的规则。

账单每条需要唯一编号；可录入订阅、按量收费、服务费，退款用负数。示例金额仅演示格式：

```json
[
  {"id": "invoice-example", "date": "2026-10-01", "provider": "your-provider", "label": "订阅或实际扣款", "usd": 20}
]
```

文件保存后刷新应用。重复账单编号或无效日期会导致文件不计入，并显示原因。暂只支持美元；导入账单不代表自动对账。

## 验证

```bash
./Scripts/test_all.sh                 # 一键运行 bundle 检查 + swift test + 全部 Python/Swift 一致性测试
dist/tokenbar-cli --verify --models
python3 Scripts/verify.py --models
```

修改 `Scripts/remote_collector/*.py` 后运行 `python3 Scripts/bundle_remote.py` 重新生成打包后的远端采集脚本。Python 校验复用生产远端采集器，固定预期的测试另外验证正确性。正在写入的日志会使两次扫描结果不同；比较应使用固定日志。诊断和测试不会启动应用的后台扫描。

```bash
dist/tokenbar-cli --render /tmp/tokenbar.png --range all
dist/tokenbar-cli --render /tmp/tokenbar-settings.png --settings
```

渲染使用独立设置，不修改正常应用偏好。默认只渲染本机数据，指定 `--host build-box` 后可以测试远程主机。
