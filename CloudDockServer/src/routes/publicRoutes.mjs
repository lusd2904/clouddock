import fs from 'node:fs';
import path from 'node:path';
import { buildAiMarkdownDocs, buildOpenApiSpec } from '../docs.mjs';
import { escapeHtml, escapeXml, safeDecodeURIComponent } from '../security.mjs';

export async function handlePublicRoutes(ctx) {
  const {
    req, res, pool, urlObj, pathname, base,
    publicDir, RELEASES_DIR, STORE_ZIPS_DIR, ANISETTE_NAME, DEFAULT_BUNDLE_ID,
    sseClients, flowEngine, flowHookLimiter,
    proxyAnisette, checkAnisetteHealth, buildReleaseLinks, resolveReleaseByParam,
    parsePlistKeyValue, serveRangeDownload, enforceRateLimit,
    readRawBody, readJSONBody, sendJSON, sendHtml
  } = ctx;

  // 0. 内置自建 Anisette v3 反代
  if (pathname === '/anisette' || pathname.startsWith('/anisette/')) {
    const subPath = pathname.slice('/anisette'.length) || '/';
    proxyAnisette(req, res, subPath);
    return true;
  }

  // 0.4 SideStore 官方 WireGuard 本地回环配置文件
  if (req.method === 'GET' && pathname === '/sidestore/SideStore.conf') {
    const confPath = path.join(publicDir, 'SideStore.conf');
    if (!fs.existsSync(confPath)) { res.writeHead(404).end(); return true; }
    const content = fs.readFileSync(confPath);
    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'Content-Length': content.length,
      'X-Content-Type-Options': 'nosniff',
      'Content-Disposition': 'attachment; filename="SideStore.conf"'
    });
    res.end(content);
    return true;
  }

  // 0.45 SideStore 0.7+ Anisette Server Catalog 列表
  if (req.method === 'GET' && pathname === '/sidestore/servers.json') {
    const aniHost = (process.env.ANISETTE_PUBLIC_URL || `${base}/anisette`).replace(/\/+$/, '');
    sendJSON(res, 200, {
      servers: [
        {
          name: ANISETTE_NAME,
          address: aniHost,
          kind: 0
        },
        {
          name: 'jkcoxson (备用)',
          address: 'https://mac-ani.jkcoxson.com',
          kind: 2
        }
      ]
    });
    return true;
  }

  // 0.5 SideStore / AltStore 私有应用更新源
  if (req.method === 'GET' && pathname === '/sidestore/source.json') {
    const [rows] = await pool.query('SELECT * FROM releases ORDER BY id DESC LIMIT 15');
    const versions = rows.map(r => ({
      version: r.version,
      buildVersion: r.build_number,
      date: r.created_at ? new Date(r.created_at).toISOString() : new Date().toISOString(),
      localizedDescription: r.changelog || `云壳 CloudDock v${r.version}`,
      downloadURL: `${base}/releases/${encodeURIComponent(r.filename)}`,
      size: Number(r.size_bytes),
      minOSVersion: '17.0'
    }));

    sendJSON(res, 200, {
      name: '云壳 CloudDock 私有源',
      identifier: `${DEFAULT_BUNDLE_ID}.source`,
      subtitle: '私有移动云应用宿主与消息中心 · 免费 SideStore 无线更新源',
      sourceURL: `${base}/sidestore/source.json`,
      iconURL: `${base}/icon.png`,
      tintColor: '#0284C7',
      apps: [
        {
          name: '云壳',
          bundleIdentifier: DEFAULT_BUNDLE_ID,
          developerName: 'CloudDock Private',
          subtitle: '私有云应用平台 · 小组件 · 消息中心',
          localizedDescription: '免小程序审核的个人私有超级应用宿主，支持主屏通用小组件、副屏模糊搜索、加密消息中心与外部应用远程推送。',
          iconURL: `${base}/icon.png`,
          tintColor: '#0284C7',
          category: 'utilities',
          versions,
          appPermissions: {
            entitlements: [],
            privacy: {
              NSCameraUsageDescription: '用于扫描二维码快速注册云应用，以及子应用拍照/扫码能力',
              NSFaceIDUsageDescription: '用于保护你的私有云应用与自动登录鉴权',
              NSLocalNetworkUsageDescription: '用于访问局域网与私有服务器上部署的云应用服务'
            }
          }
        }
      ],
      news: []
    });
    return true;
  }

  // 1. 健康检查
  if (req.method === 'GET' && pathname === '/api/health') {
    await pool.query('SELECT 1');
    const [evRows] = await pool.query('SELECT COALESCE(MAX(id), 0) AS maxId FROM push_events');
    const latestRelease = await resolveReleaseByParam('latest');
    const anisette = await checkAnisetteHealth();
    sendJSON(res, 200, {
      status: 'ok',
      service: 'CloudDockServer',
      version: '3.0.0',
      database: 'mysql',
      onlineClients: sseClients.size,
      latestEventId: Number(evRows[0].maxId || 0),
      hasRelease: Boolean(latestRelease),
      anisette
    });
    return true;
  }

  // 1.5 公开最新安装包元数据接口（免登录供 App 检查更新）
  if (req.method === 'GET' && pathname === '/api/public/latest-release') {
    const rel = await resolveReleaseByParam('latest');
    sendJSON(res, 200, {
      release: rel ? buildReleaseLinks(rel, base) : null,
      udidPageURL: `${base}/udid`
    });
    return true;
  }

  // 2. 开放平台接口规范文档（AI 直读纯 Markdown /docs/api.md & /llms.txt + 网页版 /docs + JSON 版 /api/v1/open/spec）
  if (req.method === 'GET' && pathname === '/api/v1/open/spec') {
    sendJSON(res, 200, buildOpenApiSpec(base));
    return true;
  }

  if (req.method === 'GET' && (pathname === '/docs/api.md' || pathname === '/llms.txt')) {
    const md = buildAiMarkdownDocs(base);
    res.writeHead(200, {
      'Content-Type': 'text/markdown; charset=utf-8',
      'X-Content-Type-Options': 'nosniff',
      'Referrer-Policy': 'no-referrer',
      'Access-Control-Allow-Origin': '*',
      'Cache-Control': 'no-cache'
    });
    res.end(md);
    return true;
  }

  if (req.method === 'GET' && (pathname === '/docs' || pathname === '/docs/')) {
    const html = fs.readFileSync(path.join(publicDir, 'docs.html'), 'utf8')
      .split('{{BASE_URL}}').join(escapeHtml(base));
    sendHtml(res, 200, html, { 'Cache-Control': 'no-cache' });
    return true;
  }

  // 3. 公开自定义应用图标读取 (/api/public/app-icon/:id)
  if (req.method === 'GET' && pathname.startsWith('/api/public/app-icon/')) {
    const appId = safeDecodeURIComponent(pathname.slice('/api/public/app-icon/'.length));
    const [rows] = await pool.query('SELECT icon_data FROM apps WHERE id = ? LIMIT 1', [appId]);
    if (!rows.length || !rows[0].icon_data) {
      res.writeHead(404).end();
      return true;
    }
    const m = String(rows[0].icon_data).match(/^data:(image\/(?:png|jpeg|webp));base64,(.+)$/);
    if (!m) { res.writeHead(404).end(); return true; }
    const bin = Buffer.from(m[2], 'base64');
    res.writeHead(200, {
      'Content-Type': m[1],
      'Content-Length': bin.length,
      'X-Content-Type-Options': 'nosniff',
      'Cache-Control': 'public, max-age=86400'
    });
    res.end(bin);
    return true;
  }

  // 4. 免费 UDID 一键采集页（彻底消除内联 onclick XSS）
  if (req.method === 'GET' && pathname === '/udid') {
    const udidVal = urlObj.searchParams.get('udid') || '';
    const modelVal = urlObj.searchParams.get('product') || '';
    const verVal = urlObj.searchParams.get('version') || '';
    const html = `<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>云壳 · 设备 UDID 一键获取</title>
<style>
  body{font-family:-apple-system,sans-serif;background:radial-gradient(circle at 15% 20%,rgba(56,189,248,.38),transparent 45%),#020617;color:#f8fafc;min-height:100vh;padding:24px 16px;}
  .card{max-width:440px;margin:0 auto;background:rgba(15,23,42,.74);border:1px solid rgba(255,255,255,.14);border-radius:22px;padding:22px;backdrop-filter:blur(16px);}
  .btn{display:block;width:100%;text-align:center;padding:14px;border-radius:14px;background:linear-gradient(135deg,#00c3ff,#6366f1);color:#fff;font-weight:800;text-decoration:none;margin-top:14px;border:none;cursor:pointer;}
  code{display:block;background:rgba(255,255,255,.08);padding:12px;border-radius:12px;word-break:break-all;margin-top:10px;font-size:13px;color:#7dd3fc;}
</style></head><body><div class="card">
<h2 style="margin-bottom:8px;">📱 获取本机 iPhone UDID</h2>
${udidVal
  ? `<p style="color:#34d399;font-weight:700;">✅ 已成功上报至云壳服务器！</p><code>UDID: ${escapeHtml(udidVal)}<br/>机型: ${escapeHtml(modelVal)} · iOS ${escapeHtml(verVal)}</code><button class="btn" id="copyUdidBtn" data-udid="${escapeHtml(udidVal)}">复制 UDID</button>
<script>document.getElementById('copyUdidBtn').addEventListener('click',function(){var v=this.getAttribute('data-udid')||'';if(navigator.clipboard){navigator.clipboard.writeText(v).then(function(){alert('UDID 已复制');});}else{prompt('请复制 UDID：',v);}});</script>`
  : `<p style="font-size:13px;opacity:.82;line-height:1.6;">请使用 <strong>iPhone Safari</strong> 打开本页，点击下方按钮下载描述文件，再前往 <strong>设置 → 已下载描述文件 → 安装</strong>，系统将自动回传本机 UDID 给管理员用于签名打包。</p><a class="btn" href="/udid/enroll.mobileconfig">一键获取本机 UDID</a>`
}
</div></body></html>`;
    sendHtml(res, 200, html, { 'Cache-Control': 'no-cache' });
    return true;
  }

  if (req.method === 'GET' && pathname === '/udid/enroll.mobileconfig') {
    const mobileconfig = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>PayloadContent</key>
  <dict>
    <key>URL</key>
    <string>${escapeXml(`${base}/udid/callback`)}</string>
    <key>DeviceAttributes</key>
    <array>
      <string>UDID</string>
      <string>PRODUCT</string>
      <string>VERSION</string>
      <string>DEVICE_NAME</string>
    </array>
  </dict>
  <key>PayloadOrganization</key>
  <string>云壳 CloudDock</string>
  <key>PayloadDisplayName</key>
  <string>云壳 · 获取设备 UDID</string>
  <key>PayloadVersion</key>
  <integer>1</integer>
  <key>PayloadUUID</key>
  <string>${crypto.randomUUID().toUpperCase()}</string>
  <key>PayloadIdentifier</key>
  <string>${escapeXml(`${DEFAULT_BUNDLE_ID}.udid-enroll`)}</string>
  <key>PayloadDescription</key>
  <string>仅用于向你的云壳服务器一次性上报本机 UDID 以便免费/私有签名安装，不会修改任何系统设置。</string>
  <key>PayloadType</key>
  <string>Profile Service</string>
</dict>
</plist>`;
    res.writeHead(200, {
      'Content-Type': 'application/x-apple-aspen-config',
      'X-Content-Type-Options': 'nosniff',
      'Content-Disposition': 'attachment; filename="clouddock-udid.mobileconfig"'
    });
    res.end(mobileconfig);
    return true;
  }

  if (req.method === 'POST' && pathname === '/udid/callback') {
    const raw = (await readRawBody(req, 512 * 1024)).toString('utf8');
    const udid = parsePlistKeyValue(raw, 'UDID').slice(0, 96);
    const product = parsePlistKeyValue(raw, 'PRODUCT').slice(0, 64);
    const version = parsePlistKeyValue(raw, 'VERSION').slice(0, 32);
    const deviceName = (parsePlistKeyValue(raw, 'DEVICE_NAME') || product || 'iPhone').slice(0, 128);
    if (udid) {
      const now = new Date();
      await pool.query(
        `INSERT INTO devices (device_id, user_id, device_name, model, os_version, app_version, udid, last_seen_at)
         VALUES (?, NULL, ?, ?, ?, '', ?, ?)
         ON DUPLICATE KEY UPDATE
           device_name = VALUES(device_name),
           model = VALUES(model),
           os_version = VALUES(os_version),
           udid = VALUES(udid),
           last_seen_at = VALUES(last_seen_at)`,
        [`udid-${udid.slice(0, 16)}`, deviceName, product, version, udid, now]
      );
    }
    const redirect = `${base}/udid?udid=${encodeURIComponent(udid)}&product=${encodeURIComponent(product)}&version=${encodeURIComponent(version)}`;
    res.writeHead(301, { Location: redirect });
    res.end();
    return true;
  }

  // 5. iOS OTA 无线安装 manifest.plist & 手机自动安装页
  if (req.method === 'GET' && pathname.startsWith('/ota/manifest/') && pathname.endsWith('.plist')) {
    const idToken = pathname.slice('/ota/manifest/'.length, -'.plist'.length);
    const rel = await resolveReleaseByParam(idToken);
    if (!rel) { sendJSON(res, 404, { error: '尚未上传任何已签名 IPA 安装包' }); return true; }
    const links = buildReleaseLinks(rel, base);
    const iconUrl = `${base}/icon.png`;
    const plist = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>items</key>
  <array>
    <dict>
      <key>assets</key>
      <array>
        <dict><key>kind</key><string>software-package</string><key>url</key><string>${escapeXml(links.ipaURL)}</string></dict>
        <dict><key>kind</key><string>display-image</string><key>needs-shine</key><false/><key>url</key><string>${escapeXml(iconUrl)}</string></dict>
        <dict><key>kind</key><string>full-size-image</string><key>needs-shine</key><false/><key>url</key><string>${escapeXml(iconUrl)}</string></dict>
      </array>
      <key>metadata</key>
      <dict>
        <key>bundle-identifier</key><string>${escapeXml(links.bundleId)}</string>
        <key>bundle-version</key><string>${escapeXml(links.version)}</string>
        <key>kind</key><string>software</string>
        <key>title</key><string>${escapeXml(links.appName)}</string>
      </dict>
    </dict>
  </array>
</dict>
</plist>`;
    res.writeHead(200, {
      'Content-Type': 'application/xml; charset=utf-8',
      'X-Content-Type-Options': 'nosniff',
      'Cache-Control': 'no-cache'
    });
    res.end(plist);
    return true;
  }

  if (req.method === 'GET' && (pathname === '/install' || pathname.startsWith('/install/'))) {
    const idToken = pathname === '/install' ? 'latest' : pathname.slice('/install/'.length);
    const rel = await resolveReleaseByParam(idToken);
    if (!rel) {
      sendHtml(res, 404, '<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><body style="font-family:-apple-system;background:#020617;color:#e2e8f0;padding:40px;text-align:center;"><h2>尚未发布签名安装包</h2><p style="opacity:.7;margin-top:10px;">请先在云壳控制中心上传已签名的 .ipa 文件。</p></body>');
      return true;
    }
    const links = buildReleaseLinks(rel, base);
    let html = fs.readFileSync(path.join(publicDir, 'install.html'), 'utf8');
    const signingNoteHtml = links.signingNote ? `<div style="margin-top:6px;opacity:.78;">签名备注：${escapeHtml(links.signingNote)}</div>` : '';
    const replacements = {
      '{{BASE_URL}}': escapeHtml(base),
      '{{APP_NAME}}': escapeHtml(links.appName),
      '{{VERSION}}': escapeHtml(links.version),
      '{{BUILD}}': escapeHtml(links.buildNumber),
      '{{BUNDLE_ID}}': escapeHtml(links.bundleId),
      '{{SIZE_MB}}': escapeHtml((links.sizeBytes / 1048576).toFixed(2)),
      '{{CHANGELOG}}': escapeHtml(links.changelog || '优化云壳容器与消息推送体验'),
      '{{SIGNING_NOTE_HTML}}': signingNoteHtml,
      '{{ICON_URL}}': escapeHtml(`${base}/icon.png`),
      '{{ITMS_URL}}': escapeHtml(links.itmsURL),
      '{{IPA_DOWNLOAD_URL}}': escapeHtml(links.ipaURL),
      '{{UDID_PAGE_URL}}': escapeHtml(`${base}/udid`),
      '{{SIDESTORE_INSTALL_URL}}': escapeHtml(links.sidestoreInstallURL),
      '{{SIDESTORE_ADD_SOURCE_URL}}': escapeHtml(links.sidestoreAddSourceURL),
      '{{SIDESTORE_SOURCE_URL}}': escapeHtml(links.sidestoreSourceURL),
      '{{ANISETTE_URL}}': escapeHtml(`${base}/anisette`)
    };
    for (const [k, v] of Object.entries(replacements)) html = html.split(k).join(v);
    sendHtml(res, 200, html, { 'Cache-Control': 'no-cache' });
    return true;
  }

  // IPA 下载：严格清洗文件名 + 支持 Range: bytes / 206 Partial Content
  if (req.method === 'GET' && pathname.startsWith('/releases/')) {
    const rawName = safeDecodeURIComponent(pathname.slice('/releases/'.length));
    serveRangeDownload(req, res, RELEASES_DIR, rawName, 'IPA 文件不存在');
    return true;
  }

  // Circle Store 私有小程序 ZIP 下载：严格清洗文件名 + 支持 Range: bytes / 206 Partial Content
  if (req.method === 'GET' && pathname.startsWith('/store-zips/')) {
    const rawName = safeDecodeURIComponent(pathname.slice('/store-zips/'.length));
    serveRangeDownload(req, res, STORE_ZIPS_DIR, rawName, 'ZIP 包文件不存在');
    return true;
  }

  // CloudFlow 外部 Webhook 触发入口（按唯一 hookToken 鉴权 + 滑动窗口限流）
  if (req.method === 'POST' && pathname.startsWith('/api/v1/flow-hook/')) {
    if (!enforceRateLimit(flowHookLimiter, req, res, 'flow_hook')) return true;
    const hookToken = safeDecodeURIComponent(pathname.slice('/api/v1/flow-hook/'.length)).trim();
    if (!hookToken || !/^[0-9a-fA-F]{16,64}$/.test(hookToken)) {
      sendJSON(res, 400, { error: '无效的 Webhook Token' });
      return true;
    }
    const [rows] = await pool.query('SELECT * FROM user_flows WHERE hook_token = ? LIMIT 1', [hookToken]);
    if (!rows.length) {
      sendJSON(res, 404, { error: '未找到对应的自动化流 Webhook' });
      return true;
    }
    const flowRow = rows[0];
    if (!flowRow.is_enabled) {
      sendJSON(res, 403, { error: '该自动化流已停用' });
      return true;
    }
    const body = await readJSONBody(req).catch(() => ({}));
    const queryObj = Object.fromEntries(urlObj.searchParams.entries());
    const input = { ...queryObj, ...body };
    const result = await flowEngine.runFlow(flowRow, {
      triggerSource: 'webhook',
      input,
      depth: 0,
      bypassCooldown: false
    });
    sendJSON(res, 200, {
      ok: result.ok,
      flowId: flowRow.id,
      status: result.status,
      summary: result.summary,
      durationMs: result.durationMs,
      steps: result.steps
    });
    return true;
  }


  return false;
}
