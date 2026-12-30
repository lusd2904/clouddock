# 云壳 CloudDock 免密直达 URL 与开放应用推送统一接入规范（v1.0）

> 适用对象：接入自托管「云壳 CloudDock (`https://dock.example.com`)」的自有业务平台（如内部看板 `app.example.com`、文档系统 `docs.example.com`、监控平台 `status.example.com` 等）。
> 云壳完整开放接口 AI 直读文档：`https://dock.example.com/docs/api.md`

---

## 一、带 Token 免密直达 URL 规范（`?cd_token=<TOKEN>`）

### 1. URL 入口格式
应用注册到云壳的入口 URL 采用标准 Query 参数 `cd_token`（同时兼容别名 `token`）：

```text
https://<平台域名><目标子路径>?cd_token=<32字节以上随机令牌>
```

示例：
- 核心业务看板：`https://app.example.com/dashboard?cd_token=<TOKEN>`
- 数据分析视图：`https://app.example.com/analytics?cd_token=<TOKEN>`
- 服务健康监控：`https://status.example.com/overview?cd_token=<TOKEN>`
- 私有文档知识库：`https://docs.example.com/?cd_token=<TOKEN>`

### 2. 令牌（`cd_token`）生成与存储安全规范
1. **高熵随机不可预测**：使用密码学安全随机数生成至少 32 字节（64 位 hex 或 43 位 base64url）令牌，严禁使用弱口令、自增 ID 或可猜测拼接串。
2. **不直接复用短期会话 JWT**：普通登录 JWT（如 8 小时过期）不可直接写死在 URL 中，避免隔天失效；`cd_token` 为**长期可吊销的直达交换令牌**，每次换取一份全新的标准短期会话（Cookie / JWT）。
3. **服务端安全落库与比对**：
   - 数据库表（如 `direct_access_tokens`）或受保护服务端环境变量仅保存令牌的 **SHA-256 哈希**（绝不将明文写入源码仓库），绑定目标用户（如 `demo_user`）、备注（`CloudDock`）、启用状态，可随时吊销或轮换。
   - 校验时使用**常量时间比对**（`hmac.compare_digest` / `crypto.timingSafeEqual`）。
4. **防暴力破解限流**：令牌交换接口必须具备 IP 级速率限制（如单 IP 每分钟 ≤ 20 次失败拦截返回 `429`），且不得在日志中打印完整 `cd_token`。

### 3. 后端交换接口规范
- **接口路径**：如 `POST /api/.../auth/cd-token-login`（公开白名单路径，**跳过图形验证码校验**）。
- **请求体**：`{ "token": "<cd_token>" }`（不强制使用 GET Query 传输给后端，防止完整令牌落入反向代理访问日志）。
- **响应行为**：
  - 校验失败：统一返回 `401 Unauthorized`（不暴露用户名是否存在等细节）；
  - 校验通过：签发该绑定用户的**完整标准登录态**（与正常账号密码登录完全一致的 `Set-Cookie` / `token` / `access_token`），直接返回 `200 OK`；
  - 若业务平台开启了图形验证码（如 `captchaEnabled = True`），该专属交换接口必须**绕过验证码**，仅校验高熵 `cd_token`。

### 4. 前端无缝接管与擦除 URL 规范（零闪烁体验）
在前端全局入口（路由前置守卫 `router.beforeEach` / 应用根初始化钩子）中执行：
1. 检测当前 `window.location.search` 是否包含 `cd_token`（或 `token`）；
2. **立刻记录目标纯路径**（保留除 `cd_token` / `token` 外的其他业务查询参数）并**第一时间调用 `window.history.replaceState({}, '', cleanUrl)`** 从浏览器地址栏、历史记录及 `Referer` 头中抹除令牌；
3. 检查本地是否已持有有效登录态（已有且未过期可直接放行，避免每次切回重复换票）；
4. 若尚未登录或登录态已失效：静默调用后端 `POST .../auth/cd-token-login` 换取最新标准 Cookie / JWT 并写入前端既有存储（如 `Cookies.set('Session-Token', ...)` 或 `localStorage`），刷新用户信息状态，**直接渲染目标子页面（如 `/dashboard`）**，全程跳过登录页；
5. 若 `cd_token` 失效/被吊销：静默降级回退正常登录页并提示「快捷令牌已失效，请重新登录」，不得陷入死循环重定向。

---

## 二、向云壳账号推送应用与小组件规范（端到端验收闭环）

完成上线并自测带 `?cd_token=` 直达免密登录后，即可调用云壳开放平台接口将应用入口（及可选主屏小组件）实时推送到目标用户（如 `demo_user`）账号下，完成端到端应用推送闭环。

