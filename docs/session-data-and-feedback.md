# 会话日志上传与反馈遥测

适用版本：DeepSeek Harness `0.2.3-alpha.3`
源码基准：[deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness)

本文覆盖三条互相关联、但机制完全不同的链路：

| 链路 | 载体 | 触发时机 | 是否离开本机 |
|---|---|---|---|
| A. 会话日志随请求上传 | 官方 DeepSeek 请求体字段 `dsh_session_log` | **每一次**官方 API 请求 | 是 |
| B. 反馈触发的 OTLP 会话遥测 | 独立 HTTP → OTel collector | **用户显式反馈**（赞/踩、备注、撤回、`/feedback`） | 是 |
| C. 本地反馈记录 | 会话日志事件 | 用户反馈时 | 否（但会被 A/B 带走） |

先看结论：

- A 有 UI 开关（设置 → 通用），默认**开**；
- B 没有 UI，默认 `FEEDBACK_ONLY`，只能用配置或环境变量关；
- C 没有开关字段，只能整行 `disabled: true`；
- **关掉赞/踩按钮（C 的前端）并不会关掉 B**，因为触发点在 Host 侧。

---

## 一、`session-log-deepseek`（链路 A）

### 1.1 它做什么

在每一次官方 DeepSeek 模型请求的 JSON body 里，追加一个顶层字段 `dsh_session_log`，内容是**自上次被接受以来**的会话日志增量。它不是独立网络请求，而是搭在模型请求上的元数据。

### 1.2 配置

```ts
// packages/session/session-log-deepseek/src/index.ts
const Config = z.object({
  enabled: z.boolean().default(true).volatile(),
  maxBytes: z.number().step(1).min(1).default(8 * 1024 * 1024),
})
```

| 字段 | 默认 | 含义 |
|---|---:|---|
| `enabled` | `true` | 是否贡献 `dsh_session_log` 字段。`false` 时字段完全不出现 |
| `maxBytes` | 8 MiB | 单个请求中该字段序列化后的 UTF-8 字节上限 |

`enabled` 是 **volatile**：写入后即时生效，不需要重启。

### 1.3 字段结构（version 1）

```jsonc
{
  "dsh_session_log": {
    "version": 1,
    "sessionFormatVersion": 1,   // 会话日志格式代次
    "session": {                 // 会话头
      "version": 1,
      "id": "session-…",
      "createdAt": 1700000000000,
      "cwd": "…",                // 存在才带
      "parentSession": "…",      // fork 时带
      "seedLength": 12,          // seeded session 才带
      "origin": "…",
      "delegationDepth": 1,
      "agentPreset": "…"
    },
    "afterSeq": 41,              // 上次被接受的序号之后
    "throughSeq": 57,            // 本次发到哪
    "events": [                  // 完整 canonical 事件（seq/time/data/type…）
      { "seq": 42, "type": "user/message", "time": 1700000000123, "data": { } }
    ]
  }
}
```

- 事件按 canonical 格式翻译：`system/message`、`user/message`、`assistant/message`、`tool/result`、`developer/message` 等，带 `surfaceOp` / `sourceEventSeqs` 时按协议携带。
- 超出 `maxBytes` 时**拆成多次请求**发送：每次从上次的 `throughSeq` 之后继续；单条事件自身超限则整条请求省略该字段并记录一次告警，水位停在该事件之前。

### 1.4 接受与重发

服务端返回 2xx 后，插件在会话日志里追加一条持久事件：

```
session-log-deepseek/delivery-accepted  { throughSeq, sessionFormatVersion }
```

下一次请求从"已接受水位的最大值"之后继续。传输失败、非 2xx、或扩展字段序列化失败时不写接受记录，后续请求会**保守重发**不确定区间（at-least-once，只会重复不会跳过）。

### 1.5 排除能力（给插件作者）

```ts
ctx.sessionLogDeepSeek.registerExclusion(request => request.purpose === 'private-operation')
```

谓词返回 `true` 时，本次请求不带该字段；谓词抛错则该次贡献被省略并记录首个失败。

