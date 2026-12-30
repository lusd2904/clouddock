# CloudDockServer v3.0 · 云壳私有云端控制面（MySQL 版）

面向个人与小团队的自托管超级应用宿主服务端（Meta-App OS 控制面），采用 **Node.js 22 + MySQL 8.0 + Docker** 架构，零重型框架依赖，核心能力：

1. **账户与管理员体系**：登录鉴权、管理员建号 / 禁用 / 删号 / 改密 / 重置用户 Key，默认关闭匿名自助注册。
2. **AES-256-GCM 双向加密开放平台**：
   - 服务端首次启动自动随机生成固定 `server_code` 存于 MySQL `system_config`（仅管理员可见、可随机重置或自定义）。
   - 用户各自生成唯一 `userKey`（严禁明文传输），调用开放接口必须通过 `X-CloudDock-Auth` 携带 AES-256-GCM 密文、`±300s` 时间戳与 600s Nonce 防重放保护（支持 `v1` / `v2` AAD 验签）。
   - **应用推送与热更新（`POST /api/v1/open/app/push` / `sdui/push`）**：支持 `web` / `miniapp` / `sdui` 三态形态，一次调用可原子附带主屏小组件与自动化流。
   - **自定义小组件（`POST /api/v1/open/widget/push`）**：6 大标准化模板，支持增量刷新 `payload` 并经 SSE 毫秒直达手机主屏。
   - **通用消息提醒（`POST /api/v1/open/notify`）**：类 Bark 提醒 + 交互式操作按钮 + 异步触发 CloudFlow 自动化流。
   - **AI 直读文档**：内置人类可读页 `GET /docs`、AI 直读 Markdown `GET /docs/api.md`（别名 `/llms.txt`）与结构化 `GET /api/v1/open/spec`。
3. **CloudFlow 7×24 端云自动化引擎 & Circle Store 私有市场**：
   - 支持 `on_message` / `cron` / `webhook` / `manual` 触发器与云端/手机端侧协同动作（含防死循环熔断 `depth <= 3`）。
   - 支持私有小程序 ZIP 包托管、SHA-256 校验与 SSE 静默 OTA 升级。
4. **SideStore 免费无线签名源 + 自建 Anisette v3 + UDID 一键采集**：
   - 内置 `/sidestore/source.json`、`/sidestore/servers.json`、`/anisette` 代理、`/udid` 采集与 `/install/<id>` OTA 引导页。

---

## 一、一键生产部署（自带 MySQL 8.0 + Anisette v3）

```bash
cd CloudDockServer
cp .env.example .env
# 编辑 .env，配置 PUBLIC_BASE_URL、MYSQL_PASSWORD、JWT_SECRET、VAULT_MASTER_KEY 与 ADMIN_PASSWORD
docker compose up -d --build
```

> 若服务器已有独立 MySQL 8.0 实例，可在 `.env` 中将 `MYSQL_HOST` 指向已有数据库，并按 `docker-compose.yml` 头部注释移除内置 `mysql` 服务即可。

反向代理示例见 [deploy/nginx-example.conf](deploy/nginx-example.conf)（使用 SSE `/api/v1/stream` 时务必关闭 `proxy_buffering`）。

## 二、电脑本地开发联调

```bash
cd CloudDockServer
docker compose -f docker-compose.local.yml up -d --build
```

启动后访问：
- Web 控制中心：`http://127.0.0.1:18180/`
- 开放平台标准接口文档：`http://127.0.0.1:18180/docs`
- AI 直读 Markdown 文档：`http://127.0.0.1:18180/docs/api.md`
- 健康检查：`http://127.0.0.1:18180/api/health`
