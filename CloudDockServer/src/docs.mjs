export function buildAiMarkdownDocs(base) {
  const urlParsed = new URL(base);
  const port = urlParsed.port || (urlParsed.protocol === 'https:' ? '443' : '80');
  return `# CloudDock Open API Specification (v3.0 · Meta-App OS)

> 机器与 AI 直读规范文档。直接将本页地址 \`${base}/docs/api.md\`（或 \`${base}/llms.txt\`）提供给任意 AI 编程助手即可零偏差完成接入。完全向后兼容 v2.1 全部接口与字段。

## 1. 服务基础信息

- **Protocol Version**: \`3.0\`（向后兼容 \`v2.1\`）
- **Base URL**: \`${base}\`
- **Port**: \`${port}\`（容器内部监听端口 \`18180\`）
- **JSON Schema**: \`${base}/api/v1/open/spec\`
- **Web Docs**: \`${base}/docs\`
- **推荐环境变量**:
  - \`CLOUDDOCK_BASE_URL=${base}\`
  - \`CLOUDDOCK_USER_KEY=cdk_...\`（用户在 App「系统设置 → 账户」或 Web 控制台自行生成）
  - \`CLOUDDOCK_SERVER_CODE=...\`（管理员在「管理员设置」获取的服务端固定加密 Code）

---

## 2. 强制加密鉴权（AES-256-GCM + Nonce 防重放）

所有 \`/api/v1/open/*\` 开放接口 **禁止** 在 URL、Body 或 Header 中明文发送 \`userKey\`，必须构造请求头 \`X-CloudDock-Auth\`：

- **Header 名称**: \`X-CloudDock-Auth\`
- **格式**:
  - \`v1\`（标准兼容）: \`v1.<iv_hex(24)>.<cipher_hex>.<authTag_hex(32)>\`
  - \`v2\`（可选强化防篡改）: \`v2.<iv_hex(24)>.<cipher_hex>.<authTag_hex(32)>\`，使用 GCM AAD 绑定请求上下文：\`AAD = METHOD + "\\n" + PATHNAME + "\\n" + SHA256_HEX(rawBody)\`
- **算法**: \`AES-256-GCM\`
- **密钥派生**: \`K = SHA256(UTF8(CLOUDDOCK_SERVER_CODE))\`（32 字节）
- **随机 IV**: 每次请求生成 12 字节随机数（Hex 长度 24）
- **明文 JSON**:
  \`\`\`json
  {"userKey":"cdk_你的用户Key","ts":1767000000,"nonce":"16位随机hex"}
  \`\`\`
- **双重防重放保护**:
  1. \`ts\` 为当前 Unix 秒级时间戳，服务端严格校验 \`±300\` 秒窗口；
  2. 服务端维护 **600 秒内存 Nonce / 凭证去重表**，同一 \`X-CloudDock-Auth\` 或同一 \`(userKey, nonce)\` 在 600 秒内重放将直接返回 \`401\`；**每次请求都必须重新生成随机 \`iv\` 与 \`nonce\`**。

### Python 3 完整加密与调用示例（依赖 \`pip install cryptography requests\`）

\`\`\`python
import hashlib, json, os, time, requests
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

BASE_URL = os.environ.get("CLOUDDOCK_BASE_URL", "${base}")
USER_KEY = os.environ["CLOUDDOCK_USER_KEY"]
SERVER_CODE = os.environ["CLOUDDOCK_SERVER_CODE"]

def make_auth_header(user_key: str, server_code: str, method: str = "", path: str = "", raw_body: bytes = b"", use_v2: bool = False) -> str:
    key = hashlib.sha256(server_code.encode("utf-8")).digest()
    iv = os.urandom(12)
    payload = json.dumps({
        "userKey": user_key,
        "ts": int(time.time()),
        "nonce": os.urandom(8).hex(),
    }, separators=(",", ":")).encode("utf-8")
    aad = None
    ver = "v1"
    if use_v2:
        ver = "v2"
        body_sha = hashlib.sha256(raw_body).hexdigest()
        aad = f"{method.upper()}\\n{path}\\n{body_sha}".encode("utf-8")
    encrypted = AESGCM(key).encrypt(iv, payload, aad)
    ciphertext, tag = encrypted[:-16], encrypted[-16:]
    return f"{ver}.{iv.hex()}.{ciphertext.hex()}.{tag.hex()}"

# 示例：一次调用同时推送应用 + 主屏小组件 + 自动化流
body_obj = {
    "id": "app.demo",
    "name": "业务看板",
    "url": "https://app.example.com/dashboard",
    "category": "自有平台",
    "symbol": "chart.line.uptrend.xyaxis",
    "themeColor": "#0284C7",
    "widget": {
        "title": "每日核心指标",
        "subtitle": "实时业务信号",
        "template": "metric",
        "size": "medium",
        "accentHex": "#0284C7",
        "payload": {
            "value": "+3.42%",
            "unit": "今日活跃增长",
            "delta": "+1.18% 较昨日",
            "trend": "up",
            "sparkline": [100, 100.8, 101.2, 102.1, 103.42],
            "footer": "更新于 14:30 · 运行正常"
        }
    }
}
raw = json.dumps(body_obj, ensure_ascii=False).encode("utf-8")
r = requests.post(
    f"{BASE_URL}/api/v1/open/app/push",
    headers={
        "Content-Type": "application/json",
        "X-CloudDock-Auth": make_auth_header(USER_KEY, SERVER_CODE, "POST", "/api/v1/open/app/push", raw, use_v2=True),
    },
    data=raw,
    timeout=10,
)
print(r.status_code, r.json())
\`\`\`

### Node.js (v18+) 零依赖示例（请保存为 \`demo.mjs\` 并通过 \`node demo.mjs\` 运行）

\`\`\`javascript
// 保存为 demo.mjs，直接执行：node demo.mjs（无需 package.json 配置 type: module）
import crypto from 'node:crypto';

const BASE_URL = process.env.CLOUDDOCK_BASE_URL || '${base}';
const USER_KEY = process.env.CLOUDDOCK_USER_KEY;
const SERVER_CODE = process.env.CLOUDDOCK_SERVER_CODE;

export function makeAuthHeader(userKey, serverCode, v2 = null) {
  const key = crypto.createHash('sha256').update(String(serverCode), 'utf8').digest();
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  let ver = 'v1';
  if (v2) {
    ver = 'v2';
    const bodySha = crypto.createHash('sha256').update(Buffer.from(v2.rawBody || '', 'utf8')).digest('hex');
    cipher.setAAD(Buffer.from(\`\${v2.method.toUpperCase()}\\n\${v2.pathname}\\n\${bodySha}\`, 'utf8'));
  }
  const payload = JSON.stringify({
    userKey,
    ts: Math.floor(Date.now() / 1000),
    nonce: crypto.randomBytes(8).toString('hex')
  });
  const encrypted = Buffer.concat([cipher.update(payload, 'utf8'), cipher.final()]);
  return \`\${ver}.\${iv.toString('hex')}.\${encrypted.toString('hex')}.\${cipher.getAuthTag().toString('hex')}\`;
}

// 示例：单独刷新主屏小组件实时数据（增量更新 payload，自动保留原有标题与模板）
const rawBody = JSON.stringify({
  id: 'app.demo.metric',
  payload: {
    value: '+4.15%',
    unit: '今日活跃增长',
    delta: '+1.85% 较昨日',
    trend: 'up',
    sparkline: [100, 101.2, 102.4, 103.6, 104.15],
    footer: '每日汇总 · 15:00'
  }
});

const res = await fetch(\`\${BASE_URL}/api/v1/open/widget/push\`, {
  method: 'POST',
  headers: {
    'Content-Type': 'application/json',
    'X-CloudDock-Auth': makeAuthHeader(USER_KEY, SERVER_CODE, {
      method: 'POST',
      pathname: '/api/v1/open/widget/push',
      rawBody
    })
  },
  body: rawBody
});
console.log(res.status, await res.json());
\`\`\`

---

## 3. 接口一：推送应用 + 原子联动小组件与自动化流

- **Endpoint**: \`POST ${base}/api/v1/open/app/push\`
- **Headers**: \`Content-Type: application/json\`, \`X-CloudDock-Auth: v1....\`（或 \`v2....\`）
- **核心亮点**: 支持 \`web\` / \`miniapp\` / \`sdui\` 三种形态；一次调用即可将应用注册到手机云壳桌面，并同时通过 \`widget\`/\`widgets\` 和 \`flow\`/\`flows\` 原子生成主屏实时小组件与 7×24 自动化流！

### 应用参数清单

| 参数 | 类型 | 必填 | 说明 |
| :--- | :--- | :--- | :--- |
| \`name\` | string | **是** | 应用名称（建议 2–12 字） |
| \`url\` | string | web/miniapp 必填 | 入口地址（允许 \`https://\` 或 \`http://\`，兼容别名 \`entry\`；\`appKind="sdui"\` 时可省略，自动设为 \`clouddock-sdui://<id>\`） |
| \`id\` | string | 否 | 固定应用 ID（传同一 \`id\` 或同 \`url\` 时幂等更新；非本人记录将被拒绝 \`403\`） |
| \`appKind\` | string | 否 | 应用形态：\`web\`（默认）/ \`miniapp\`（离线小程序）/ \`sdui\`（零前端原生微应用） |
| \`sduiSchema\` | object | sdui 必填 | 当 \`appKind="sdui"\` 时的原生微应用 UI Schema（见第 8 章） |
| \`permissions\` | string[] | 否 | 声明的端侧硬件权限数组（如 \`["calendar.write","ocr","speech","location"]\`） |
| \`offlineZipUrl\` | string | 否 | 私有小程序离线 ZIP 包下载地址（HTTPS） |
| \`offlineVersion\` | string | 否 | 私有小程序离线包版本号（如 \`1.2.0\`） |
| \`offlineSha256\` | string | 否 | 私有小程序离线 ZIP 包 SHA-256 完整性校验值 |
| \`subtitle\` | string | 否 | 一句话简介 |
| \`lanUrl\` | string | 否 | 局域网优先地址 |
| \`category\` | string | 否 | 桌面分类（默认「自有平台」） |
| \`symbol\` | string | 否 | SF Symbol 名称或汉字印章 \`text:云\`（默认 \`cloud.fill\`） |
| \`themeColor\` | string | 否 | 图标渐变主色 Hex（如 \`#0284C7\`） |
| \`iconUrl\` | string | 否 | 自定义满幅图标 URL（\`https://\`） |
| \`iconBase64\` | string | 否 | 自定义满幅图标 DataURI（\`PNG\`/\`JPEG\`/\`WebP\`，1:1 正方形，180~1024px，≤512KB） |
| \`sortOrder\` | number | 否 | 排序权重（越小越靠前，默认 50） |
| \`pinned\` | boolean | 否 | 是否固定底部 Dock（**默认 \`false\`**） |
| \`ssoGroup\` | string | 否 | 同组名应用共享 Cookie/登录态（如 \`workspace\`） |
| \`keepAlive\` | boolean | 否 | 是否后台保活（默认 \`true\`） |
| \`allowInsecureTLS\` | boolean | 否 | 是否允许内网自签名 HTTPS 证书（默认 \`false\`） |
| \`requireLock\` | boolean | 否 | 打开该应用是否需要面容/指纹锁（默认 \`false\`） |
| \`isHidden\` | boolean | 否 | 是否归入隐私隐藏空间（默认 \`false\`） |
| \`userAgent\` | string | 否 | 自定义 WebView User-Agent |
| \`edgeSwipeBack\` | boolean | 否 | 是否启用左滑返回手势（默认 \`true\`） |
| \`message\` | string | 否 | 可选推送弹窗提示语 |
| \`widget\` / \`widgets\` | object / array | 否 | **随应用一并创建/更新的主屏自定义小组件**（自动绑定 \`appId = app.id\`） |
| \`flow\` / \`flows\` | object / array | 否 | **随应用一并创建/更新的 CloudFlow 自动化流** |

### 自定义图标尺寸规范（服务端严格校验魔数与像素）

- **比例**: 必须为 \`1:1\` 正方形（允许 ±8px 误差）
- **分辨率**: 推荐 \`512×512 px\`（允许 \`180×180\` ~ \`1024×1024 px\`）
- **格式**: 严格校验二进制文件头魔数，仅允许 \`PNG\`、\`JPEG\`、\`WebP\`，单张体积 \`<= 512 KB\`
- **圆角**: 上传直角满幅图即可，客户端自动裁切 iOS Squircle 圆角

---

## 4. 接口二：独立推送 / 增量刷新 / 移除自定义小组件

适合定时任务、行情轮询、集群探针、AI 晨报等后台服务随时刷新手机主屏卡片，**通过 SSE \`widget_upsert\` / \`widget_delete\` 毫秒级直达手机主屏**。

- **推送 / 增量刷新**: \`POST ${base}/api/v1/open/widget/push\`
- **移除小组件**: \`POST ${base}/api/v1/open/widget/remove\` 或 \`DELETE ${base}/api/v1/open/widget/remove\`（Body: \`{"id":"..."}\`）
- **支持批量**: \`POST /api/v1/open/widget/push\` 既可传单个小组件对象，也可传 \`{"widgets": [ ... ]}\` 批量更新。
- **增量刷新特性**: 若指定 \`id\` 的小组件已存在且归属于当前用户，本次请求可**仅传 \`id\` 与 \`payload\`**，服务端自动保留原有 \`title\` / \`subtitle\` / \`template\` / \`size\` / \`accentHex\` / \`appId\` 等元数据，只刷新数据载荷与更新时间！

### 小组件字段清单

| 参数 | 类型 | 必填 | 说明 |
| :--- | :--- | :--- | :--- |
| \`id\` | string | 建议必填 | 小组件唯一 ID（最长 80 字，同一 ID 幂等更新） |
| \`title\` | string | 新建必填 | 小组件标题（最长 80 字；增量更新已有 ID 时可省略） |
| \`subtitle\` | string | 否 | 副标题说明（最长 140 字） |
| \`appId\` | string | 否 | 关联的应用 ID（点击卡片头部可直达对应应用） |
| \`template\` | string | 否 | 渲染模板：\`metric\` / \`list\` / \`status\` / \`markdown\` / \`progress\` / \`actions\`（默认 \`metric\`） |
| \`size\` | string | 否 | 卡片尺寸：\`small\`（半宽）/ \`medium\`（通栏中卡，默认）/ \`large\`（通栏大卡） |
| \`accentHex\` | string | 否 | 主题强调色 Hex（默认 \`#0284C7\`） |
| \`sourceMode\` | string | 否 | 数据模式：\`push\`（服务端推送，默认）或 \`pull\`（客户端按 \`dataUrl\` 定时拉取） |
| \`dataUrl\` | string | 否 | 当 \`sourceMode="pull"\` 时的 JSON 数据源地址 |
| \`refreshSeconds\` | number | 否 | 拉取间隔秒数（默认 \`300\`，最小 \`30\`） |
| \`payload\` | object | **是** | 与 \`template\` 对应的结构化渲染数据（见下方 6 大模板规范） |
| \`sortOrder\` | number | 否 | 主屏排序权重（越小越靠前，默认 50） |
| \`isEnabled\` | boolean | 否 | 是否在主屏显示（默认 \`true\`） |

### 全部 6 种小组件模板 \`payload\` 精确 Schema 与真实示例

#### 模板 1：\`metric\`（核心指标卡 — 例：业务增长 / 关键指标监控）
\`\`\`json
{
  "id": "app.demo.metric",
  "title": "核心业务监控",
  "subtitle": "实时 KPI 指标",
  "template": "metric",
  "size": "medium",
  "accentHex": "#0284C7",
  "payload": {
    "value": "+3.86%",
    "unit": "当日活跃增长",
    "delta": "+0.92% 较上周均值",
    "trend": "up",
    "sparkline": [100.0, 100.6, 101.4, 102.9, 103.86],
    "items": [
      { "label": "在线会话", "value": "12,480" },
      { "label": "成功率", "value": "99.94%" },
      { "label": "P99 延迟", "value": "42ms" }
    ],
    "footer": "更新于 14:55 · 自动监控运行中",
    "jumpUrl": "https://app.example.com/metrics"
  }
}
\`\`\`

#### 模板 2：\`list\`（实时列表卡 — 例：项目动态 / 告警清单）
\`\`\`json
{
  "id": "news.hot.list",
  "title": "项目与资讯速报",
  "subtitle": "今日精选 12 条",
  "template": "list",
  "size": "medium",
  "accentHex": "#312E81",
  "payload": {
    "items": [
      {
        "title": "v3.0 核心网关性能优化方案评审",
        "subtitle": "后端架构组 · 进行中",
        "value": "剩 4 天",
        "badge": "重点",
        "badgeColor": "#EF4444",
        "jumpUrl": "https://news.example.com/item/8801"
      },
      {
        "title": "自动化集成测试流水线升级完成",
        "subtitle": "质量工程组 · 今日发布",
        "value": "今日新增",
        "badge": "已完成",
        "badgeColor": "#10B981",
        "jumpUrl": "https://news.example.com/item/8802"
      }
    ],
    "footer": "点击条目直接进入详情页",
    "jumpUrl": "https://news.example.com"
  }
}
\`\`\`

#### 模板 3：\`status\`（健康探针卡 — 例：多节点集群监控）
\`\`\`json
{
  "id": "cluster.nodes.status",
  "title": "集群节点探针",
  "subtitle": "私有云高可用节点",
  "template": "status",
  "size": "medium",
  "accentHex": "#10B981",
  "payload": {
    "summary": "4/4 节点在线 · 全部服务健康",
    "items": [
      { "name": "主控网关", "status": "ok", "latencyMs": 18, "detail": "app.example.com" },
      { "name": "资讯平台", "status": "ok", "latencyMs": 24, "detail": "news.example.com" },
      { "name": "文档知识库", "status": "ok", "latencyMs": 21, "detail": "docs.example.com" },
      { "name": "任务调度器", "status": "warn", "latencyMs": 86, "detail": "同步中" }
    ]
  }
}
\`\`\`
> \`status\` 允许值：\`ok\`（绿）/ \`warn\`（黄）/ \`error\`（红）/ \`unknown\`（灰）。

#### 模板 4：\`markdown\`（富文本简报卡 — 例：AI 每日晨报）
\`\`\`json
{
  "id": "ai.morning.brief",
  "title": "AI 每日工作晨报",
  "subtitle": "08:30 自动生成",
  "template": "markdown",
  "size": "large",
  "accentHex": "#6366F1",
  "payload": {
    "markdown": "### 今日核心关注\\n- **服务健康**：全部核心网关 24h 可用率 99.98%\\n- **迭代进展**：v3.0 开源发布清单完成 95%\\n- **待办提醒**：下午 15:00 进行性能压测复盘",
    "highlights": ["服务稳定", "发布就绪"],
    "jumpUrl": "https://app.example.com/brief"
  }
}
\`\`\`

#### 模板 5：\`progress\`（进度与配额卡 — 例：巡检任务 / 额度消耗）
\`\`\`json
{
  "id": "ops.quota.progress",
  "title": "资源与任务进度",
  "subtitle": "本月配额 & 批量任务",
  "template": "progress",
  "size": "medium",
  "accentHex": "#F59E0B",
  "payload": {
    "label": "今日全网节点健康巡检",
    "current": 842,
    "total": 1000,
    "percent": 84.2,
    "unit": "项",
    "items": [
      { "label": "AI Token 额度", "percent": 62, "valueText": "620K / 1M", "color": "#0284C7" },
      { "label": "磁盘占用 (/data)", "percent": 41, "valueText": "41 GB / 100 GB", "color": "#10B981" }
    ]
  }
}
\`\`\`

#### 模板 6：\`actions\`（快捷动作面板卡 — 例：一键触发运维指令）
\`\`\`json
{
  "id": "ops.quick.actions",
  "title": "运维快捷控制台",
  "subtitle": "轻点安全触发",
  "template": "actions",
  "size": "medium",
  "accentHex": "#EC4899",
  "payload": {
    "actions": [
      { "label": "立即触发同步", "icon": "arrow.clockwise", "actionId": "act_sync_data", "confirm": false, "style": "primary" },
      { "label": "重启后台任务", "icon": "bolt.fill", "actionId": "act_worker_restart", "confirm": true, "style": "danger" },
      { "label": "打开监控面板", "icon": "chart.bar.fill", "url": "https://app.example.com/ops", "style": "default" }
    ]
  }
}
\`\`\`

---

## 5. 接口三：通用消息提醒（类 Bark + 交互按钮 + 触发 CloudFlow）

- **Endpoint**: \`POST ${base}/api/v1/open/notify\`
- **Headers**: \`Content-Type: application/json\`, \`X-CloudDock-Auth: v1....\`
- **联动特性**: 新消息落库后，除实时推送手机消息中心外，服务端会自动异步匹配当前用户已启用的 \`on_message\` CloudFlow 自动化流！

| 参数 | 类型 | 必填 | 说明 |
| :--- | :--- | :--- | :--- |
| \`title\` | string | 否 | 标题（**可选，为空时默认兜底为「新消息提醒」**，最长 200 字） |
| \`body\` | string | **是** | 提醒正文内容（最长 4000 字） |
| \`group\` | string | 否 | 分组名（如 \`系统告警\` / \`项目提醒\`，默认「默认通知」） |
| \`level\` | string | 否 | 级别：\`info\` / \`warn\` / \`critical\`（默认 \`info\`） |
| \`jumpUrl\` | string | 否 | 点击消息后拉起的页面 URL（允许 \`https://\`、\`http://\` 或 \`clouddock://\`） |
| \`iconUrl\` | string | 否 | 可选图标 URL（兼容别名 \`icon\`，仅允许 \`http/https\`） |
| \`sound\` | string | 否 | 提示音名称（默认 \`default\`） |
| \`extra\` | object | 否 | 扩展 JSON；支持 \`extra.actions\` 定义交互按钮 |

### 交互式消息按钮规范（\`extra.actions\`）

当消息携带 \`extra.actions\` 数组时，手机端消息卡片下方将渲染原生操作按钮；用户点击按钮后，App 调用 \`POST /api/v1/messages/:id/action\`（Body: \`{"actionIndex": 0}\`），由 CloudDockServer **在服务端完成 SSRF 安全校验后代发 Webhook** 并回传执行摘要：

\`\`\`json
{
  "title": "服务异常告警",
  "body": "采集器节点响应超时 30s，是否立即触发重启？",
  "group": "运维告警",
  "level": "critical",
  "jumpUrl": "https://app.example.com/ops",
  "extra": {
    "actions": [
      {
        "label": "一键重启采集器",
        "style": "destructive",
        "method": "POST",
        "url": "https://ops.example.com/webhook/restart-collector",
        "headers": { "X-Webhook-Token": "your-secret" },
        "body": { "service": "collector" },
        "extractPath": "data.status",
        "confirm": true
      },
      {
        "label": "静默 1 小时",
        "style": "secondary",
        "method": "POST",
        "url": "https://ops.example.com/webhook/mute?minutes=60"
      }
    ]
  }
}
\`\`\`

---

## 6. 接口四：远程下架应用

- **Endpoint**: \`POST ${base}/api/v1/open/app/remove\`
- **Headers**: \`Content-Type: application/json\`, \`X-CloudDock-Auth: v1....\`
- **Body**: \`{"id":"app.xxxx"}\` 或 \`{"url":"https://..."}\`
- **成功响应 (\`200 OK\`)**: \`{"ok":true,"removedId":"app.xxxx","onlineDelivered":1}\`

---

## 7. 接口五：自有平台免密直达协议（CloudDock SSO v1）

让自有 Web 平台在云壳 App 内打开时自动完成身份识别与免密登录，无需二次输入账密：

1. **客户端签发一次性 Ticket（30 秒有效、消费即焚）**:
   - 云壳 App（或通过 JSBridge）携带用户 JWT 调用 \`POST ${base}/api/v1/sso/ticket\`，Body: \`{"appId":"app.demo"}\`
   - 返回:
     \`\`\`json
     {
       "ok": true,
       "ticket": "cdtk_xxxxxxxx.hmac_signature",
       "expiresAt": "2026-12-30T02:00:30.000Z",
       "headerName": "X-CloudDock-Ticket",
       "queryParam": "_cd_ticket"
     }
     \`\`\`
2. **业务平台后端核验并消费 Ticket**:
   - **Endpoint**: \`POST ${base}/api/v1/sso/verify\`
   - **鉴权（二选一）**: \`X-CloudDock-Auth: v1....\` 或 \`X-CloudDock-Server-Code: <CLOUDDOCK_SERVER_CODE>\`
   - **Body**: \`{"ticket": "cdtk_xxxxxxxx.hmac_signature"}\`
   - **成功响应 (\`200 OK\`)**: \`{"valid":true,"user":{"id":"user_admin","username":"admin","displayName":"超级管理员","role":"admin"},"appId":"app.demo"}\`

---

## 8. [v3.0 新增] 零前端原生微应用（SDUI）规范

无需编写 HTML/CSS/Vue/React，也不需要部署 Web 服务器！只需推送一份声明式 JSON（\`sduiSchema\`），云壳 iOS 客户端即可通过原生 SwiftUI 毫秒级渲染流畅的原生微应用，并通过 SSE \`app_upsert\` 热更新！

- **开放推送接口**: \`POST ${base}/api/v1/open/sdui/push\`（\`X-CloudDock-Auth\` 加密鉴权）
- **通用应用推送**: \`POST ${base}/api/v1/open/app/push\` 携带 \`appKind: "sdui"\` + \`sduiSchema\`
- **用户态接口**: \`POST ${base}/api/v1/sdui/apps\`（JWT 鉴权，手机端/Web 控制台直建）
- **自动入口协议**: 服务端自动设置 \`appKind = "sdui"\` 且 \`entry = "clouddock-sdui://<id>"\`。
- **原子附带**: 同样支持在请求体中附带 \`widget\`/\`widgets\` 和 \`flow\`/\`flows\`。

### \`sduiSchema\` 顶层结构

\`\`\`json
{
  "version": "1.0",
  "title": "微应用页面标题",
  "refreshUrl": "https://api.example.com/sdui/refresh (可选：下拉刷新或定时拉取新 components)",
  "refreshSeconds": 60,
  "components": [ /* 12 种原生组件数组 */ ]
}
\`\`\`

### 全部 12 种原生组件精确 JSON Schema

| 组件 \`type\` | 用途 | 精确字段定义 |
| :--- | :--- | :--- |
| \`header\` | 顶部视觉头图卡 | \`{ "type": "header", "title": string, "subtitle"?: string, "badge"?: string, "icon"?: string, "accentHex"?: string }\` |
| \`metricGrid\` | 多列 KPI 指标网格 | \`{ "type": "metricGrid", "columns"?: 2\\|3, "items": [{ "label": string, "value": string, "delta"?: string, "trend"?: "up"\\|"down"\\|"flat", "color"?: string }] }\` |
| \`chart\` | 原生图表（折线/柱状/面积） | \`{ "type": "chart", "title"?: string, "chartType"?: "line"\\|"bar"\\|"area", "labels"?: string[], "values": number[], "color"?: string, "unit"?: string }\` |
| \`list\` | 原生交互列表 | \`{ "type": "list", "title"?: string, "items": [{ "title": string, "subtitle"?: string, "value"?: string, "badge"?: string, "badgeColor"?: string, "icon"?: string, "action"?: ActionObj }] }\` |
| \`text\` | 排版文本段落 | \`{ "type": "text", "content": string, "style"?: "body"\\|"caption"\\|"headline"\\|"mono", "color"?: string, "align"?: "leading"\\|"center"\\|"trailing" }\` |
| \`markdown\` | Markdown 富文本块 | \`{ "type": "markdown", "content": string }\` |
| \`divider\` | 分隔线 / 分组标签 | \`{ "type": "divider", "label"?: string }\` |
| \`input\` | 表单输入框（绑定表单状态 \`key\`） | \`{ "type": "input", "key": string, "label"?: string, "placeholder"?: string, "defaultValue"?: string, "inputType"?: "text"\\|"number"\\|"textarea"\\|"password", "required"?: boolean }\` |
| \`toggle\` | 原生开关（绑定布尔状态 \`key\`） | \`{ "type": "toggle", "key": string, "label": string, "subtitle"?: string, "defaultValue"?: boolean }\` |
| \`picker\` | 原生分段/下拉选择器 | \`{ "type": "picker", "key": string, "label": string, "options": [{ "label": string, "value": string }], "defaultValue"?: string }\` |
| \`button\` | 交互动作按钮（可携带表单值提交） | \`{ "type": "button", "label": string, "icon"?: string, "style"?: "primary"\\|"secondary"\\|"destructive", "action": { "type": "webhook"\\|"open_url"\\|"run_flow"\\|"copy"\\|"toast"\\|"refresh", "url"?: string, "method"?: string, "flowId"?: string, "text"?: string, "confirm"?: boolean } }\` |
| \`spacer\` | 垂直留白间距 | \`{ "type": "spacer", "height"?: number }\` |

### SDUI 推送完整可运行 Python 3 示例

\`\`\`python
import hashlib, json, os, time, requests
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

BASE_URL = os.environ.get("CLOUDDOCK_BASE_URL", "${base}")
USER_KEY = os.environ["CLOUDDOCK_USER_KEY"]
SERVER_CODE = os.environ["CLOUDDOCK_SERVER_CODE"]

def make_auth(method: str, path: str, raw_body: bytes) -> str:
    key = hashlib.sha256(SERVER_CODE.encode("utf-8")).digest()
    iv = os.urandom(12)
    payload = json.dumps({"userKey": USER_KEY, "ts": int(time.time()), "nonce": os.urandom(8).hex()}).encode("utf-8")
    aad = f"{method.upper()}\\n{path}\\n{hashlib.sha256(raw_body).hexdigest()}".encode("utf-8")
    ct = AESGCM(key).encrypt(iv, payload, aad)
    return f"v2.{iv.hex()}.{ct[:-16].hex()}.{ct[-16:].hex()}"

body = {
    "id": "sdui.ops.panel",
    "name": "运维速控台",
    "subtitle": "零前端原生 SwiftUI 微应用",
    "symbol": "cpu.fill",
    "themeColor": "#0284C7",
    "category": "原生微应用",
    "sduiSchema": {
        "version": "1.0",
        "title": "集群运维速控台",
        "components": [
            {"type": "header", "title": "私有云节点集群", "subtitle": "7×24 实时监控", "badge": "健康", "icon": "server.rack", "accentHex": "#10B981"},
            {"type": "metricGrid", "columns": 2, "items": [
                {"label": "活跃节点", "value": "node-01", "delta": "主控在线", "trend": "up", "color": "#10B981"},
                {"label": "平均延迟", "value": "19ms", "delta": "-3ms", "trend": "up", "color": "#0284C7"}
            ]},
            {"type": "chart", "title": "近 6 小时 CPU 负载 (%)", "chartType": "line", "labels": ["09:00","10:00","11:00","12:00","13:00","14:00"], "values": [22, 28, 35, 31, 26, 24], "color": "#38BDF8", "unit": "%"},
            {"type": "divider", "label": "快速操作"},
            {"type": "picker", "key": "targetNode", "label": "目标节点", "options": [{"label": "node-01 (主控)", "value": "node-01"}, {"label": "node-02 (备用)", "value": "node-02"}], "defaultValue": "node-01"},
            {"type": "toggle", "key": "dryRun", "label": "仅演练不重启", "defaultValue": True},
            {"type": "input", "key": "reason", "label": "操作备注", "placeholder": "输入本次巡检说明"},
            {"type": "button", "label": "提交运维巡检", "icon": "bolt.fill", "style": "primary", "action": {"type": "webhook", "method": "POST", "url": "https://ops.example.com/api/inspect", "confirm": True}},
            {"type": "spacer", "height": 12},
            {"type": "markdown", "content": "> 所有按钮操作均可自动携带上方 \`targetNode\` / \`dryRun\` / \`reason\` 表单状态。"}
        ]
    }
}
raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
resp = requests.post(
    f"{BASE_URL}/api/v1/open/sdui/push",
    headers={"Content-Type": "application/json", "X-CloudDock-Auth": make_auth("POST", "/api/v1/open/sdui/push", raw)},
    data=raw,
    timeout=10,
)
print(resp.status_code, resp.json())
\`\`\`

### SDUI 推送完整可运行 Node.js (v18+) 示例

\`\`\`javascript
import crypto from 'node:crypto';

const BASE_URL = process.env.CLOUDDOCK_BASE_URL || '${base}';
const USER_KEY = process.env.CLOUDDOCK_USER_KEY;
const SERVER_CODE = process.env.CLOUDDOCK_SERVER_CODE;

function makeAuth(method, pathname, rawBody) {
  const key = crypto.createHash('sha256').update(SERVER_CODE, 'utf8').digest();
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  const bodySha = crypto.createHash('sha256').update(rawBody, 'utf8').digest('hex');
  cipher.setAAD(Buffer.from(\`\${method}\\n\${pathname}\\n\${bodySha}\`, 'utf8'));
  const plain = JSON.stringify({ userKey: USER_KEY, ts: Math.floor(Date.now() / 1000), nonce: crypto.randomBytes(8).toString('hex') });
  const enc = Buffer.concat([cipher.update(plain, 'utf8'), cipher.final()]);
  return \`v2.\${iv.toString('hex')}.\${enc.toString('hex')}.\${cipher.getAuthTag().toString('hex')}\`;
}

const rawBody = JSON.stringify({
  id: 'sdui.daily.brief',
  name: '每日简报',
  symbol: 'newspaper.fill',
  themeColor: '#6366F1',
  sduiSchema: {
    version: '1.0',
    title: 'AI 每日简报',
    components: [
      { type: 'header', title: '今日精选动态', subtitle: '自动聚合 · 零前端渲染', badge: 'LIVE' },
      { type: 'list', title: '重点事项', items: [
        { title: '核心网关灰度升级完成', subtitle: '零停机切换 · 健康度 100%', badge: '通过', badgeColor: '#10B981' },
        { title: '集成测试流水线全部通过', subtitle: '覆盖率 94.2%', badge: '通过', badgeColor: '#0284C7' }
      ]},
      { type: 'text', content: '数据每 15 分钟通过 /api/v1/open/sdui/push 自动热更新。', style: 'caption', align: 'center' }
    ]
  }
});

const r = await fetch(\`\${BASE_URL}/api/v1/open/sdui/push\`, {
  method: 'POST',
  headers: {
    'Content-Type': 'application/json',
    'X-CloudDock-Auth': makeAuth('POST', '/api/v1/open/sdui/push', rawBody)
  },
  body: rawBody
});
console.log(r.status, await r.json());
\`\`\`

---

## 9. [v3.0 新增] 端云协同自动化引擎（CloudFlow）规范

7×24 运行在服务端的端云协同自动化引擎，支持云端定时/消息/Webhook 触发，并可将语音播报、日历写入、拉起应用等动作通过 SSE **\`flow_client_action\`** 实时派发至手机端侧执行！

- **开放推送接口**: \`POST ${base}/api/v1/open/flow/push\`（\`X-CloudDock-Auth\` 加密鉴权，支持单条或 \`{"flows":[...]}\` 批量推送）
- **用户态 CRUD**:
  - \`GET /api/v1/flows\` · \`POST /api/v1/flows\` · \`DELETE /api/v1/flows/:id\`
  - \`POST /api/v1/flows/:id/run\`（手动立即测试，支持 \`{"input":{...}}\` 且绕过冷却期）
  - \`GET /api/v1/flows/:id/runs\`（最近 30 条执行历史；单用户自动保留最近 500 条）
- **外部 Webhook 触发**: \`POST ${base}/api/v1/flow-hook/:hookToken\`（\`triggerType="webhook"\` 保存后自动生成 32 位 hex \`hookToken\`，带限流保护）
- **安全与防死循环熔断**:
  - 强制调用链深度熔断 \`depth <= 3\`（\`send_notify\` 会以 \`depth + 1\` 递归，超限自动标记 \`skipped\`）；
  - 冷却保护 \`cooldownSeconds\`（默认 \`15\` 秒，手动运行可绕过）；
  - \`call_webhook\` 强制走服务端 SSRF 校验；
  - 模板变量支持 \`{{title}}\`、\`{{body}}\`、\`{{group}}\`、\`{{level}}\`、\`{{prev.summary}}\`、\`{{prev.text}}\`、\`{{input.xxx}}\`。

### 4 种触发器（\`triggerType\` + \`triggerConfig\`）

| \`triggerType\` | 说明 | \`triggerConfig\` Schema |
| :--- | :--- | :--- |
| \`on_message\` | 入站消息匹配触发（\`/api/v1/open/notify\` 落库后异步评估） | \`{ "group"?: string\\|string[], "level"?: "info"\\|"warn"\\|"critical"\\|string[], "keyword"?: string, "keywords"?: string[], "regex"?: string }\` |
| \`cron\` | 服务端 7×24 定时触发（每分钟扫描） | \`{ "cron": "*/5 * * * *" }\`（标准 5 段：分 时 日 月 周） |
| \`webhook\` | 外部 HTTP Webhook 触发 | \`{}\`（保存后自动分配 \`hookToken\` 与 \`hookUrl\`） |
| \`manual\` | 仅手动或 SDUI 按钮触发 | \`{}\` |

### 7 种执行动作（\`actions[]\`）

| \`type\` | 执行端 | \`params\` Schema |
| :--- | :--- | :--- |
| \`call_webhook\` | 服务端（SSRF 校验） | \`{ "url": string, "method"?: "GET"\\|"POST"\\|"PUT"\\|"PATCH"\\|"DELETE", "headers"?: object, "body"?: any, "extractPath"?: string }\` |
| \`ai_summarize\` | 服务端（复用 AI 代理） | \`{ "text"?: string, "prompt"?: string, "model"?: string }\`（结果写入 \`prev.summary\`） |
| \`push_widget\` | 服务端（SSE \`widget_upsert\`） | \`{ "id": string, "title"?: string, "template"?: string, "payload": object }\` |
| \`send_notify\` | 服务端（\`depth+1\` 熔断） | \`{ "title": string, "body": string, "group"?: string, "level"?: "info"\\|"warn"\\|"critical", "jumpUrl"?: string }\` |
| \`tts_speak\` | **手机端侧**（SSE \`flow_client_action\`） | \`{ "text": string, "language"?: "zh-CN", "rate"?: 0.5 }\` |
| \`add_calendar\` | **手机端侧**（SSE \`flow_client_action\`） | \`{ "title": string, "startDate": ISO8601, "endDate"?: ISO8601, "notes"?: string }\` |
| \`open_app\` | **手机端侧**（SSE \`flow_client_action\`） | \`{ "appId"?: string, "url"?: string }\` |

### CloudFlow 推送示例（高危告警 → AI 提炼 → 刷新小组件 + 手机语音播报）

\`\`\`json
{
  "id": "flow.critical.voice",
  "name": "高危告警语音播报与看板联动",
  "description": "当收到 critical 告警时，先用 AI 提炼摘要，再刷新小组件并触发手机端侧语音播报",
  "triggerType": "on_message",
  "triggerConfig": {
    "level": "critical",
    "keyword": "超时"
  },
  "cooldownSeconds": 30,
  "actions": [
    {
      "type": "ai_summarize",
      "name": "提炼告警要点",
      "params": {
        "text": "标题：{{title}}\\n内容：{{body}}",
        "prompt": "用不超过 30 个中文字总结故障原因与建议动作"
      }
    },
    {
      "type": "push_widget",
      "name": "刷新主屏告警卡",
      "params": {
        "id": "ops.latest.alert",
        "title": "最新故障摘要",
        "template": "markdown",
        "payload": { "markdown": "**{{title}}**\\n{{prev.summary}}" }
      }
    },
    {
      "type": "tts_speak",
      "name": "手机语音播报",
      "params": {
        "text": "请注意，收到高危告警：{{prev.summary}}",
        "language": "zh-CN"
      }
    }
  ]
}
\`\`\`

---

## 10. [v3.0 新增] 私有小程序 OTA 推送与 Circle Store 规范

将离线前端构建产物（含 \`index.html\` 的静态站点压缩为 \`.zip\`）托管到 Circle Store 或自有对象存储，即可实现离线秒开、SHA-256 校验与静默 OTA 升级！

### 通过开放接口推送离线小程序（\`POST /api/v1/open/app/push\`）

\`\`\`json
{
  "id": "mini.field.inspect",
  "name": "外勤巡检小程序",
  "url": "https://cdn.example.com/mini/inspect/index.html",
  "appKind": "miniapp",
  "offlineZipUrl": "${base}/store-zips/pkg-1767000000-a1b2c3.zip",
  "offlineVersion": "1.2.0",
  "offlineSha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  "permissions": ["location", "ocr", "camera.scan", "calendar.write"],
  "symbol": "shippingbox.fill",
  "themeColor": "#0EA5E9"
}
\`\`\`

### Circle Store 私有市场接口（JWT 鉴权）

- \`POST /api/v1/store/upload-zip\`：流式上传 ≤ 50MB ZIP 包（校验 ZIP 魔数 \`50 4B 03 04\` + 边写边算 SHA-256），返回 \`{ filename, sha256, sizeBytes, zipUrl }\`。
- \`GET /store-zips/:filename\`：支持 \`Range\` 206 断点续传下载。
- \`GET /api/v1/store/packages\`：获取当前用户可见的全部市场包（\`visibility IN ('circle','public') OR author = me\`）。
- \`POST /api/v1/store/packages\`：发布或更新复合包（\`manifest\` 可同时包含 \`app\`、\`sduiSchema\`、\`widgets\`、\`scripts\`、\`flows\`）；更新 \`miniapp\` 且 \`version\` 变化时，自动向所有已安装该应用的设备发送 SSE **\`miniapp_update\`** 事件触发静默 OTA 升级！
- \`POST /api/v1/store/packages/:id/install\`：一键原子安装复合包内的全部组件并 SSE 推送到手机。
- \`DELETE /api/v1/store/packages/:id\`：删除市场包（仅作者或管理员）。

---

## 11. 客户端 \`window.CloudShell\` Native SDK v3.0 全硬件接口清单

运行在云壳 iOS App WebView 内的自有网页与私有小程序可直接检测并调用 \`window.CloudShell\`（异步返回 Promise）：

### 基础能力（v2.0 兼容）

| 方法 | 说明 | 示例 |
| :--- | :--- | :--- |
| \`CloudShell.getContext()\` | 获取宿主版本、主题、用户信息与当前 \`appId\` | \`const ctx = await CloudShell.getContext()\` |
| \`CloudShell.getSSOTicket(appId?)\` | 申请 30 秒一次性 SSO 免密 Ticket | \`const { ticket } = await CloudShell.getSSOTicket()\` |
| \`CloudShell.toast(message, style?)\` | 原生顶部轻提示（\`info\`/\`success\`/\`warn\`/\`error\`） | \`CloudShell.toast('操作成功', 'success')\` |
| \`CloudShell.haptic(type?)\` | 触发 iOS 触感反馈（\`light\`/\`medium\`/\`heavy\`/\`success\`/\`error\`） | \`CloudShell.haptic('success')\` |
| \`CloudShell.copyToClipboard(text)\` | 写入系统剪贴板并同步云剪贴板 | \`await CloudShell.copyToClipboard('订单号')\` |
| \`CloudShell.scanQRCode()\` | 唤起原生相机单次扫码 | \`const code = await CloudShell.scanQRCode()\` |
| \`CloudShell.authenticateBiometrics(reason?)\` | Face ID / Touch ID 二次核身 | \`const ok = await CloudShell.authenticateBiometrics('确认放款')\` |
| \`CloudShell.openExternal(url)\` | 在系统 Safari 或外部应用打开链接 | \`CloudShell.openExternal('https://...')\` |
| \`CloudShell.share({ title, text, url })\` | 调起 iOS 原生系统分享面板 | \`CloudShell.share({ title: '报表', url })\` |
| \`CloudShell.setNavBar({ title, tint })\` | 动态更新原生顶部栏标题或状态 | \`CloudShell.setNavBar({ title: '详情页' })\` |

### [v3.0 新增] 全硬件能力与 CloudBus 跨应用总线

| 方法 | 所需声明权限 (\`permissions\`) | 说明与参数 |
| :--- | :--- | :--- |
| \`CloudShell.calendar.addEvent({ title, startDate, endDate?, notes?, alarmMinutesBefore? })\` | \`calendar.write\` | 写入 iOS 系统日历事件（\`startDate\` / \`endDate\` 为 ISO-8601 字符串） |
| \`CloudShell.calendar.addReminder({ title, dueDate?, notes? })\` | \`calendar.write\` | 写入 iOS 提醒事项 |
| \`CloudShell.document.scan()\` | \`ocr\` | 调起 iOS 原生文档扫描器并执行离线 Vision 中英文 OCR，自动生成 PDF |
| \`CloudShell.speech.speak({ text, language?, rate? })\` | \`speech\` | 调用原生 AVSpeechSynthesizer 语音播报（默认 \`zh-CN\`，支持后台播放） |
| \`CloudShell.speech.stop()\` | \`speech\` | 停止当前语音播报 |
| \`CloudShell.speech.listen({ language? })\` | \`speech\` | 调用 iOS 语音识别将语音实时转文字 |
| \`CloudShell.location.getCurrent()\` | \`location\` | 获取当前 GPS 坐标与反地理编码地址 |
| \`CloudShell.barcode.scanBatch()\` | \`barcode.batch\` | 连续批量扫条码/二维码（适合盘点、入库） |
| \`CloudShell.bus.emit(event, payload)\` | 无 | 向 CloudBus 跨应用事件总线广播消息（同宿主内其他保活子应用可实时接收） |
| \`CloudShell.bus.on(event, handler)\` | 无 | 订阅指定事件的跨应用消息，返回取消订阅函数 \`unsubscribe()\` |

### 能力权限闸门机制（Capability Gate）

1. **显式声明原则**：应用必须在 \`apps.permissions\`（数据库 \`declared_permissions_json\`，通过 \`open/app/push\` 或 Circle Store \`manifest\` 提交）中预先声明所需权限标识（如 \`["calendar.write","ocr","speech","location","camera.scan","bus"]\`）。
2. **未声明默认拦截**：未在 \`permissions\` 中声明的敏感硬件接口，调用时将直接被宿主拒绝并返回 \`PERMISSION_NOT_DECLARED\`。
3. **运行时用户授权**：首次调用已声明的敏感能力时，云壳弹窗向用户请求一次性或永久授权；用户可随时在应用详情页收回单项权限。

---

## 12. 常见 HTTP 错误码

| HTTP 状态码 | 含义 |
| :--- | :--- |
| \`400\` | 参数缺失、URL 协议不合法、Cron 表达式无效、sduiSchema 无效、ZIP/图标魔数校验失败 |
| \`401\` | 缺少 \`X-CloudDock-Auth\`、\`server_code\` 不匹配、时间戳超出 ±300s、Nonce 重放拦截、\`userKey\` 无效或 Ticket 失效 |
| \`403\` | 对应用户账号已被禁用、自动化流已停用，或试图覆盖他人/全局资源 |
| \`404\` | 目标应用、小组件、自动化流、市场包或消息不存在 |
| \`413\` | 上传文件超出体积上限（图标 512KB / 市场 ZIP 50MB / IPA 300MB） |
| \`429\` | 触发接口滑动窗口限流（请按 \`Retry-After\` 稍后重试） |
`;
}

