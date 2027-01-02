<div align="center">

# ☁️ 云壳 · CloudDock

**面向个人与小团队的自托管 iOS 超级应用宿主（Meta-App OS）与私有控制面**

[![Platform](https://img.shields.io/badge/iOS-17.0%2B-0284C7?style=flat-square&logo=apple)](https://developer.apple.com/ios/)
[![Swift](https://img.shields.io/badge/Swift-5%20%7C%20SwiftUI%20%7C%20SwiftData-F05138?style=flat-square&logo=swift)](https://swift.org)
[![Server](https://img.shields.io/badge/Node.js-22%20%7C%20MySQL%208.0-10B981?style=flat-square&logo=node.js)](https://nodejs.org)
[![License](https://img.shields.io/badge/License-MIT-6366F1?style=flat-square)](LICENSE)

*免小程序审核 · 三态微应用引擎 · 主屏实时小组件 · 7×24 端云自动化 · AES-256-GCM 开放平台 · SideStore 免费无线更新*

[功能亮点](#-核心功能亮点) · [系统架构](#-系统架构) · [快速开始](#-快速开始) · [免费签名与自建源](#-免费签名与自建-sidestore-更新源) · [AI 开放平台对接](#-开放平台-ai-对接与自定义小组件) · [免密直达规范](docs/CLOUDDOCK_DIRECT_TOKEN_SPEC.md)

</div>

---

## ✨ 为什么做 CloudDock？

如果你有一批自建 Web 平台、内网 NAS 工具、私有监控看板、AI Agent 定时任务或团队内部系统，在 iPhone 上往往会面临这些痛点：
- 浏览器标签页混乱，多平台登录态互相串扰，频繁弹出验证码和重新登录；
- 独立打包成多个原生 iOS App 成本高昂，App Store 审核周期长、不支持内部私有工具；
- 定时任务结果、服务告警与日常指标分散在各种聊天工具里，缺少统一的**手机主屏实时看板 + 可交互提醒中心**。

**CloudDock（云壳）** 提供了一整套**端云一体、完全自托管**的开源方案：
- **客户端（`CloudDock`）**：原生 SwiftUI + SwiftData + WKWebView 沙箱容器（iOS 17+），将你的所有私有 Web 应用、离线静态小程序与零前端原生页面收纳进一个高质感桌面。
- **服务端（`CloudDockServer`）**：零重型框架的 Node.js 22 + MySQL 8.0 控制面，提供实时 SSE 推送、AES-256-GCM 加密开放接口、7×24 自动化引擎、私有应用市场及 SideStore 免费无线更新源。

---

## 🏗 系统架构

```mermaid
flowchart LR
    subgraph Client["📱 CloudDock iOS 客户端 (SwiftUI / SwiftData / iOS 17+)"]
        Desktop["双屏桌面 & 6大模板动态小组件"]
        Engine["三态运行引擎\nWeb 沙箱 / 离线小程序 / SDUI 原生页"]
        SDK["window.CloudShell Native SDK v3\n日历 · OCR · 语音 · 定位 · 扫码 · CloudBus"]
        Vault["本地安全层\nKeychain · FaceID 隐私锁 · 广告拦截 · 多账号隔离"]
    end

    subgraph Server["🖥 CloudDockServer 私有控制面 (Node.js 22 + Docker)"]
        API["Web 控制台 & REST / SSE 实时推送"]
        OpenAPI["AES-256-GCM 开放平台\n/api/v1/open/* & /docs/api.md"]
        Flow["CloudFlow 7×24 端云自动化引擎\non_message · cron · webhook"]
        Store["Circle Store 私有市场 & OTA\nZIP 托管 · SHA-256 校验"]
        Sign["SideStore 私有更新源\n/sidestore/source.json & Anisette v3"]
        DB[("MySQL 8.0\n用户/应用/小组件/凭据密文库")]
    end

    subgraph External["🤖 外部业务平台 / AI Agents / 自动化脚本"]
        Apps["自有 Web 平台 & 内部看板"]
        Agents["AI 编程助手 / 定时巡检脚本"]
    end

    Client <-->|"JWT + SSE 毫秒级长连接"| API
    API --- DB
    OpenAPI --- DB
    Flow --- DB
    Store --- DB
    Sign --- DB
    Agents -->|"X-CloudDock-Auth (AES-256-GCM v1/v2)"| OpenAPI
    Apps <-->|"SSO v1 Ticket / ?cd_token= 免密直达"| Client
    Client -.->|"0 费用无线签名更新"| Sign
```

---

## 🚀 核心功能亮点

### 1. 三态应用运行引擎（Meta-App OS）
- **Web 沙箱应用（`web`）**：支持独立 Cookie 沙箱与 `ssoGroup` 同组登录态共享、后台多实例保活、局域网地址自动优先切换、多账号 Profile 槽位热切换、自定义 User-Agent 与 Userscript / CSS 注入。
- **离线静态小程序（`miniapp`）**：将前端构建产物打包为 `.zip` 托管至服务端，支持本地离线秒开、SHA-256 完整性校验与 SSE `miniapp_update` 静默 OTA 升级及回滚。
- **零前端原生微应用（`sdui`）**：无需编写 HTML/CSS/JS，只需推送声明式 JSON Schema（支持 `header`、`metricGrid`、`chart`、`list`、`markdown`、`input`、`toggle`、`picker`、`button` 等 12 种原生 SwiftUI + Swift Charts 组件），手机端毫秒级热更新渲染。

### 2. 主屏实时动态小组件（6 大标准化模板）
支持 `metric`（核心指标+趋势折线）、`list`（实时清单）、`status`（多节点健康探针）、`markdown`（AI 晨报/富文本简报）、`progress`（任务进度与配额）、`actions`（一键运维快捷面板）。通过开放接口支持**增量刷新 `payload`**，SSE 毫秒直达手机主屏。

### 3. CloudFlow 7×24 端云协同自动化
- 支持 `on_message`（入站消息关键词/级别匹配）、`cron`（服务端 7×24 定时）、`webhook`（外部 HTTP 钩子）与 `manual` 4 种触发器；
- 串联服务端动作（SSRF 防护 Webhook、AI 自动提炼摘要、刷新小组件、发送通知）与**手机端侧动作**（原生语音播报 TTS、写入系统日历、拉起指定应用），内置调用链深度熔断（`depth <= 3`）与冷却保护。

### 4. 类 Bark 交互消息中心 & 开放平台
- 支持任意外部系统通过 AES-256-GCM 加密推送消息到手机「消息中心」，并可选转发 Bark 锁屏通知；
- 支持 `extra.actions` 交互式操作按钮，在消息卡片上即可一键触发服务端代发的安全 Webhook（如重启服务、静默告警）。

### 5. 全硬件 Native SDK（`window.CloudShell`）与能力权限闸门
内置网页与小程序可通过 `window.CloudShell` 安全调用 iOS 原生能力（日历/提醒写入、Vision 离线文档扫描 OCR、语音播报/转文字、GPS 定位、批量扫码、Face ID 核身、CloudBus 跨应用事件总线），并受显式声明 + 运行时弹窗授权双重管控。

### 6. 极客效率与隐私护航
- **全局安全**：Face ID / Touch ID 全局锁与单应用锁、隐私隐藏空间、App 切换防窥遮罩、独立 `VAULT_MASTER_KEY` 加密自动登录凭据库；
- **端内可观测与本地加密备份**：全模块统一 `os.Logger` 结构化日志 + 端内实时日志查看与自动脱敏导出；支持 PBKDF2-SHA256 + AES-256-GCM 本地加密备份（`.cdbackup`）一键导出与合并恢复；
- **零额外 App ID 的系统整合**：内置 6 项 Siri / 快捷指令动作（含系统分享菜单接收网址、后台触发 CloudFlow 与 Webhook），不占用任何额外 Extension App ID，完美兼容免费个人签名与 SideStore；支持 iPad 宽屏自适应与外接键盘快捷键（`⌘K` / `⌘⇧H` / `⌘R` / `⌘[` / `⌘]` / `⌘1~4`），内置中英双语 String Catalog；
- **浏览器增强**：Apple 原生 `WKContentRuleList` 广告/追踪拦截、智能深色/暖纸护眼滤镜、整页转 PDF、离线网页收藏、AI 划词/整页流式速读；
- **内置本地工具箱**：Wi-Fi 局域网电脑传文件、离线 Markdown/JSON/代码/日志查看器、JSON/JWT/Regex/时间戳极客工具箱、6 套动态桌面图标与自定义壁纸。

---

## ⚡ 快速开始

### 一、部署服务端（`CloudDockServer`）

前置要求：安装 Docker 与 Docker Compose。

```bash
git clone https://github.com/lusd2904/clouddock.git
cd clouddock/CloudDockServer

# 1. 复制并修改环境变量（务必替换默认密码与随机密钥）
cp .env.example .env
# 可用以下命令生成强随机密钥：
# openssl rand -hex 32

# 2. 一键启动（包含 MySQL 8.0 + Anisette v3 + CloudDockServer）
docker compose up -d --build
```

> **提示**：
> - 若未配置 `ADMIN_PASSWORD`，首次启动会自动为初始管理员生成一个一次性强密码并打印在容器日志中（`docker compose logs clouddock-server`），请登录后立即修改。
> - 若服务器已有独立 MySQL 8.0，可按 [CloudDockServer/docker-compose.yml](CloudDockServer/docker-compose.yml) 头部注释指向外部数据库。
> - 生产环境建议配合 Nginx 或 Cloudflare Tunnel 提供 HTTPS 反向代理，配置模板见 [CloudDockServer/deploy/nginx-example.conf](CloudDockServer/deploy/nginx-example.conf)（注意对 `/api/v1/stream` 关闭 `proxy_buffering`）。

本地开发联调可使用独立配置：

```bash
cd CloudDockServer
docker compose -f docker-compose.local.yml up -d --build
```

启动完成后访问：
- Web 控制中心：`http://127.0.0.1:18180/`
- 开放平台文档：`http://127.0.0.1:18180/docs`
- AI 直读规范：`http://127.0.0.1:18180/docs/api.md`（别名 `/llms.txt`）

---

### 二、编译运行 iOS 客户端（`CloudDock`）

前置要求：macOS + Xcode 16+ + [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）。

```bash
cd clouddock

# 1. 根据 project.yml 生成 Xcode 工程
xcodegen generate

# 2. 打开工程
open CloudDock.xcodeproj
```

在 Xcode 中完成以下两步即可真机或模拟器运行：
1. 选中 `CloudDock` Target → **Signing & Capabilities** → 选择你自己的 **Team**（个人免费 Apple ID 即可），如有需要可微调 `Bundle Identifier`（默认 `io.clouddock.app`）；
2. 选择模拟器或连接你的 iPhone，点击 **Run (`⌘R`)**。
3. 首次打开 App 后，进入「系统设置 → 云端账户」，填入你部署的服务器地址（如 `https://dock.example.com`）并登录即可同步应用与小组件。

> 如需命令行验证模拟器构建：
> ```bash
> xcodebuild -project CloudDock.xcodeproj -scheme CloudDock \
>   -sdk iphonesimulator -configuration Debug \
>   CODE_SIGNING_ALLOWED=NO build
> ```

---

## 📱 免费签名与自建 SideStore 更新源

如果没有付费 Apple Developer 账号（$99/年），CloudDockServer 原生内置了完整的 **SideStore 0 费用无线安装与 7 天免电脑自动续签体系**：

1. **打包未签名 / 个人签名 IPA**：在 Xcode Archive 导出 `.ipa`（或在本地构建后打包），进入 CloudDockServer Web 控制中心 →「📦 安装包 & UDID」上传 `.ipa`。
2. **自带高速 Anisette v3 服务**：`docker-compose.yml` 已自动拉起 `dadoum/anisette-v3-server`，并由服务端统一反代为：
   - Anisette 列表源：`https://dock.example.com/sidestore/servers.json`
   - 私有更新源：`https://dock.example.com/sidestore/source.json`
   - 一键引导安装页：`https://dock.example.com/install/latest`
3. **手机端 3 步配置**：
   - 使用个人免费 Apple ID 首次在电脑安装 SideStore；
   - 在 iPhone 上下载 WireGuard 并导入引导页提供的 `SideStore.conf`（仅本机回环 `10.7.0.1`，不走外网流量）；
   - 在 SideStore 设置中填入自建 `servers.json` 列表源并添加 `source.json` 私有更新源，之后每次发新版都可在手机上**一键 OTA 升级、脱离电脑自动续签**。
4. 如拥有开发者证书进行 Ad-Hoc 分发，也可直接将 `https://dock.example.com/udid` 发给团队成员一键上报设备 UDID。

---

## 🤖 开放平台 AI 对接与自定义小组件

CloudDock 专为 **AI 编程助手（Cursor / Claude / Antigravity / Codex 等）与自动化脚本**设计了开箱即用的机器直读规范：

- **AI 直读 Markdown**：`GET https://dock.example.com/docs/api.md`（兼容 `/llms.txt`）
- **结构化 JSON Schema**：`GET https://dock.example.com/api/v1/open/spec`
- 只需将你的服务地址 `https://dock.example.com/docs/api.md` 发给任意 AI 助手，即可零偏差生成接入代码！

### 双向加密鉴权（`X-CloudDock-Auth`）
所有 `/api/v1/open/*` 开放接口**严禁明文传输 `userKey`**，必须使用服务端固定加密码 `CLOUDDOCK_SERVER_CODE` 派生的 `SHA256` 密钥，对 `{ userKey, ts, nonce }` 进行 **AES-256-GCM** 加密（支持 `v1` 与带请求体 AAD 防篡改校验的 `v2` 格式），服务端同时校验 `±300s` 时间窗口与 600s 内存 Nonce 防重放。

### 示例：Python 推送应用 + 主屏小组件（增量实时刷新）

```python
import hashlib, json, os, time, requests
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

BASE_URL = os.environ["CLOUDDOCK_BASE_URL"]      # 如 https://dock.example.com
USER_KEY = os.environ["CLOUDDOCK_USER_KEY"]      # App「云端账户」中获取的 cdk_...
SERVER_CODE = os.environ["CLOUDDOCK_SERVER_CODE"] # 管理员控制台获取的固定加密 Code

def make_auth_v2(method: str, path: str, raw_body: bytes) -> str:
    key = hashlib.sha256(SERVER_CODE.encode("utf-8")).digest()
    iv = os.urandom(12)
    payload = json.dumps({
        "userKey": USER_KEY,
        "ts": int(time.time()),
        "nonce": os.urandom(8).hex(),
    }, separators=(",", ":")).encode("utf-8")
    aad = f"{method.upper()}\n{path}\n{hashlib.sha256(raw_body).hexdigest()}".encode("utf-8")
    ct = AESGCM(key).encrypt(iv, payload, aad)
    return f"v2.{iv.hex()}.{ct[:-16].hex()}.{ct[-16:].hex()}"

body = {
    "id": "app.demo.metric",
    "title": "核心业务监控",
    "template": "metric",
    "size": "medium",
    "accentHex": "#0284C7",
    "payload": {
        "value": "+3.86%",
        "unit": "当日活跃增长",
        "delta": "+0.92% 较昨日",
        "trend": "up",
        "sparkline": [100.0, 100.8, 101.5, 102.9, 103.86],
        "footer": "实时统计 · 运行正常",
        "jumpUrl": "https://app.example.com/metrics",
    },
}
raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
resp = requests.post(
    f"{BASE_URL}/api/v1/open/widget/push",
    headers={
        "Content-Type": "application/json",
        "X-CloudDock-Auth": make_auth_v2("POST", "/api/v1/open/widget/push", raw),
    },
    data=raw,
    timeout=10,
)
print(resp.status_code, resp.json())
```

---

## 🔗 免密直达与自有平台接入规范

如果你希望自有 Web 平台在云壳内打开时无需重复输入账号密码与图形验证码，CloudDock 提供两种标准化方案：
1. **CloudDock SSO v1**：通过 `window.CloudShell.getSSOTicket()` 签发 30 秒一次性 Ticket，由业务后端调用 `POST /api/v1/sso/verify` 核验消费。
2. **`?cd_token=` 免密直达规范**：适用于无侵入接入现有系统（含图形验证码绕过、前端 `history.replaceState` 立即擦除 URL 令牌、常量时间 SHA-256 校验与限流防护），详见完整文档 👉 [**docs/CLOUDDOCK_DIRECT_TOKEN_SPEC.md**](docs/CLOUDDOCK_DIRECT_TOKEN_SPEC.md)。

---

## 🛡 安全与隐私说明

- **完全自托管、零遥测**：客户端与服务端均不连接任何第三方统计或闭源云端服务器，默认服务器地址留空，全部数据归你私有 MySQL 与本地设备所有。
- **多层加密存储**：
  - iOS 端 JWT 与自动登录凭据全部写入系统 **Keychain**（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）；
  - 服务端用户密码采用高强度随机盐 `scrypt` 哈希 + 常量时间比对（含防用户枚举伪校验）；
  - 自动登录云同步凭据与 Webhook 敏感请求头采用独立 `VAULT_MASTER_KEY` 进行 **AES-256-GCM** 加密落库；
  - 服务端代发 Webhook 与拉取请求均内置严格 **SSRF 内网拦截**（支持管理员按需配置 `INTERNAL_WEBHOOK_ALLOWLIST`）。
- **开源仓库安全红线**：部署前请务必修改 `.env` 中的 `MYSQL_PASSWORD`、`JWT_SECRET`、`VAULT_MASTER_KEY`、`ADMIN_PASSWORD`，切勿将 `.env`、签名证书（`.p12` / `.mobileprovision`）或用户密钥提交至版本控制。

---

## 📂 目录结构

```text
.
├── CloudDock/                      # iOS 客户端源码 (SwiftUI + SwiftData)
│   ├── App/                        # 应用入口与根容器调度
│   ├── Core/                       # 沙箱 WebView 池、账户同步、硬件桥接、广告拦截、Wi-Fi 快传等
│   ├── Models/                     # SwiftData 模型（应用、小组件、SDUI、自动登录、自动化流等）
│   ├── Resources/                  # AppIcon 资源与内置离线工具（广告规则、极客工具箱、文件查看器）
│   ├── Theme/                      # 玻璃拟态视觉令牌与多主题背景
│   └── Views/                      # 桌面、应用舞台、底栏导航与各类设置/工具面板
├── CloudDockServer/                # Node.js 22 + MySQL 8.0 私有控制面
│   ├── src/                        # server.mjs / security.mjs / auth.mjs / db.mjs / flows.mjs / docs.mjs + routes/ + Web UI
│   ├── tests/                      # Node 原生单元测试（鉴权、AES-256-GCM、SSRF、Cron/Flow）
│   ├── deploy/                     # Nginx HTTPS 反向代理示例
│   ├── docker-compose.yml          # 生产一键编排（MySQL + Anisette v3 + Server）
│   └── docker-compose.local.yml    # 本地开发联调编排
├── CloudDockTests/                 # XCTest 核心单元测试（Zip 防护、加密备份、沙箱 UUID、脱敏日志等）
├── CloudDockUITests/               # XCUITest 自动化烟雾测试套件
├── .github/workflows/ci.yml        # GitHub Actions 双端自动构建与测试流水线
├── docs/                           # 技术接入规范（免密直达与开放推送协议）
├── project.yml                     # XcodeGen 工程声明文件
├── LICENSE                         # MIT 开源协议
└── README.md                       # 项目说明文档
```

---

## 📄 开源协议

本项目基于 [MIT License](LICENSE) 开源，欢迎 Fork、自托管部署与提交 Pull Request。
