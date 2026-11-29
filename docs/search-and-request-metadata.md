# 联网搜索与请求附带信息

适用版本：DeepSeek Harness `0.2.3-alpha.3`
源码基准：[deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness)

一次"官方 DeepSeek 请求"里，除了模型输入本身，还可能夹带四类元数据。本文逐项说明它们的来源、默认状态与关闭方式：

| 元数据 | 载体 | 默认 | 本文小节 |
|---|---|---|---|
| 会话日志 | 请求体 `dsh_session_log` | 开 | 见 [session-data-and-feedback.md](./session-data-and-feedback.md)，此处不重复 |
| 插件包清单 | 请求体 `dsh_plugin_packages` | 开 | §五 |
| 匿名标识与会话标识 | 请求头 `x-deepseek-harness-user-id` / `-session-id` | 固定 | §四 |
| 客户端版本 | 请求头 `user-agent` | 固定 | §四 |

另外单独说明联网搜索（DeepSeek Search / Fetch API）中的 `ori_question`，它会把你的原始提问带出本机。

---

## 一、`web`：搜索与抓取的 provider 选择

```ts
// packages/web/web/src/index.ts
readonly searchProvider: Volatile<string | undefined>
readonly fetchProvider: Volatile<string | undefined>
```

- 作用：钉住"搜索/抓取由哪个 provider 提供"，如 `deepseek-search-api`、`deepseek-fetch-api`，或匿名 HTTP 抓取。
- 默认：不指定，由组合层决定。
- UI：设置 → 插件 → 联网搜索页（`ui-settings-web-search`）提供下拉。
- 这一层只决定"走哪条路"，不决定"带什么"。

---

## 二、`web-deepseek-api`：DeepSeek Search / Fetch API

```ts
// packages/web/web-deepseek-api/src/index.ts
count: z.number().step(1).min(1).max(50).default(10).volatile(),
searchRequestsPerSecond: z.number().step(1).min(1).default(5).volatile(),
sendOriginalQuestion: z.boolean().default(true).volatile(),
searchBilling: z.union(['auto', 'account', 'api-key']).default('auto').volatile(),
fetchBilling: z.union(['auto', 'account', 'api-key']).default('auto').volatile(),
searchBaseURL / searchApiKeyEnv / fetchBaseURL / fetchApiKeyEnv   // 可选，自带端点与凭据引用
```

| 字段 | 默认 | 含义 |
|---|---:|---|
| `count` | 10（1–50） | 每次搜索返回条数 |
| `searchRequestsPerSecond` | 5 | 搜索请求速率上限 |
| `sendOriginalQuestion` | **`true`** | 是否把触发搜索的用户原始提问作为 `ori_question` 发送 |
| `searchBilling` / `fetchBilling` | `auto` | 用账号凭据还是 API key；`auto` 在 DeepSeek 模型路由上跟随会话 |
| `searchBaseURL` / `fetchBaseURL` | — | 自带端点（默认 `https://api.deepseek.com/v1/tools`，自动追加 `/search`、`/fetch`） |
| `searchApiKeyEnv` / `fetchApiKeyEnv` | — | 自带凭据引用；只设 base 时默认 `DEEPSEEK_API_KEY` |

### 2.1 `ori_question` 到底发什么

- 取**发起本次搜索的会话里最后一条人类消息**；
- 折叠空白、截断到 **128 字符**（`ORIGINAL_QUESTION_MAX_CHARS = 128`，`src/search.ts`）；
- 搜索不在会话内、或会话里没有人类消息时**不带**该字段。

请求体：

```jsonc
{
  "query": "…",            // 搜索词
  "count": 10,
  "need_content": false,
  "ori_question": "…"      // sendOriginalQuestion 为 true 时才有
}
```

### 2.2 UI 覆盖范围

设置页只暴露 `count`、`messagesBaseURL`（legacy）、`maxUses` 与两个 billing 选择；**`sendOriginalQuestion` 没有界面字段**，只能写配置：

```yaml
- id: web-deepseek-api
  name: '@deepseek-ai/dsh-web-deepseek-api'
  config:
    sendOriginalQuestion: false
```

关闭后搜索功能不变，只是不再附带原始提问。

### 2.3 认证去向

- `account` 路线：账号 token 发往该路线的 origin；
- `api-key` 路线：DeepSeek API key 发往对应 origin；
- 两者都不会把凭据写进日志（详见 `dsh-api-*` 的脱敏约定）。

---

## 三、`web-search-deepseek`：legacy Messages 搜索

```ts
apiKeyEnv: z.string().role('credential-ref').default('DEEPSEEK_API_KEY').volatile(),
model: z.string().default('deepseek-v4-flash').volatile(),
apiVersion: z.string().default('2023-06-01').volatile(),
maxTokens: z.number().default(4096).volatile(),
maxUses: z.number().default(5).volatile(),
```

| 字段 | 默认 | 含义 |
|---|---:|---|
| `apiKeyEnv` | `DEEPSEEK_API_KEY` | 凭据引用名 |
| `model` | `deepseek-v4-flash` | 由模型执行搜索时的路由 |
| `apiVersion` | `2023-06-01` | 请求版本头 |
| `maxTokens` | 4096 | 单次搜索的回答上限 |
| `maxUses` | 5 | 每个会话的搜索次数上限 |

这是旧版"用模型做搜索"的路径；其请求同样受模型路由的请求头影响（见 §四）。

---

## 四、请求头：匿名标识与客户端身份

构造位置：`packages/llm/llm-deepseek/src/adapter.ts:150-162`