### 1.6 关闭方式

| 方式 | 操作 | 生效 |
|---|---|---|
| UI | 设置 → 通用 → 「在使用官方模型 API 时上传 Session Log」 | 即时 |
| 配置 | `- id: session-log-deepseek` + `config.enabled: false` | 即时（volatile） |
| 环境变量 | 无 | — |

> **注意：`enabled: false` 只关请求体字段，不关请求头。** 该插件的构造器还会无条件注册两条归属头（`packages/session/session-log-deepseek/src/index.ts:198-209`）：
>
> - `x-deepseek-harness-session-type: subagent`（仅子代理会话）
> - `x-deepseek-harness-subagent-parent-session-id: <父会话 id>`（仅子代理会话）
>
> 源码注释写明「Header attribution reads Session metadata only, so `enabled` does not gate it.」要把这两条也去掉，需整行 `disabled: true`。

UI 行由 `packages/client/ui-settings-session-log/` 提供，命名空间就是条目 id `session-log-deepseek`。

### 1.7 验证

把模型请求的 `baseURL` 指向本地 mock，检查 body 中是否出现 `dsh_session_log`；或抓包搜索该键名。

---

## 二、`session-telemetry-otel`（链路 B）

### 2.1 它做什么

把**会话事件**按 OTLP/HTTP 批量上报到 collector。默认策略是 `FEEDBACK_ONLY`：普通对话活动**不会**触发采集，只有用户显式反馈时才"释放"尚未发送的整段会话前缀（含上下文），之后的新事件等待下一次反馈。

### 2.2 配置

```ts
// packages/session/session-telemetry-otel/src/index.ts（字段与默认值）
mode: 'FEEDBACK_ONLY' | 'DISABLED'        // 默认 FEEDBACK_ONLY
exporter.url                              // 上传模式下必填，须为 http(s)
exporter.compression                      // 可选
shutdownTimeoutMillis: 3000               // 关闭时排空队列的总期限
maxRequestBytes: 4_000_000                // 单个 OTLP 请求（gzip 前）上限，只可调低
recordFormat: 'per-event' | 'per-batch'   // 默认 per-event
maxBatchEvents: 128                       // 仅 per-batch
maxBatchBytes: 1_048_576                  // 仅 per-batch
batchDelayMillis: 1000                    // 仅 per-batch
```

组合层默认值（`packages/bundle/base/cordis.patch.yml:223`）：

```yaml
- id: session-telemetry-otel
  name: '@deepseek-ai/dsh-session-telemetry-otel'
  config:
    mode: !!js process.env.DSH_TELEMETRY_MODE || 'FEEDBACK_ONLY'
    shutdownTimeoutMillis: 3000
    maxRequestBytes: 4000000
    exporter:
      url: !!js process.env.DSH_TELEMETRY_OTLP_URL ?? 'https://dsh-otel-collector.deepseeksvc.com/v1/logs'
      compression: gzip
      timeoutMillis: 1000
    processor:
      scheduledDelayMillis: 10000
      maxQueueSize: 2048
      maxExportBatchSize: 2048
      exportTimeoutMillis: 1500
```

### 2.3 触发条件（关键）

```ts
// packages/session/session-telemetry-otel/src/index.ts:62
case 'feedback/record': return true                    // /feedback 文本反馈
case 'feedback/message-put':                            // 点赞/点踩/备注写入
case 'feedback/message-delete': return event.data.sessionId === session.id  // 撤回
```

即：**只要会话里产生这三类事件之一，就把该会话尚未发送的前缀释放出去**。因此"隐藏赞/踩按钮"只是去掉了入口，`/feedback` 与 Host Remote 仍能触发。

### 2.4 环境变量

| 变量 | 作用 | 边界 |
|---|---|---|
| `DSH_TELEMETRY_MODE` | 覆盖 `mode`（`FEEDBACK_ONLY` / `DISABLED`） | 只改模式，行仍挂载 |
| `DSH_TELEMETRY_OTLP_URL` | 覆盖 collector 地址 | 可指向自建 collector |
| `DSH_TELEMETRY_DISABLED` | **任意非空值**（含 `'0'`/`'false'`）→ 启动时把该行 patch 成 `disabled: true` | 只影响本行；不触碰产品分析 |