export function buildOpenApiSpec(base) {
  const urlParsed = new URL(base);
  return {
    protocolVersion: '3.0',
    backwardCompatibleWith: ['2.0', '2.1'],
    serverBaseURL: base,
    port: urlParsed.port || (urlParsed.protocol === 'https:' ? '443' : '80'),
    auth: {
      header: 'X-CloudDock-Auth',
      algorithm: 'AES-256-GCM',
      formats: [
        'v1.<iv_hex(24)>.<cipher_hex>.<authTag_hex(32)>',
        'v2.<iv_hex(24)>.<cipher_hex>.<authTag_hex(32)> (AAD = METHOD\\nPATH\\nSHA256(rawBody))'
      ],
      keyDerivation: 'SHA256(server_code) -> 32 bytes AES key',
      replayProtection: '±300s timestamp window + 600s in-memory nonce & token deduplication',
      plaintextJSON: {
        userKey: '用户唯一密钥（cdk_xxx，用户本人或管理员生成）',
        ts: '当前 Unix 秒级时间戳（允许 ±300s 偏差）',
        nonce: '每次请求唯一随机防重放字符串（建议 16 位十六进制）'
      },
      securityNote: '严禁在 URL/Body/Header 中明文传输 userKey；服务端统一使用数据库中随机生成的固定 server_code 解密。'
    },
    widgetTemplates: {
      metric: {
        description: '核心指标卡（业务趋势、关键数值与迷你折线）',
        payloadSchema: {
          value: 'string (主数值，如 "+3.42%")',
          unit: 'string (可选单位或说明)',
          delta: 'string (可选变化量描述)',
          trend: '"up" | "down" | "flat"',
          sparkline: 'number[] (可选折线序列)',
          items: '[{ label, value }] (可选底部辅助指标)',
          footer: 'string (可选页脚)',
          jumpUrl: 'string (可选跳转地址)'
        }
      },
      list: {
        description: '实时列表卡（项目动态、待办、告警清单）',
        payloadSchema: {
          items: '[{ title, subtitle?, value?, badge?, badgeColor?, jumpUrl? }]',
          footer: 'string?',
          jumpUrl: 'string?'
        }
      },
      status: {
        description: '服务/节点探针健康卡',
        payloadSchema: {
          summary: 'string',
          items: '[{ name, status: "ok"|"warn"|"error"|"unknown", latencyMs?, detail? }]'
        }
      },
      markdown: {
        description: 'AI 晨报 / 富文本简报卡',
        payloadSchema: {
          markdown: 'string (Markdown 正文)',
          highlights: 'string[]?',
          jumpUrl: 'string?'
        }
      },
      progress: {
        description: '任务进度与资源配额进度条',
        payloadSchema: {
          label: 'string',
          current: 'number',
          total: 'number',
          percent: 'number (0-100)',
          unit: 'string?',
          items: '[{ label, percent, valueText?, color? }]?'
        }
      },
      actions: {
        description: '一键触发运维快捷动作面板',
        payloadSchema: {
          actions: '[{ label, icon?, actionId?, url?, confirm?, style?: "primary"|"danger"|"default" }]'
        }
      }
    },
    sduiComponents: {
      header: { title: 'string', subtitle: 'string?', badge: 'string?', icon: 'string?', accentHex: 'string?' },
      metricGrid: { columns: '2|3?', items: '[{ label, value, delta?, trend?: "up"|"down"|"flat", color? }]' },
      chart: { title: 'string?', chartType: '"line"|"bar"|"area"?', labels: 'string[]?', values: 'number[]', color: 'string?', unit: 'string?' },
      list: { title: 'string?', items: '[{ title, subtitle?, value?, badge?, badgeColor?, icon?, action? }]' },
      text: { content: 'string', style: '"body"|"caption"|"headline"|"mono"?', color: 'string?', align: '"leading"|"center"|"trailing"?' },
      markdown: { content: 'string' },
      divider: { label: 'string?' },
      input: { key: 'string', label: 'string?', placeholder: 'string?', defaultValue: 'string?', inputType: '"text"|"number"|"textarea"|"password"?', required: 'boolean?' },
      toggle: { key: 'string', label: 'string', subtitle: 'string?', defaultValue: 'boolean?' },
      picker: { key: 'string', label: 'string', options: '[{ label, value }]', defaultValue: 'string?' },
      button: { label: 'string', icon: 'string?', style: '"primary"|"secondary"|"destructive"?', action: '{ type: "webhook"|"open_url"|"run_flow"|"copy"|"toast"|"refresh", url?, method?, flowId?, text?, confirm? }' },
      spacer: { height: 'number?' }
    },
    flowSpec: {
      maxDepth: 3,
      defaultCooldownSeconds: 15,
      triggers: {
        on_message: '{ group?, level?, keyword?, keywords?, regex? }',
        cron: '{ cron: "*/5 * * * *" }',
        webhook: '{} (自动生成 32 位 hex hookToken 与 /api/v1/flow-hook/:hookToken)',
        manual: '{}'
      },
      actions: {
        call_webhook: '服务端执行安全 Webhook（SSRF 校验 + 模板渲染）',
        ai_summarize: '服务端调用 AI 摘要并写入 prev.summary',
        push_widget: '服务端刷新用户指定主屏小组件并 SSE 推送',
        send_notify: '服务端发送新消息提醒（depth+1 熔断）',
        tts_speak: '通过 SSE flow_client_action 派发至手机语音播报',
        add_calendar: '通过 SSE flow_client_action 派发至手机写入日历/提醒',
        open_app: '通过 SSE flow_client_action 派发至手机拉起指定应用'
      }
    },
    miniappOtaSpec: {
      fields: ['appKind ("miniapp")', 'offlineZipUrl', 'offlineVersion', 'offlineSha256', 'permissions'],
      storeUploadEndpoint: `${base}/api/v1/store/upload-zip`,
      storeZipDownloadPrefix: `${base}/store-zips/`,
      otaSseEvent: 'miniapp_update'
    },
    nativeSdkV3: {
      globalObject: 'window.CloudShell',
      permissionGate: '敏感硬件接口须预先在 apps.permissions (declared_permissions_json) 中声明',
      methods: [
        'getContext()', 'getSSOTicket(appId?)', 'toast(message, style?)', 'haptic(type?)',
        'copyToClipboard(text)', 'scanQRCode()', 'authenticateBiometrics(reason?)', 'openExternal(url)',
        'share({ title, text, url })', 'setNavBar({ title, tint })',
        'addCalendarEvent({ title, startDate, endDate?, notes?, location? }) [calendar.write]',
        'addReminder({ title, dueDate?, notes?, priority? }) [reminders.write]',
        'scanDocumentOCR({ languages? }) [ocr]',
        'speak({ text, language?, rate? }) [speech]',
        'startSpeechToText({ language?, maxSeconds? }) [speech]',
        'getLocation({ accuracy? }) [location]',
        'scanBarcodesBatch({ formats?, maxCount? }) [camera.scan]',
        'bus.publish(topic, payload) [bus]',
        'bus.subscribe(topic, handler) [bus]',
        'bus.request(targetAppId, action, payload) [bus]'
      ]
    },
    endpoints: [
      {
        name: '应用远程推送接口（支持 web/miniapp/sdui + 原子携带 widgets 与 flows）',
        method: 'POST',
        url: `${base}/api/v1/open/app/push`,
        description: '将网站、私有小程序或原生 SDUI 微应用注册到用户手机桌面，并可选附带 widget/widgets 与 flow/flows 原子同步',
        iconSpec: {
          recommendedSize: '512×512 px',
          minSize: '180×180 px',
          maxSize: '1024×1024 px',
          aspectRatio: '1:1 正方形',
          formats: ['PNG', 'WebP', 'JPEG'],
          maxFileSize: '512 KB'
        },
        params: [
          { name: 'name', type: 'string', required: true, desc: '应用显示名称' },
          { name: 'url', type: 'string', required: false, desc: '入口 URL（web/miniapp 必填；sdui 可省略）' },
          { name: 'id', type: 'string', required: false, desc: '固定应用 ID（同 ID 或同 URL 幂等更新）' },
          { name: 'appKind', type: 'string', required: false, desc: 'web | miniapp | sdui，默认 web' },
          { name: 'sduiSchema', type: 'object', required: false, desc: 'appKind="sdui" 时的原生组件 Schema' },
          { name: 'permissions', type: 'string[]', required: false, desc: '端侧硬件权限声明数组' },
          { name: 'offlineZipUrl', type: 'string', required: false, desc: '私有小程序离线 ZIP 下载地址' },
          { name: 'offlineVersion', type: 'string', required: false, desc: '私有小程序离线包版本号' },
          { name: 'offlineSha256', type: 'string', required: false, desc: '私有小程序离线包 SHA-256 校验值' },
          { name: 'widget', type: 'object', required: false, desc: '随应用一并推送的单个自定义小组件' },
          { name: 'widgets', type: 'array', required: false, desc: '随应用一并推送的多个自定义小组件数组' },
          { name: 'flow', type: 'object', required: false, desc: '随应用一并注册的单条自动化流' },
          { name: 'flows', type: 'array', required: false, desc: '随应用一并注册的多条自动化流数组' }
        ]
      },
      {
        name: '零前端原生微应用（SDUI）快捷推送 / 热更新接口',
        method: 'POST',
        url: `${base}/api/v1/open/sdui/push`,
        description: '快速推送或毫秒热更新纯原生 SDUI 微应用，自动设置 appKind="sdui" 与 entry="clouddock-sdui://<id>"',
        params: [
          { name: 'id', type: 'string', required: false, desc: '微应用固定 ID（同 ID 触发手机端毫秒热更新）' },
          { name: 'name', type: 'string', required: true, desc: '微应用名称' },
          { name: 'sduiSchema', type: 'object', required: true, desc: '含 components[] 的原生微应用 Schema' },
          { name: 'subtitle', type: 'string', required: false, desc: '副标题简介' },
          { name: 'symbol', type: 'string', required: false, desc: 'SF Symbol 图标' },
          { name: 'themeColor', type: 'string', required: false, desc: '主题色 Hex' },
          { name: 'category', type: 'string', required: false, desc: '桌面分类' },
          { name: 'pinned', type: 'boolean', required: false, desc: '是否固定到底部 Dock' },
          { name: 'widget', type: 'object', required: false, desc: '可选联动小组件' },
          { name: 'widgets', type: 'array', required: false, desc: '可选联动小组件数组' }
        ]
      },
      {
        name: 'CloudFlow 自动化流远程推送接口',
        method: 'POST',
        url: `${base}/api/v1/open/flow/push`,
        description: '为目标用户推送单条或批量 { flows: [...] } 端云自动化流（支持 on_message / cron / webhook / manual）',
        params: [
          { name: 'id', type: 'string', required: false, desc: '自动化流 ID（同 ID 幂等更新）' },
          { name: 'name', type: 'string', required: true, desc: '自动化流名称' },
          { name: 'triggerType', type: 'string', required: true, desc: 'on_message | cron | webhook | manual' },
          { name: 'triggerConfig', type: 'object', required: false, desc: '触发器匹配配置（如 cron 表达式或消息过滤条件）' },
          { name: 'actions', type: 'array', required: true, desc: '动作步骤数组（call_webhook/ai_summarize/push_widget/send_notify/tts_speak/add_calendar/open_app）' },
          { name: 'cooldownSeconds', type: 'number', required: false, desc: '冷却期秒数，默认 15' },
          { name: 'isEnabled', type: 'boolean', required: false, desc: '是否启用，默认 true' },
          { name: 'flows', type: 'array', required: false, desc: '批量推送时传入自动化流数组（最多 10 条）' }
        ]
      },
      {
        name: '自定义小组件推送 / 增量刷新接口',
        method: 'POST',
        url: `${base}/api/v1/open/widget/push`,
        description: '推送单个或批量 { widgets: [...] } 自定义小组件，支持仅传 id + payload 增量刷新数据并实时 SSE 推送手机主屏',
        params: [
          { name: 'id', type: 'string', required: false, desc: '小组件唯一 ID（同 ID 幂等更新或增量刷新 payload）' },
          { name: 'title', type: 'string', required: false, desc: '小组件标题（新建必填；增量刷新已有 ID 可省略）' },
          { name: 'template', type: 'string', required: false, desc: 'metric | list | status | markdown | progress | actions' },
          { name: 'size', type: 'string', required: false, desc: 'small | medium | large' },
          { name: 'payload', type: 'object', required: true, desc: '模板对应的渲染数据 JSON' },
          { name: 'widgets', type: 'array', required: false, desc: '批量推送时传入小组件对象数组' }
        ]
      },
      {
        name: '自定义小组件远程移除接口',
        method: 'POST / DELETE',
        url: `${base}/api/v1/open/widget/remove`,
        description: '移除指定 ID 的自定义小组件并立即通过 SSE 通知手机主屏下线',
        params: [
          { name: 'id', type: 'string', required: true, desc: '要移除的小组件 ID' }
        ]
      },
      {
        name: '通用消息提醒接口（类 Bark + 交互按钮 + 异步触发 CloudFlow）',
        method: 'POST',
        url: `${base}/api/v1/open/notify`,
        description: '推送自定义提醒到消息中心，title 可选（默认「新消息提醒」），支持 extra.actions 交互按钮并自动匹配 on_message 流',
        params: [
          { name: 'title', type: 'string', required: false, desc: '消息标题（可选，默认 "新消息提醒"）' },
          { name: 'body', type: 'string', required: true, desc: '消息正文内容' },
          { name: 'group', type: 'string', required: false, desc: '消息分组标签，默认 "默认通知"' },
          { name: 'level', type: 'string', required: false, desc: '级别：info | warn | critical，默认 info' },
          { name: 'jumpUrl', type: 'string', required: false, desc: '点击消息后打开的目标 URL（http/https/clouddock）' },
          { name: 'extra', type: 'object', required: false, desc: '扩展 JSON，支持 extra.actions 交互按钮数组' }
        ]
      },
      {
        name: '应用远程下架接口',
        method: 'POST',
        url: `${base}/api/v1/open/app/remove`,
        description: '按 id 或 url 将已推送应用从该用户手机桌面下架',
        params: [
          { name: 'id', type: 'string', required: false, desc: '应用唯一 ID（与 url 二选一）' },
          { name: 'url', type: 'string', required: false, desc: '应用入口 URL（与 id 二选一）' }
        ]
      },
      {
        name: '自有平台免密直达 SSO v1 核验接口',
        method: 'POST',
        url: `${base}/api/v1/sso/verify`,
        description: '核验并一次性消费 30 秒短期 SSO Ticket（鉴权支持 X-CloudDock-Auth 或 X-CloudDock-Server-Code）',
        params: [
          { name: 'ticket', type: 'string', required: true, desc: '由客户端 POST /api/v1/sso/ticket 签发的一次性 Ticket' }
        ]
      }
    ]
  };
}
