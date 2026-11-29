# 账号鉴权、自动更新与本地持久化

适用版本：DeepSeek Harness `0.2.3-alpha.3`
源码基准：[deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness)

本文覆盖三类"不随对话正文外发、但与数据留存相关"的机制：

| 类别 | 组件 | 是否外发 | 能否用配置关 |
|---|---|---|---|
| 账号鉴权 | `deepseek-account` | 是（鉴权元数据） | ❌ 只能不登录 |
| 自动更新 | Electron `update-coordinator` + `app-update.yml` | 是（版本/平台） | ❌ 只能移除更新配置 |
| 本地持久化 | 会话日志、投影缓存、搜索索引、附件、导出 | 否 | ⚠️ 只能整行禁用，代价大 |

---

## 一、`deepseek-account`：登录与设备信息

### 1.1 登录交换（`auth_exchange`）

```ts
// packages/account/deepseek-account/src/index.ts:801
const result = exchange.safeParse(await this.request('auth_exchange', {
  code: receivedCode, code_verifier: verifier, redirect_uri: redirectUri,
  device_id: identity.id, device_model: `${platform()}-${arch()}`, os_version: deviceOsVersion(),
}, signal, attempt.clientHeaders), { reportInput: true })
```

| 字段 | 内容 |
|---|---|
| `device_id` | 设备凭据记录里的 id（本地生成并持久化） |
| `device_model` | `${platform()}-${arch()}`，例如 `win32-x64` |
| `os_version` | 系统版本字符串 |

这是 OAuth 授权码交换的一部分：**只要用官方账号登录，这些字段必然随请求发出**，没有配置项可以单独省略。

### 1.2 身份查询接口

```ts
// packages/account/deepseek-account/src/index.ts:406
async getDeviceIdentity(): Promise<{ deviceId?: string; userId?: AccountUserId; osVersion: string }>
```

- `deviceId` 只在该 home 已有登录凭据记录时返回；未登录时省略；
- `userId` 来自账号；
- 产品分析用它填充 `device_id` / `user_id`（见 [product-analytics.md](./product-analytics.md) §五）。

### 1.3 权衡

| 选择 | 结果 |
|---|---|
| 登录官方账号 | 享有账号额度与同步；登录请求携带上述设备字段 |
| 只用 API Key 路由 | 不触发 `auth_exchange`，也就没有这三个字段；代价是没有账号额度与计费页 |

---

## 二、桌面端自动更新（`electron-updater`）

### 2.1 开关条件

```ts
// apps/desktop/src/update-coordinator.ts:66
private readonly updater: AppUpdater = autoUpdater
private readonly enabled: () => boolean = () => app.isPackaged && existsSync(join(process.resourcesPath, 'app-update.yml'))
```

- 只有**打包版**且 `resources\app-update.yml` 存在时才启用；
- 更新源、channel、默认通道都由该文件描述；
- `check()` → `download()` → `install()` 是三个独立动作，由界面/IPC 动作分别触发；升级前有确认弹窗（mandatory 更新另有提示）。

### 2.2 外发内容

- 请求发往 `app-update.yml` 指定的 feed（通常是官方更新源）；
- 携带：客户端版本、平台/架构、channel；
- **不携带**：会话内容、账号 token、提示词。

### 2.3 关闭方式与代价

| 方式 | 效果 | 代价 |
|---|---|---|
| 改名/移除 `resources\app-update.yml` | `enabled()` 为 false，不再检查更新 | 失去自动更新与安全修复推送 |
| 系统级/网络层阻止更新域名 | 同上 | 同上，且可能触发超时日志 |

Cordis 配置层**没有**对应字段；这一项不属于 profile patch 的管理范围。

---

## 三、本地持久化

### 3.1 会话日志：`session-persistence-jsonl`

```yaml
# packages/bundle/base/cordis.patch.yml:142
- id: session-persistence-jsonl
  name: '@deepseek-ai/dsh-session-persistence-jsonl'
  config:
    root: !!js dshHomePath('sessions')
```

| 字段 | 默认 | 含义 |
|---|---|---|
| `root` | `$DSH_HOME/sessions` | 会话文件根目录（必填，无默认——避免随 cwd 漂移） |
| `compression` | 带校验的 zstd 帧 | 物理编码 |
| `listConcurrency` | 见源码 | 并发目录/头部/状态读取上限 |

布局：`root/<项目目录>/<会话目录>/…`，采用追加写的 canonical 事件流。

> 没有 `enabled` 字段。想停只能整行 `disabled: true`，代价是恢复会话、回退（rewind）、历史检索与投影全部失效。

### 3.2 投影缓存：`session-projection-cache`

```ts
// packages/session/session-projection-cache/src/index.ts
export const Config = z.object({
  writeEveryEvents: z.natural().min(1).required(),
  writeIntervalMs: z.natural().min(1).required(),
})
```

