# DSH 用户数据收集与隐私配置指南

本文基于对 DeepSeek Harness（当前版本对应 DSH `0.2.3-alpha.3`）配置面与外发通道的静态梳理，整理个人用户在日常使用中可能涉及的数据收集与本地留存机制，并提供对应的调整方式，供按个人隐私偏好参考配置。

---

## 一、重点关注项总览（涉及内容与使用行为外发）

下表列出**默认开启、且会向外部服务端发送会话内容、提问原文或使用行为信息**的项目。这些项目关闭后对日常核心对话与工具使用基本没有影响，适合有隐私顾虑的个人用户优先了解与调整。

| 关注分类                | 项目 / 通道                                              | 涉及的数据内容                                                                                                                                     | 默认状态与调整方式                                 | 配置参考                    |
| ------------------- | ---------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------- | ----------------------- |
| **优先关注**<br>（会话内容）  | `session-log-deepseek`                               | 每次调用官方 DeepSeek API 时，随请求体附带会话日志增量（`dsh_session_log`，单次 ≤8 MiB），包含完整 canonical 会话事件                                                         | 默认开启；有 UI 开关（设置 → 通用），也支持配置文件关闭           | 可先在设置页关闭，或写入全局配置统一管理    |
| **优先关注**<br>（会话内容）  | `session-telemetry-otel`<br>（及反馈触发入口）                | 在点按赞/踩、编辑备注、撤回或使用 `/feedback` 时，按批通过 OTLP 上传尚未发送的整段会话前缀与上下文，附带匿名 `user.id`                                                                  | 默认 `FEEDBACK_ONLY`；无 UI 开关，需通过配置文件或环境变量关闭 | 建议通过配置关闭，并按需停用反馈入口以减少误触 |
| **优先关注**<br>（提问原文）  | `web-deepseek-api`<br>（`sendOriginalQuestion`）       | 每次调用 DeepSeek 联网搜索时，除搜索词 `query` 与 `count` 外，附带触发搜索的最后一条用户原始提问（去空白、截断 128 字）作为 `ori_question`                                               | 默认开启；有配置项，但设置页未展示该字段                      | 建议在配置中关闭原始提问附带，保留正常搜索功能 |
| **建议关注**<br>（行为与环境） | `product-analytics` +<br>`desktop-product-telemetry` | 桌面端 25 类交互事件与属性（其中 `plugin_install_click` 含用户输入的 `input_value`）、登录后关联 `user_id`/`device_id`/`app_version`，以及静态硬件环境（OS 版本/架构、CPU 型号、核数、内存总量） | 默认开启；无 UI 开关，且无环境变量开关，仅支持通过配置文件关闭         | 建议在配置中一并关闭采集与 OTLP 上报组件 |

---

## 二、调整方式：UI 开关与全局配置

### 2.1 客户端 UI 开关

目前在上述项目中，仅有 **`session-log-deepseek`** 提供了界面开关：

- 打开客户端 **设置 → 通用**，关闭对应的会话日志上传选项即可。

其余项目均未在设置界面中提供入口，需要通过配置文件进行调整。

### 2.2 全局 `cordis.patch.yml` 配置

推荐将相关配置统一写入**全局 `cordis.patch.yml`**，使其在所有 profile 下保持一致生效：

- **Windows 默认路径**：`%USERPROFILE%\.dsh\cordis.patch.yml`
- **macOS / Linux 默认路径**：`~/.dsh/cordis.patch.yml`
- 若设置了自定义环境变量 `$DSH_HOME`，则对应 `$DSH_HOME/cordis.patch.yml`（如仅希望作用于桌面端，也可写入对应的 profile 配置，例如 `profiles/desktop/cordis.patch.yml`）。

将以下内容合并到你的全局 `cordis.patch.yml` 中：

```yaml
# 1) 随官方 DeepSeek API 请求附带的会话日志上传
#    对应功能：关闭后，每次调用官方 API 时不再随请求体额外携带会话日志增量
#    （与「设置 → 通用」中的界面开关等效，写入全局配置便于统一维护）
- id: session-log-deepseek
  name: '@deepseek-ai/dsh-session-log-deepseek'
  config:
    enabled: false

# 2) 反馈触发的 OTLP 会话遥测上传
#    对应功能：停用后，点按赞/踩或提交反馈时不再向遥测收集器上传整段会话前缀与上下文
- id: session-telemetry-otel
  disabled: true

# 3) 桌面端产品分析采集
#    对应功能：关闭桌面端 25 类交互事件、硬件环境信息采集，以及插件安装输入串等属性记录
- id: product-analytics
  config:
    enabled: false

# 4) 桌面端产品分析 OTLP 传输组件
#    对应功能：与上一项配合使用，停用对应的宿主端产品分析数据发送通道
- id: desktop-product-telemetry
  disabled: true

# 5) 反馈界面与命令入口（可选）
#    对应功能：依次隐藏消息赞/踩按钮与反馈弹窗、停用本地反馈记录、禁用 /feedback 命令
#    若希望彻底避免误触反馈操作，可保留此段；若仅需保留本地记录可省略
- id: ui-message-feedback
  disabled: true
- id: message-feedback
  disabled: true
- id: command-feedback
  disabled: true

# 6) DeepSeek 联网搜索附带原始提问
#    对应功能：保留联网搜索能力本身，但不再将最后一条用户原始提问（ori_question）随搜索请求一并发送
- id: web-deepseek-api
  config:
    sendOriginalQuestion: false
```