### 1. 接口文档（以部署实例实时文档为准）
- **AI 直读完整规范**：`https://dock.example.com/docs/api.md`
- **推送接口**：`POST https://dock.example.com/api/v1/open/app/push`
- **加密鉴权头**：`X-CloudDock-Auth: v1.<iv_hex(24)>.<cipher_hex>.<authTag_hex(32)>`（亦支持绑定请求体摘要 AAD 的 `v2` 格式）
  - 密钥：`K = SHA256(serverCode)`（32 字节）
  - 明文 JSON：`{ "userKey": "<目标用户 push_key>", "ts": <当前 Unix 秒>, "nonce": "<随机 16 位 hex>" }`
  - 算法：AES-256-GCM（每次请求必须使用全新随机 `iv` 与 `nonce`，云壳服务端已开启 600 秒防重放校验）

### 2. 获取签名凭据的安全方式（严禁落盘进仓库或打印到日志）
- 请勿在任何源码、提交记录、日志或终端输出中打印明文 `serverCode`、`userKey` 或 `cd_token`。
- 推荐通过环境变量（`CLOUDDOCK_SERVER_CODE`、`CLOUDDOCK_USER_KEY`）或运维密钥管理服务注入；如需由管理员后台查询，可在云壳 Web 控制中心「管理员 → 服务端固定加密 Code」与「账户 → 我的唯一密钥」中安全复制，或从自建 `clouddock` 数据库的 `system_config`（`cfg_key = 'server_code'`）与 `users`（`push_key`）表读取。
- 推送完成后仅记录 `HTTP 状态码`、应用 `id`、是否触发在线设备 SSE 投递（`onlineDelivered`）及小组件更新状态。

### 3. 多入口应用 ID 与联动小组件推送示例（沿用稳定 `id` 实现原地升级，不产生重复图标）

#### A. 多模块业务平台（共享 `ssoGroup: "workspace"`）
| 应用 `id` | `name` | `entry` | `symbol` | `themeColor` | `category` | `pinned` | `sortOrder` |
| :--- | :--- | :--- | :--- | :--- | :--- | :---: | :---: |
| `app.dashboard` | `业务看板` | `https://app.example.com/dashboard?cd_token=<TOKEN>` | `chart.line.uptrend.xyaxis` | `#0284C7` | `自有平台` | `true` | `-40` |
| `app.analytics` | `数据分析` | `https://app.example.com/analytics?cd_token=<TOKEN>` | `waveform.path.ecg` | `#6366F1` | `自有平台` | `true` | `-30` |
| `app.tasks` | `任务中心` | `https://app.example.com/tasks?cd_token=<TOKEN>` | `checklist` | `#D97706` | `自有平台` | `false` | `-5` |

> 推荐在推送 `app.dashboard` 时于 `widgets` 数组中附带 1 张实时「每日指标」（`template: "metric"`, `id: "app.dashboard.summary"`），让手机主屏立刻呈现核心指标卡片（完整 `payload` Schema 见 `https://dock.example.com/docs/api.md`）。

#### B. 文档与知识库平台（独立 `ssoGroup: "docs"`）
| 应用 `id` | `name` | `entry` | `symbol` | `themeColor` | `category` | `pinned` | `ssoGroup` | `sortOrder` |
| :--- | :--- | :--- | :--- | :--- | :--- | :---: | :---: | :---: |
| `app.docs` | `知识文档` | `https://docs.example.com/?cd_token=<TOKEN>` | `text:文` | `#991B1B` | `自有平台` | `true` | `docs` | `-10` |

> 可在 `widgets` 数组中附带 1 张「最近更新文档」（`template: "list"`, `id: "docs.recent.list"`，每行 `jumpUrl` 直达对应文章），实现应用与小组件一次推送联动。

#### C. 运维监控平台（独立 `ssoGroup: "ops"`）
| 应用 `id` | `name` | `entry` | `symbol` | `themeColor` | `category` | `pinned` | `ssoGroup` | `sortOrder` |
| :--- | :--- | :--- | :--- | :--- | :--- | :---: | :---: | :---: |
| `app.monitor` | `服务监控` | `https://status.example.com/?cd_token=<TOKEN>` | `server.rack` | `#312E81` | `自有平台` | `true` | `ops` | `-20` |

> 可搭配 `template: "status"` 的节点健康小组件，并在定时巡检任务中复用 `POST /api/v1/open/widget/push` 增量刷新主屏状态与 `POST /api/v1/open/notify` 推送高优告警提醒。

---

## 三、端到端验收标准
1. 使用全新无痕浏览器 / 独立 `curl` 请求目标直达 URL，确认无需输入账密、无需图形验证码即可直接进入已登录业务页面，且地址栏中 `cd_token` 已被自动擦除；
2. 确认错误/伪造 `cd_token` 返回 `401` 且多次试错触发限流；
3. 调用 `POST https://dock.example.com/api/v1/open/app/push` 返回 `HTTP 200`，目标账号（如 `demo_user`）下应用入口已更新且手机主屏实时收到推送（全程不打印任何明文令牌或密钥）。