组合层取值：`writeEveryEvents: 200`、`writeIntervalMs: 5000`。落盘位置是 storage 域的 `session_projcache`（`$DSH_HOME/storages/` 下）。

作用：把会话投影（标题、token 统计等）写后缓存，避免每次重放整段日志。同样没有 `enabled`。

### 3.3 搜索索引：`session-query-sqlite`

```yaml
# packages/bundle/base/cordis.patch.yml:161
- id: session-query-sqlite
  name: '@deepseek-ai/dsh-session-query-sqlite'
  config:
    path: ':memory:'
    openAt: never
```

**默认不落盘**：全文搜索是 opt-in，`openAt: never` 时索引只在内存、搜索调用返回 `SESSION_QUERY_SEARCH_DISABLED`，但精确读取、标题与血缘追踪仍可用。

可配字段（`packages/session-query/session-query-sqlite/src/index.ts`）：`path`、`openAt`（`startup` / `first-search` / `never`）、`journalMode`（`wal` / `delete` / `truncate` / `persist`）、`defaultLimit`、`maxLimit`、`snippetChars`、`readWindowMax` 等。

把它改成 `openAt: startup` + 一个真实路径，就会得到一个持久化的全文索引库。

### 3.4 会话导出：`session-log-export`

```ts
// packages/session-query/session-log-export/src/index.ts
export const Config = Schema.object({
  compressionLevel: Schema.number().step(1).min(0).max(9).default(6),
})
```

- `/export` 与共享下载对话框使用；产物是本地 zip，由浏览器下载，不经过任何服务端；
- 只影响压缩级别（0–9，默认 6），不涉及隐私开关。

### 3.5 附件：`attachment-local`

```ts
// packages/attachment/attachment-local/src/index.ts
dshHome: z.string(),
maxImageBytes: z.number().step(1).min(1).default(DEFAULT_MAX_IMAGE_BYTES),
```

- 图片/文件字节落在 `$DSH_HOME/attachments/v1`；
- 派生缓存（缩略图等）落在 `$DSH_HOME/cache/attachments`；
- 会话日志里只保留内容寻址引用，不内联字节。

### 3.6 其他本地文件

| 组件 | 位置 |
|---|---|
| `storage-json` | `$DSH_HOME/storages`（`packages/bundle/base/cordis.patch.yml:187`） |
| `storage-domain` | 决定哪个域走哪个后端（`backend` / `routes`） |
| `spill-local` / `spill-policy` | 工具输出溢出的落盘与保留策略 |
| `session_projcache` | `storages/session_projcache`（投影缓存） |

---

## 四、数据目录地图

```
$DSH_HOME/                      # 默认 ~/.dsh
├─ sessions/                    # 会话 canonical 日志（session-persistence-jsonl）
├─ storages/                    # KV 域、投影缓存、调度与工作区状态
├─ attachments/v1/              # 附件字节
├─ cache/attachments/           # 附件派生缓存
├─ .anonymous-user-id           # 匿名 UUID
├─ .credentials.yaml            # 凭据（含登录 grant）
├─ cordis.patch.yml             # 可选：home 级 patch（优先级高于 profile）
└─ profiles/<name>/cordis.patch.yml   # profile 级 patch（表单写入目标）
```

---

## 五、关闭本地留存的代价

| 行 | 关闭后 |
|---|---|
| `session-persistence-jsonl` | 无法恢复会话、rewind、导出、全文检索；会话只在内存 |
| `session-projection-cache` | 每次启动重放日志，标题/统计重建变慢 |
| `session-query-sqlite` | 全文搜索不可用（默认本就关闭） |
| `attachment-local` | 图片/文件附件不可用 |

结论：本地留存是 DSH 的核心能力，建议**保持默认**，依赖磁盘加密（BitLocker / FileVault / LUKS）与本机账号权限保护，而不是靠关组件。

---

## 六、源码索引

| 主题 | 位置 |
|---|---|
| 登录交换与设备字段 | `packages/account/deepseek-account/src/index.ts:801` |
| 身份查询 | `packages/account/deepseek-account/src/index.ts:406` |
| 更新协调器 | `apps/desktop/src/update-coordinator.ts:66`、`:295` |
| 更新 feed 配置 | `resources/app-update.yml`（安装目录） |
| 会话日志存储 | `packages/session/session-persistence-jsonl/src/index.ts` |
| 投影缓存 | `packages/session/session-projection-cache/src/index.ts` |
| 搜索索引 | `packages/session-query/session-query-sqlite/src/index.ts` |
| 会话导出 | `packages/session-query/session-log-export/src/index.ts` |
| 附件存储 | `packages/attachment/attachment-local/src/index.ts` |
| 组合层默认值 | `packages/bundle/base/cordis.patch.yml:142`、`:150`、`:161`、`:187` |