> **关于环境变量的补充说明**：DSH 提供的 `DSH_TELEMETRY_DISABLED`（设为任意非空值）和 `DSH_TELEMETRY_MODE=DISABLED` **仅对 `session-telemetry-otel` 生效**，不会影响桌面端的 `product-analytics`。因此，通过全局 `cordis.patch.yml` 统一管理通常更加完整。

---

## 三、其他数据机制总览（标识、鉴权与本地留存）

下表列出其余与数据关联或本地留存相关的机制。它们通常不直接外发对话正文，或者与账号登录、会话恢复、版本更新等基础能力绑定，建议结合个人使用习惯进行权衡。

| 关注分类                 | 项目 / 通道                                      | 涉及的数据内容                                                                                                                           | 默认状态与调整方式                                               | 配置参考                                                |
| -------------------- | -------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------- | --------------------------------------------------- |
| **按需权衡**<br>（跨会话标识）  | `anonymous-user-id` 及请求头                     | `$DSH_HOME/.anonymous-user-id` 中的持久化随机 UUID（不含机器/账号信息）；除随遥测外发外，还会无条件写入官方模型请求的 `x-deepseek-harness-user-id` 请求头（另附 `session-id` 头） | 常驻；无配置开关                                                | 若希望减少跨会话关联，可在启动前定期清理/轮换该文件，或使用非 DeepSeek 路由         |
| **按需权衡**<br>（账号鉴权）   | `deepseek-account` 登录                        | 登录与设备鉴权时，向 DeepSeek 账号服务发送 `device_id`、`device_model`、`os_version`                                                                | 账号登录必需；无配置开关                                            | 使用官方账号登录时的常规鉴权信息；若不希望绑定设备信息，可选择不登录账号、仅使用 API Key 路由 |
| **常规保持**<br>（仅本地留存）  | 本地会话与反馈落盘<br>（`session-persistence-jsonl` 等） | 在本机持久化存储会话历史、索引缓存及本地反馈备注，本身不产生网络外发                                                                                                | 默认开启；仅支持整行禁用，但会导致恢复会话、回退与历史搜索失效                         | 关闭前文外发通道后仅存本地，建议保持默认并依赖系统磁盘加密与本机账号权限保护              |
| **常规保持**<br>（基础版本信息） | 桌面端自动更新检查<br>（`electron-updater`）            | 访问 `app-update.yml` 指定的更新源，仅携带客户端版本号与平台信息（伴随常规网络请求 IP）                                                                            | 默认开启；Cordis 层无开关，可通过移除/改名 `resources\app-update.yml` 停用 | 建议保留以便及时获取修复与安全更新；离线或严格受控环境可按需停用                    |
| **常规保持**<br>（基础版本信息） | 模型请求 `user-agent`                            | 每次模型请求固定携带 `dsh/<version>`，仅含客户端版本号，不含个人身份信息                                                                                      | 固定行为；无配置开关                                              | 属于常规客户端标识，通常无需处理                                    |

---

## 四、详细说明文档

如需了解各项配置的可选参数、默认值以及在源码中的具体实现位置，请参阅以下分主题说明文档：

1. **[会话日志上传与反馈遥测](./docs/session-data-and-feedback.md)**
   覆盖 `session-log-deepseek`、`session-telemetry-otel`，以及 `ui-message-feedback` / `message-feedback` / `command-feedback` 的配置字段、工作模式、环境变量边界与源码位置。
2. **[桌面端产品分析与行为上报](./docs/product-analytics.md)**
   覆盖 `product-analytics` 与 `desktop-product-telemetry` 的全部可配字段、静态硬件环境采集范围、25 类上报事件清单（含 `plugin_install_click.input_value` 等属性说明）与源码位置。
3. **[联网搜索与请求附带信息](./docs/search-and-request-metadata.md)**
   覆盖 `web-deepseek-api` 的隐藏配置项（含 `sendOriginalQuestion`）、`anonymous-user-id` 与模型请求头（`x-deepseek-harness-user-id`、`session-id`、`user-agent`）的实现机制，以及 `plugin-package-inventory-deepseek` 的补充核查说明。
4. **[账号鉴权、自动更新与本地持久化](./docs/account-updates-and-local-storage.md)**
   覆盖 `deepseek-account` 登录设备字段、`electron-updater` 更新检查机制，以及 `session-persistence-jsonl`、`session-projection-cache`、`session-query-sqlite`、`session-log-export` 等本地存储配置与代码出处。

---

## 许可协议

本仓库内容（文档、表格与说明文字）采用 <a href="https://creativecommons.org/licenses/by-nc-sa/4.0/">CC BY-NC-SA 4.0</a> 授权。