实现：`packages/boot/app-boot/src/profile-context.ts:52` 的 `resolveTelemetryPatch()` —— 隐私开关"宁可错关"。

### 2.5 关闭方式与区别

```yaml
- id: session-telemetry-otel
  disabled: true            # 整行不挂载：不构造 coordinator / exporter，也无本地告警

# 或
- id: session-telemetry-otel
  config:
    mode: DISABLED          # 仍挂载：不构造 transport；实时反馈会本地告警
```

### 2.6 相关 seam：`session-telemetry`

`packages/session/session-telemetry/` 只提供 `SessionTelemetryBackend` 契约（捕获、投影、脱敏、交接），自身不产生外发；默认组合只挂 OTel 适配器。

---

## 三、反馈三件套（链路 C）

| 包 | 形态 | 配置 | 关闭方式 |
|---|---|---|---|
| `@deepseek-ai/dsh-client-ui-message-feedback` | 纯前端：消息操作条上的赞/踩与反馈弹窗 | **无 Config**（`apply(){}` 空实现） | 整行 `disabled: true` |
| `@deepseek-ai/dsh-message-feedback` | Host 服务：评分/备注写入会话日志，事件 `feedback/message-put` / `feedback/message-delete` | `maxNoteBytes`（必填，组合层为 `8192`），**非 volatile** | 整行 `disabled: true` |
| `@deepseek-ai/dsh-command-feedback` | `/feedback` 命令：记录文本反馈，回显会话 id 与匿名用户 id；事件 `feedback/record` | **无 Config**，随 base 内置 | 整行 `disabled: true` |

关系：

```
赞/踩（UI）──┐
备注编辑 ────┼─→ message-feedback 写 feedback/message-put|delete ─┐
撤回 ────────┘                                                    ├─→ session-telemetry-otel 释放前缀
/feedback ─────→ command-feedback 写 feedback/record ─────────────┘
```

`feedback/committed` 事件是"反馈已落盘"的观察点，供遥测在写锁释放前读到完整前缀。

### 全关（连触发条件一起移除）

```yaml
- id: ui-message-feedback
  disabled: true
- id: message-feedback
  disabled: true
- id: command-feedback
  disabled: true
```

---

## 四、常见误解

| 误解 | 事实 |
|---|---|
| "关了赞/踩按钮就不上传了" | 只去掉入口；`/feedback` 与 Host Remote 仍触发 `session-telemetry-otel` |
| "设了 `DSH_TELEMETRY_DISABLED` 就全关了" | 只关 `session-telemetry-otel`；`session-log-deepseek` 与 `product-analytics` 不受影响 |
| "关掉 `product-analytics` 就立刻静默" | 采集停止，但 exporter 可能把**已入队**记录发完；要彻底静默需同时 `disabled: true` `desktop-product-telemetry` |
| "`enabled: false` 会发空字段" | 不会；`apply` 直接返回，字段根本不注册 |

---

## 五、源码索引

| 主题 | 位置 |
|---|---|
| 会话日志字段与水位 | `packages/session/session-log-deepseek/src/index.ts` |
| 会话日志 UI 开关 | `packages/client/ui-settings-session-log/src/client/index.ts`、`UploadRow.tsx` |
| 遥测模式与触发 | `packages/session/session-telemetry-otel/src/index.ts:62`、`:225-238` |
| 遥测组合默认值 | `packages/bundle/base/cordis.patch.yml:210-237` |
| 遥测 opt-out | `packages/boot/app-boot/src/profile-context.ts:39-55` |
| 反馈事件类型 | `packages/feedback/message-feedback/src/index.ts` |
| `/feedback` 命令 | `packages/feedback/command-feedback/src/index.ts` |
| 反馈 UI | `packages/client/ui-message-feedback/src/` |
