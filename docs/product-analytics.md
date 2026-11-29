# 桌面端产品分析与行为上报

适用版本：DeepSeek Harness `0.2.3-alpha.3`
源码基准：[deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness)

本文覆盖两个协作组件：

| 组件 | 包 | 角色 |
|---|---|---|
| 采集与 RPC | `@deepseek-ai/dsh-client-product-analytics` | 接收桌面端交互事件、读取身份、采集静态环境；`enabled` 是采集总闸 |
| OTLP 导出 | `@deepseek-ai/dsh-host-product-telemetry-otel` | 批量、重试、关闭排空的 HTTP exporter |

**只有 Desktop 组合挂载它们**，普通 Web 组合两者都不挂。桌面端默认 `enabled: true`，**没有任何用户可见的开关**，也没有环境变量可以关。

---

## 一、挂载位置与条件

```yaml
# packages/bundle/web-app/cordis.patch.yml:37
- insert:
    - id: desktop-product-telemetry
      name: '@deepseek-ai/dsh-host-product-telemetry-otel'
      disabled: !!js "ctx.get('profileContext')?.name !== 'desktop'"
      config:
        scheduledDelayMillis: 30000
        timeoutMillis: 15000
        exportTimeoutMillis: 20000
        shutdownTimeoutMillis: 2000
        serviceName: deepseek-harness-desktop
        serviceVersion: !!js process.env.DSH_CLIENT_VERSION
        endpoint: !!js process.env.DSH_PRODUCT_ANALYTICS_OTLP_URL

    - id: product-analytics
      name: '@deepseek-ai/dsh-client-product-analytics'
      disabled: !!js "ctx.get('profileContext')?.name !== 'desktop'"
      config:
        enabled: true
        appVersion: !!js process.env.DSH_CLIENT_VERSION
```

即：非 `desktop` profile 下两行都被判为 `disabled`；桌面端两行都激活。

---

## 二、`product-analytics` 配置

```ts
// packages/client/product-analytics/src/index.ts
static Config = z.object({
  enabled: z.boolean().default(true).volatile(),
  appVersion: z.string(),
  environmentQueryTimeoutMillis: z.number().step(1).min(1).max(2_147_483_647).default(5000),
  environmentQueryMaxOutputBytes: z.number().step(1).min(1).max(2_147_483_647).default(16384),
})
```

| 字段 | 默认 | 含义 |
|---|---:|---|
| `enabled` | `true` | 采集总闸。`false` 时不查环境、不读身份、不接受新事件 |
| `appVersion` | — | 运行中的桌面版本（组合层由 `DSH_CLIENT_VERSION` 注入） |
| `environmentQueryTimeoutMillis` | 5000 | 单条静态环境查询的超时 |
| `environmentQueryMaxOutputBytes` | 16384 | 单条查询输出上限 |

`enabled` 为 volatile：写入即时生效。`apply` 里还调用了 `settings.configure({ auto: false })`，明确声明不生成自动表单——这就是"没有 UI"的实现层原因。

---

## 三、`desktop-product-telemetry` 配置

```ts
// packages/host/product-telemetry-otel/src/index.ts
endpoint: z.string().default('https://dsh-otel-collector.deepseeksvc.com/v1/logs'),
channel: z.string().min(1).default('dsh_otel_report'),   // x-channel 头
maxExportBatchSize: positiveInteger().default(512),
maxQueueSize: positiveInteger().default(2048),
scheduledDelayMillis: positiveInteger().default(30000),
timeoutMillis: positiveInteger().default(15000),
exportTimeoutMillis: positiveInteger().default(20000),
shutdownTimeoutMillis: positiveInteger().default(21000),
```

| 字段 | 默认 | 含义 |
|---|---:|---|
| `endpoint` | `https://dsh-otel-collector.deepseeksvc.com/v1/logs` | 完整 OTLP logs URL |
| `channel` | `dsh_otel_report` | collector 的 `x-channel` 头 |
| `serviceName` / `serviceVersion` | 必填 | OTel resource 上的应用身份（桌面为 `deepseek-harness-desktop` + 客户端版本） |
| `compression` | SDK 环境 | `gzip` 或 `none`；省略则读 OTel 环境变量 |
| `maxExportBatchSize` / `maxQueueSize` | 512 / 2048 | 记录数上限；批大小不得超过队列 |
| `scheduledDelayMillis` | 30000 | 未满批的导出间隔（组合层同值） |
| `timeoutMillis` | 15000 | 单次 HTTP + 重试期限 |
| `exportTimeoutMillis` | 20000 | 处理器批次导出期限 |
| `shutdownTimeoutMillis` | 21000（组合层覆盖为 2000） | 关闭排空期限；到期取消在途发送并报告可能丢失 |

---

## 四、上报的 25 类事件

来源：`packages/client/product-analytics/src/events.ts`