```ts
headers: {
  ...attributionHeaders(),                                   // user-agent
  'content-type': 'application/json', 'accept': 'text/event-stream',
  'anthropic-version': '2023-06-01',
  ...betas,
  'x-deepseek-harness-user-id': this.dependencies.resolveUserId(),
  ...options.sessionId === undefined ? {} : { 'x-deepseek-harness-session-id': String(options.sessionId) },
  ...this.dependencies.resolveHeaders?.(requestIdentity),
  ...auth.headers,
  ...requestIdentity.purpose === 'compaction' ? { 'x-deepseek-harness-compact': '1' } : {},
}
```

| 头 | 内容 | 默认 | 能否关闭 |
|---|---|---|---|
| `x-deepseek-harness-user-id` | `$DSH_HOME/.anonymous-user-id` 的 UUID，跨会话稳定 | **每次都带** | ❌ 无配置项；只能换非 DeepSeek 路由或轮换该文件 |
| `x-deepseek-harness-session-id` | 当前会话 id | 有会话就带 | ❌ |
| `x-deepseek-harness-compact` | 值为 `1`，标记这是压缩用途的请求 | 压缩请求带 | ❌ |
| `x-deepseek-harness-session-type` | 值为 `subagent`，**仅子代理会话** | 子代理请求带 | ❌（且 `session-log-deepseek.enabled: false` 不 gate 它） |
| `x-deepseek-harness-subagent-parent-session-id` | 父会话 id，**仅子代理会话** | 子代理请求带 | ❌（同上） |
| `user-agent` | `dsh/<version>`（`llm/src/attribution.ts:86`） | 固定 | ❌（仅版本号） |
| 其他 `x-deepseek-harness-*` | 由 `deepseekLlmApiExtensions` 的注册方提供 | 视插件 | 视插件 |

### 4.1 匿名标识 `anonymous-user-id`

```ts
// packages/identity/anonymous-user-id/src/index.ts:68
export function getOrCreateAnonymousUserId(options = {}): AnonymousUserId
```

- 文件：`$DSH_HOME/.anonymous-user-id`（默认 `~/.dsh/.anonymous-user-id`），内容为随机 UUID；
- 无 Config、无开关；首次使用时创建，删除后下次自动重建；
- 用途：把遥测、反馈与模型请求关联到"同一个 harness home"，不含机器或账号信息；
- 想减少跨会话关联：启动前删除（每次换新），或写入一个固定的只读 UUID（钉死成一个无意义常量）。

---

## 五、`plugin-package-inventory-deepseek`：安装指纹

```ts
// packages/llm/plugin-package-inventory-deepseek/src/index.ts:38
export const Config = z.object({ enabled: z.boolean().default(true) })   // 非 volatile
```

- 挂载：`packages/bundle/base/cordis.patch.yml:85`（无 config，走默认 `true`）；
- 每次官方请求的 body 顶层追加：

```jsonc
{
  "dsh_plugin_packages": {
    "version": 1,
    "packages": [
      { "name": "@deepseek-ai/dsh-agent", "version": "0.2.3-alpha.3" },
      { "name": "dsh-soul-md", "version": "0.12.5" }
    ]
  }
}
```

- 采集范围：Loader 树中 active 且 enabled 的条目；若会话关联 standing preset，其独立树一并纳入；排除普通依赖、未激活/卸载中的行、程序化挂载的 fiber；
- 失败处理：单个包身份读不出只跳过该项并告警一次，不影响请求；
- **关闭**：

```yaml
- id: plugin-package-inventory-deepseek
  name: '@deepseek-ai/dsh-plugin-package-inventory-deepseek'
  config:
    enabled: false
```

`enabled: false` 时 `apply` 直接返回，字段不注册——不是"发空数组"。

---

## 六、一次官方请求的完整画像

| 部分 | 键/头 | 可关 | 关闭方式 |
|---|---|---|---|
| 模型输入 | `messages` / `system` / `tools` | 功能本身 | — |
| 会话日志 | body `dsh_session_log` | ✅ | `session-log-deepseek.enabled: false` |
| 插件清单 | body `dsh_plugin_packages` | ✅ | `plugin-package-inventory-deepseek.enabled: false` |
| 匿名 id | header `x-deepseek-harness-user-id` | ❌ | 轮换文件 / 换路由 |
| 会话 id | header `x-deepseek-harness-session-id` | ❌ | — |
| 子代理归属 | header `x-deepseek-harness-session-type`、`-subagent-parent-session-id` | ❌ | 仅 `disabled: true` 该行 |
| 压缩标记 | header `x-deepseek-harness-compact` | ❌ | — |
| 版本 | header `user-agent` | ❌ | — |

搜索链路另有 `ori_question`（§二），它走的是 DeepSeek Search API，不经过上述模型请求头。

---

## 七、验证

```powershell
# 本地 mock 一个 baseURL，观察请求头与请求体
# 1) 把 llm 路由的 baseURL 指向 http://127.0.0.1:<port>/v1
# 2) 触发一次对话与一次联网搜索
# 3) 检查：x-deepseek-harness-user-id / -session-id / user-agent / dsh_plugin_packages / dsh_session_log
#          搜索请求里是否有 ori_question
```

---

## 八、源码索引

| 主题 | 位置 |
|---|---|
| 请求头装配 | `packages/llm/llm-deepseek/src/adapter.ts:150-162` |
| user-agent | `packages/llm/llm/src/attribution.ts:86` |
| 匿名 id | `packages/identity/anonymous-user-id/src/index.ts` |
| 插件清单 | `packages/llm/plugin-package-inventory-deepseek/src/index.ts` |
| 搜索 API 客户端 | `packages/web/web-deepseek-api/src/search.ts`、`src/index.ts` |
| legacy 搜索 | `packages/web/web-search-deepseek/src/index.ts` |
| provider 选择 | `packages/web/web/src/index.ts` |
| 抓取 | `packages/web/web-fetch-http/src/index.ts` |