| # | 事件 | 主要属性 |
|---:|---|---|
| 1 | `desktop_app_launch` | — |
| 2 | `auth_page_view` | — |
| 3 | `auth_page_click` | `button_name: sign_in \| api-key` |
| 4 | `api_key_save_click` | — |
| 5 | `onboarding_page_view` | `page_name` |
| 6 | `onboarding_page_click` | `page_name`、`button_name`、可选 `selected_content` |
| 7 | `onboarding_popup_view` | `popup_name` |
| 8 | `onboarding_popup_click` | `popup_name`、`button_name` |
| 9 | `desktop_upgrade_click` | — |
| 10 | `desktop_upgrade_download_result` | `is_success`、可选 `error_reason` |
| 11 | `desktop_upgrade_install_restart_click` | — |
| 12 | `send_button_click` | `session_id?`、`model_name?`、`thinking_effort?`、`run_mode`、`msg_type`、`is_new_session`、`agent_preset?` |
| 13 | `model_switch` | `session_id?`、`switch_from`、`switch_to` |
| 14 | `thinking_level_switch` | `session_id?`、`switch_from`、`switch_to`、`model_name` |
| 15 | `context_compression` | `session_id`、`trigger_type: auto \| manual` |
| 16 | `branch_session_click` | `session_id`、`parent_session_id`、`parent_message_id?`、`click_position` |
| 17 | `sidebar_menu_click` | `menu_name`、`position?` |
| 18 | `more_menu_item_click` | `region`、`action` |
| 19 | `agent_preset_switch` | `switch_from`、`switch_to`、`code_work_view_enabled` |
| 20 | `code_work_view_toggle` | `is_enabled` |
| 21 | `plugin_toggle` | `plugin_name`、`plugin_type`、`is_enabled`、`is_builtin` |
| 22 | `plugin_add_button_click` | — |
| 23 | `plugin_install_click` | **`input_value`**（用户输入的安装串） |
| 24 | `install_plugin_result` | `input_value`、`is_success`、`error_reason?`、`duration`、`plugin_name?` |
| 25 | `confirm_uninstall_plugin` | `plugin_name` |

注意 23/24 两项：**你在插件市场里输入的安装串会作为属性上报**；21/25 会上报插件名与内置/第三方属性。

`context_compression` 还有一条 Host 侧来源：`product-analytics` 的构造函数监听 `session/event`，在 `compaction/start` 时上报（`src/index.ts`）。

---

## 五、随事件附带的身份与环境

### 5.1 身份（登录后才有）

通过 `deepseekAccount.getDeviceIdentity()` 读取，**不新建标识**：

| 字段 | 来源 |
|---|---|
| `device_id` | 登录凭据记录里的设备 id |
| `user_id` | 账号用户 id |
| `app_version` | 运行中的客户端版本 |

未登录或身份缺失时这些字段被省略，事件仍然发送。

### 5.2 静态环境（11 个字段）

| 字段 | 含义 |
|---|---|
| `os_name` | `windows` / `macos`，其他平台为 Node 原始平台名 |
| `os_version` | `<平台> <内核 release>`（legacy） |
| `os_version_full` | Windows 注册表 major/minor/build + UBR；macOS `sw_vers` 产品版本 |
| `os_build` | Windows `CurrentBuildNumber`；macOS build |
| `os_arch` | 原生架构映射为 `ia32`/`x64`/`arm`/`arm64` |
| `app_arch` | 运行中二进制的 `process.arch` |
| `cpu_model` | 首个逻辑处理器型号 |
| `cpu_logical_count` | 系统报告的逻辑处理器数 |
| `cpu_physical_core_count` | 各插槽物理核数之和（Windows CIM / macOS sysctl） |
| `memory_total_bytes` | 物理内存总量（字节，不取整） |
| `missing_fields` | 查询失败项的 `field=reason` 列表（全部成功时省略） |

明确排除：API key、账号 token、提示词、模型响应、主机名、机器 UUID。

---

## 六、关闭方式

```yaml
# 采集总闸（volatile，即时生效）
- id: product-analytics
  name: '@deepseek-ai/dsh-client-product-analytics'
  config:
    enabled: false

# 导出通道（不关的话，可能把已入队记录发完）
- id: desktop-product-telemetry
  name: '@deepseek-ai/dsh-host-product-telemetry-otel'
  disabled: true
```

**残余行为**：只关 `enabled` 时，`Disabled collection starts no environment queries, reads no analytics identity and accepts no new events; the exporter remains mounted and may finish exporting records already queued.`（README 原文）——即采集停止，但队列里已有的记录仍可能被发出；要彻底静默请两行都关。

**无环境变量开关**：全仓只有 `DSH_PRODUCT_ANALYTICS_OTLP_URL`（改目标地址），没有任何 `…_ENABLED` 类变量。`DSH_TELEMETRY_DISABLED` 只作用于 `session-telemetry-otel`，与本组件无关。

---

## 七、验证

1. 把 `endpoint` 指到本地 collector（或设置 `DSH_PRODUCT_ANALYTICS_OTLP_URL`），观察 `x-channel: dsh_otel_report` 的请求体；
2. 事件为 OTLP JSON logs，`body` 中可见 `event_name` 与属性；
3. 关闭 `enabled` 后重复操作，事件应停止增长（已入队的可能仍有少量）。

---

## 八、源码索引

| 主题 | 位置 |
|---|---|
| 采集策略与事件入口 | `packages/client/product-analytics/src/index.ts` |
| 事件与属性定义 | `packages/client/product-analytics/src/events.ts` |
| 静态环境采集 | `packages/client/product-analytics/src/environment.ts`、`environment-query.ts` |
| 渲染端上报入口 | `packages/client/product-analytics/src/client/index.ts` |
| OTLP 导出器 | `packages/host/product-telemetry-otel/src/index.ts` |
| 组合层挂载 | `packages/bundle/web-app/cordis.patch.yml:37-54` |
| 身份来源 | `packages/account/deepseek-account/src/index.ts`（`getDeviceIdentity`） |
