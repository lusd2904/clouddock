import http from 'node:http';
import https from 'node:https';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
import {
  initDatabase,
  closeDatabase,
  getPool,
  getServerCode,
  updateServerCode,
  generateUserKey,
  generateServerCode,
  serializeAppRow,
  serializeUserRow,
  serializeMessageRow,
  serializeWidgetRow,
  serializeScriptRow,
  serializeActionRow,
  serializeClipRow,
  serializeFlowRow,
  serializeFlowRunRow,
  serializeStorePackageRow
} from './db.mjs';
import {
  createHttpError,
  hashPasswordAsync,
  verifyPassword,
  verifyPasswordDummy,
  signToken,
  verifyToken,
  extractBearerToken,
  decryptOpenAuth,
  clearAuthTimers
} from './auth.mjs';
import { createFlowEngine } from './flows.mjs';

import {
  VALID_HTTP_METHODS,
  SlidingWindowLimiter,
  getClientIp,
  enforceRateLimit as enforceRateLimitBase,
  escapeXml,
  escapeHtml,
  safeDecodeURIComponent,
  parsePositiveInt,
  validateUrlProtocol,
  normalizeEntryURL,
  normalizePermissionsList,
  normalizeSduiSchemaJson,
  normalizeHexColor,
  parseBoolFlag,
  isPrivateIPv4,
  isPrivateIPv6,
  isPrivateIP,
  assertSafeExternalUrl,
  validateAndNormalizeIconBase64,
  encryptVaultSecret,
  decryptVaultSecret,
  extractJsonPath,
  executeSafeWebhook
} from './security.mjs';
import { handlePublicRoutes } from './routes/publicRoutes.mjs';
import { handleOpenApiRoutes } from './routes/openApiRoutes.mjs';
import { handleV3Routes } from './routes/v3Routes.mjs';
const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PORT = Number(process.env.PORT || 18180);
const DATA_DIR = process.env.DATA_DIR || path.join(__dirname, '..', 'data');
const RELEASES_DIR = path.join(DATA_DIR, 'releases');
const STORE_ZIPS_DIR = path.join(DATA_DIR, 'store-zips');
const ANISETTE_UPSTREAM = (process.env.ANISETTE_UPSTREAM || 'http://127.0.0.1:6969').replace(/\/+$/, '');
const ANISETTE_NAME = (process.env.ANISETTE_NAME || 'CloudDock Anisette').trim() || 'CloudDock Anisette';
const DEFAULT_BUNDLE_ID = (process.env.DEFAULT_BUNDLE_ID || 'io.clouddock.app').replace(/[^0-9A-Za-z._-]/g, '') || 'io.clouddock.app';
const ALLOW_REGISTER = String(process.env.ALLOW_REGISTER || 'false').toLowerCase() === 'true';
const PUBLIC_BASE_URL = (process.env.PUBLIC_BASE_URL || '').replace(/\/+$/, '');
const GLOBAL_BARK_URL = (process.env.BARK_PUSH_URL || '').replace(/\/+$/, '');

const MAX_IPA_BYTES = 300 * 1024 * 1024;
const MAX_STORE_ZIP_BYTES = 50 * 1024 * 1024;
const MAX_SSE_PER_USER = 5;
const VALID_APP_KINDS = new Set(['web', 'miniapp', 'sdui']);
const VALID_PACKAGE_KINDS = new Set(['miniapp', 'web', 'sdui', 'plugin', 'widget']);
const VALID_STORE_VISIBILITIES = new Set(['private', 'circle', 'public']);
const VALID_WIDGET_TEMPLATES = new Set(['metric', 'list', 'status', 'markdown', 'progress', 'actions']);
const VALID_WIDGET_SIZES = new Set(['small', 'medium', 'large']);
const VALID_WIDGET_MODES = new Set(['push', 'pull']);
const VALID_CLIP_KINDS = new Set(['text', 'url', 'code', 'note']);

fs.mkdirSync(RELEASES_DIR, { recursive: true });
fs.mkdirSync(STORE_ZIPS_DIR, { recursive: true });

// 实时 SSE 客户端连接池：{ userId, deviceId, res, connectedAt, cleanup }
const sseClients = new Set();

// 一次性 SSO Ticket 缓存（30 秒 TTL，消费即焚）
const SSO_TICKET_TTL_MS = 30 * 1000;
const MAX_SSO_TICKETS = 10000;
const ssoTickets = new Map();

const loginLimiter = new SlidingWindowLimiter(20, 60 * 1000);
const registerLimiter = new SlidingWindowLimiter(10, 60 * 1000);
const openApiLimiter = new SlidingWindowLimiter(120, 60 * 1000);
const ssoVerifyLimiter = new SlidingWindowLimiter(120, 60 * 1000);
const flowHookLimiter = new SlidingWindowLimiter(60, 60 * 1000);

const bgCleanupTimer = setInterval(() => {
  const now = Date.now();
  loginLimiter.prune(now);
  registerLimiter.prune(now);
  openApiLimiter.prune(now);
  ssoVerifyLimiter.prune(now);
  flowHookLimiter.prune(now);
  for (const [k, v] of ssoTickets.entries()) {
    if (v.expiresAt <= now) ssoTickets.delete(k);
  }
}, 60 * 1000);
if (typeof bgCleanupTimer.unref === 'function') bgCleanupTimer.unref();

let pushEventPruneTimer = null;


function enforceRateLimit(limiter, req, res, bucketPrefix) {
  return enforceRateLimitBase(limiter, req, res, bucketPrefix, sendJSON);
}

function resolvePublicBase(req) {
  if (PUBLIC_BASE_URL) return PUBLIC_BASE_URL;
  const proto = (req.headers['x-forwarded-proto'] || 'http').toString().split(',')[0].trim();
  const host = (req.headers['x-forwarded-host'] || req.headers.host || `127.0.0.1:${PORT}`).toString().split(',')[0].trim();
  return `${proto}://${host}`;
}

function sendJSON(res, status, data, extraHeaders = {}) {
  const body = JSON.stringify(data);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(body),
    'X-Content-Type-Options': 'nosniff',
    'Referrer-Policy': 'no-referrer',
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Headers': 'Authorization, Content-Type, X-CloudDock-Auth, X-CloudDock-Server-Code, X-CloudDock-Ticket',
    'Access-Control-Allow-Methods': 'GET, POST, PUT, DELETE, OPTIONS',
    ...extraHeaders
  });
  res.end(body);
}

function sendHtml(res, status, html, extraHeaders = {}) {
  res.writeHead(status, {
    'Content-Type': 'text/html; charset=utf-8',
    'X-Content-Type-Options': 'nosniff',
    'X-Frame-Options': 'SAMEORIGIN',
    'Referrer-Policy': 'no-referrer',
    ...extraHeaders
  });
  res.end(html);
}

async function readRawBody(req, maxBytes = 4 * 1024 * 1024) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let rejected = false;
    req.on('data', chunk => {
      if (rejected) return;
      total += chunk.length;
      if (total > maxBytes) {
        rejected = true;
        reject(createHttpError(413, '请求体超出大小限制'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (!rejected) resolve(Buffer.concat(chunks));
    });
    req.on('error', err => {
      if (!rejected) reject(err);
    });
  });
}

async function readJSONWithRaw(req, maxBytes = 4 * 1024 * 1024) {
  const rawBuf = await readRawBody(req, maxBytes);
  const rawText = rawBuf.toString('utf8').trim();
  if (!rawText) return { body: {}, rawBuf };
  try {
    const parsed = JSON.parse(rawText);
    if (!parsed || typeof parsed !== 'object') {
      throw createHttpError(400, 'JSON 请求体必须为对象');
    }
    return { body: parsed, rawBuf };
  } catch (err) {
    if (err?.statusCode) throw err;
    throw createHttpError(400, 'JSON 请求体格式错误');
  }
}

async function readJSONBody(req, maxBytes = 4 * 1024 * 1024) {
  const { body } = await readJSONWithRaw(req, maxBytes);
  return body;
}

async function authenticateJWT(req, urlObj) {
  const token = extractBearerToken(req, urlObj);
  if (!token) return null;
  const claims = verifyToken(token);
  if (!claims) return null;
  const pool = getPool();
  const [rows] = await pool.query(
    'SELECT id, username, display_name, role, status, token_version, push_key, bark_url, created_at FROM users WHERE id = ? LIMIT 1',
    [claims.sub]
  );
  if (!rows.length || rows[0].status !== 'active') return null;
  const claimTv = Number(claims.tv ?? 1);
  const currentTv = Number(rows[0].token_version ?? 1);
  if (claimTv !== currentTv) return null;
  return rows[0];
}

/**
 * 开放平台加密鉴权：禁止明文 Key，强制经 AES-256-GCM + MySQL 固定 server_code 解密验证（支持 v1 与 v2 AAD + Nonce 防重放）
 */
async function authenticateOpenEncrypted(req, body = {}, context = {}) {
  const authHeader = String(req.headers['x-clouddock-auth'] || body.auth || '').trim();
  if (!authHeader) {
    throw createHttpError(401, '缺少加密凭证请求头 X-CloudDock-Auth（严禁明文传输用户 Key，请查阅 /docs 接口加密规范）');
  }
  const { code: serverCode } = await getServerCode();
  const { userKey } = decryptOpenAuth(authHeader, serverCode, {
    maxSkewSeconds: 300,
    method: context.method || req.method,
    pathname: context.pathname || '',
    rawBody: context.rawBuf || ''
  });

  const pool = getPool();
  const [rows] = await pool.query(
    'SELECT id, username, display_name, role, status, token_version, push_key, bark_url, created_at FROM users WHERE push_key = ? LIMIT 1',
    [userKey]
  );
  if (!rows.length) {
    throw createHttpError(401, '解密后的用户 Key 无效或已重置');
  }
  if (rows[0].status !== 'active') {
    throw createHttpError(403, '该用户账号已被管理员禁用');
  }
  return rows[0];
}

function broadcastSSE(targetUserId, eventName, payload) {
  const frame = `event: ${eventName}\ndata: ${JSON.stringify(payload)}\n\n`;
  let delivered = 0;
  for (const client of Array.from(sseClients)) {
    if (targetUserId && client.userId !== targetUserId) continue;
    try {
      client.res.write(frame);
      delivered += 1;
    } catch {
      client.cleanup();
    }
  }
  return delivered;
}

async function sendBarkFallback(barkUrl, title, body, jumpUrl = 'clouddock://sync') {
  const base = (barkUrl || GLOBAL_BARK_URL || '').replace(/\/+$/, '');
  if (!base) return false;
  try {
    await assertSafeExternalUrl(base, { requireHttps: true, allowBarkHosts: true, fieldName: 'Bark 推送地址' });
    const endpoint = `${base}/${encodeURIComponent(title)}/${encodeURIComponent(body)}?group=CloudDock&url=${encodeURIComponent(jumpUrl)}`;
    await fetch(endpoint, { method: 'GET', redirect: 'error', signal: AbortSignal.timeout(5000) });
    return true;
  } catch {
    return false;
  }
}

async function recordAndBroadcastPush({ targetUserId, eventType, refId, payload, message, createdBy, barkJumpUrl }) {
  const pool = getPool();
  const now = new Date();
  const [result] = await pool.query(
    `INSERT INTO push_events (target_user_id, event_type, ref_id, payload_json, message, created_by, created_at)
     VALUES (?, ?, ?, ?, ?, ?, ?)`,
    [targetUserId || null, eventType, String(refId), JSON.stringify(payload || {}), message || '', createdBy || '', now]
  );

  const eventObj = {
    eventId: Number(result.insertId),
    targetUserId: targetUserId || null,
    eventType,
    appId: String(refId),
    payload,
    message: message || '',
    createdAt: now.toISOString()
  };

  const onlineDelivered = broadcastSSE(targetUserId, 'push', eventObj);

  // 可选 Bark 兜底转发
  if (eventType === 'message_new' || eventType === 'ipa_install' || eventType === 'app_upsert') {
    const [targetUsers] = targetUserId
      ? await pool.query("SELECT bark_url FROM users WHERE id = ? AND status = 'active'", [targetUserId])
      : await pool.query("SELECT bark_url FROM users WHERE status = 'active'");
    const uniqueUrls = new Set(targetUsers.map(u => u.bark_url).filter(Boolean));
    if (uniqueUrls.size === 0 && GLOBAL_BARK_URL) uniqueUrls.add(GLOBAL_BARK_URL);
    const title = eventType === 'message_new'
      ? (payload?.title || '云壳消息提醒')
      : eventType === 'ipa_install'
        ? `云壳 · 新签名安装包 v${payload?.version || ''}`
        : `云壳 · 已推送应用「${payload?.name || refId}」`;
    const bodyText = eventType === 'message_new' ? (payload?.body || message || '') : (message || '');
    const jump = barkJumpUrl || (eventType === 'ipa_install' ? payload?.autoInstallPageURL : 'clouddock://messages');
    for (const url of uniqueUrls) {
      sendBarkFallback(url, title, bodyText, jump);
    }
  }

  return { event: eventObj, onlineDelivered };
}

function proxyAnisette(req, res, subPath) {
  if (req.method !== 'GET' && req.method !== 'POST') {
    sendJSON(res, 405, { error: 'Anisette 代理仅允许 GET / POST 请求' });
    return;
  }
  const cleanSub = subPath || '/';
  if (cleanSub.includes('..') || cleanSub.includes('//') || !/^\/[a-zA-Z0-9._/-]*$/.test(cleanSub)) {
    sendJSON(res, 400, { error: 'Anisette 路径包含非法字符' });
    return;
  }
  const queryPart = req.url.includes('?') ? req.url.slice(req.url.indexOf('?')) : '';
  const targetUrl = new URL(cleanSub + queryPart, ANISETTE_UPSTREAM);
  const lib = targetUrl.protocol === 'https:' ? https : http;
  const proxyReq = lib.request(targetUrl, {
    method: req.method,
    headers: { ...req.headers, host: targetUrl.host },
    timeout: 15000
  }, proxyRes => {
    if (!res.headersSent) {
      res.writeHead(proxyRes.statusCode || 502, proxyRes.headers);
    }
    proxyRes.pipe(res);
  });
  proxyReq.on('timeout', () => {
    proxyReq.destroy(new Error('Anisette upstream timeout'));
  });
  proxyReq.on('error', () => {
    if (!res.headersSent) {
      sendJSON(res, 502, {
        error: 'Anisette v3 服务未就绪或请求超时'
      });
    } else if (!res.writableEnded) {
      res.end();
    }
  });
  req.pipe(proxyReq);
}

async function checkAnisetteHealth() {
  try {
    const resp = await fetch(`${ANISETTE_UPSTREAM}/v3/client_info`, { signal: AbortSignal.timeout(4000) });
    const impl = resp.headers.get('implementation-version') || '';
    return { online: resp.ok, status: resp.status, version: impl };
  } catch (err) {
    return { online: false, error: err?.message || 'unreachable' };
  }
}

function buildReleaseLinks(release, base) {
  const ipaURL = `${base}/releases/${encodeURIComponent(release.filename)}`;
  const manifestURL = `${base}/ota/manifest/${release.id}.plist`;
  const itmsURL = `itms-services://?action=download-manifest&url=${encodeURIComponent(manifestURL)}`;
  const installPageURL = `${base}/install/${release.id}`;
  const autoInstallPageURL = `${base}/install/${release.id}?auto=1`;
  const sidestoreSourceURL = `${base}/sidestore/source.json`;
  const sidestoreAddSourceURL = `sidestore://source?url=${encodeURIComponent(sidestoreSourceURL)}`;
  const sidestoreInstallURL = `sidestore://install?url=${encodeURIComponent(ipaURL)}`;
  return {
    id: Number(release.id),
    appName: release.app_name || '云壳',
    bundleId: release.bundle_id || DEFAULT_BUNDLE_ID,
    version: release.version,
    buildNumber: release.build_number,
    filename: release.filename,
    sizeBytes: Number(release.size_bytes),
    sha256: release.sha256,
    changelog: release.changelog || '',
    signingNote: release.signing_note || '',
    createdAt: release.created_at ? new Date(release.created_at).toISOString() : '',
    ipaURL,
    manifestURL,
    itmsURL,
    installPageURL,
    autoInstallPageURL,
    sidestoreSourceURL,
    sidestoreAddSourceURL,
    sidestoreInstallURL
  };
}

async function resolveReleaseByParam(idParam) {
  const pool = getPool();
  if (!idParam || idParam === 'latest') {
    const [rows] = await pool.query('SELECT * FROM releases ORDER BY id DESC LIMIT 1');
    return rows[0] || null;
  }
  const numId = Number(idParam);
  if (!Number.isInteger(numId) || numId <= 0) return null;
  const [rows] = await pool.query('SELECT * FROM releases WHERE id = ? LIMIT 1', [numId]);
  return rows[0] || null;
}

async function visibleAppsForUser(user, baseUrl) {
  const pool = getPool();
  const [rows] = await pool.query(
    `SELECT * FROM apps
     WHERE scope = 'global' OR owner_user_id = ?
     ORDER BY sort_order ASC, updated_at DESC`,
    [user.id]
  );
  return rows.map(r => serializeAppRow(r, baseUrl));
}

async function upsertAppRecord(body, { ownerUserId, scope, baseUrl, defaultPinned = false, isAdmin = false }) {
  const pool = getPool();
  const now = new Date();
  const name = String(body.name || body.appName || body.title || '').trim();
  const rawKind = body.appKind ?? body.app_kind;
  const hasSduiSchemaInput = body.sduiSchema !== undefined && body.sduiSchema !== null;
  let appKind = rawKind !== undefined && String(rawKind).trim() !== ''
    ? String(rawKind).trim().toLowerCase()
    : (hasSduiSchemaInput && !(body.entry || body.entryURL || body.url) ? 'sdui' : 'web');
  if (!VALID_APP_KINDS.has(appKind)) {
    throw createHttpError(400, `不支持的应用类型 appKind：${appKind}（允许 web / miniapp / sdui）`);
  }

  const rawEntryInput = String(body.entry || body.entryURL || body.url || '').trim();
  if (!name) {
    throw createHttpError(400, '应用名称 (name) 不能为空');
  }
  if (appKind !== 'sdui' && !rawEntryInput) {
    throw createHttpError(400, '应用名称 (name) 与网站地址 (url / entry) 不能为空');
  }
  if (scope === 'global' && !isAdmin) {
    throw createHttpError(403, '仅管理员可创建或修改全局应用');
  }

  let entry = rawEntryInput ? normalizeEntryURL(rawEntryInput, { allowSdui: appKind === 'sdui' }) : '';
  let id = String(body.id || '').trim().slice(0, 96);
  let existingRow = null;

  if (!id) {
    if (appKind === 'sdui') {
      const digest = crypto.createHash('sha1').update(`sdui:${scope}:${ownerUserId || 'global'}:${name}:${Date.now()}:${crypto.randomBytes(4).toString('hex')}`).digest('hex').slice(0, 12);
      id = `sdui.${digest}`;
    } else {
      const [existingRows] = scope === 'global'
        ? await pool.query("SELECT * FROM apps WHERE scope = 'global' AND entry_url = ? LIMIT 1", [entry])
        : await pool.query("SELECT * FROM apps WHERE owner_user_id = ? AND entry_url = ? LIMIT 1", [ownerUserId, entry]);
      if (existingRows.length > 0) {
        id = existingRows[0].id;
        existingRow = existingRows[0];
      } else {
        const digest = crypto.createHash('sha1').update(`${scope}:${ownerUserId || 'global'}:${entry}`).digest('hex').slice(0, 12);
        id = `app.${digest}`;
      }
    }
  } else {
    // 写入前严格查原记录归属，杜绝跨账号覆盖或覆盖全局应用
    const [existingById] = await pool.query('SELECT * FROM apps WHERE id = ? LIMIT 1', [id]);
    if (existingById.length > 0) {
      const orig = existingById[0];
      existingRow = orig;
      if (!isAdmin) {
        if (orig.scope === 'global') {
          throw createHttpError(403, '无权覆盖全局应用');
        }
        if (orig.owner_user_id !== ownerUserId) {
          throw createHttpError(403, '无权覆盖他人私有应用');
        }
      }
    }
  }

  if (appKind === 'sdui' && !entry) {
    entry = `clouddock-sdui://${id}`;
  }

  const sduiSchemaJsonInput = normalizeSduiSchemaJson(body.sduiSchema ?? body.sdui_schema);
  const finalSduiSchemaJson = sduiSchemaJsonInput !== undefined
    ? sduiSchemaJsonInput
    : (existingRow ? existingRow.sdui_schema_json : null);
  if (appKind === 'sdui' && !finalSduiSchemaJson) {
    throw createHttpError(400, '原生微应用 (appKind="sdui") 必须提供有效的 sduiSchema 对象');
  }

  const permissionsList = normalizePermissionsList(body.permissions ?? body.declaredPermissions ?? body.declared_permissions);
  const finalPermissionsJson = permissionsList !== null
    ? JSON.stringify(permissionsList)
    : (existingRow ? existingRow.declared_permissions_json : null);

  const lanUrl = validateUrlProtocol(body.lanEntry || body.lanURL || body.lanUrl || '', { allowEmpty: true, autoHttps: true, fieldName: '局域网地址' });
  const iconUrl = validateUrlProtocol(body.icon || body.iconURL || body.iconUrl || '', { allowEmpty: true, fieldName: '图标地址' });
  const offlineZipUrl = validateUrlProtocol(body.offlineZipUrl || body.offlineZipURL || '', { allowEmpty: true, fieldName: '离线包地址' });
  const offlineSha256 = String(body.offlineSha256 ?? body.offline_sha256 ?? (existingRow?.offline_sha256 || '')).trim().slice(0, 128);
  const offlineVersion = String(body.offlineVersion ?? body.offline_version ?? (existingRow?.offline_version || '')).trim().slice(0, 32);
  const iconData = body.iconBase64 ? validateAndNormalizeIconBase64(body.iconBase64) : null;
  const pinned = parseBoolFlag(body.pinned ?? body.isPinned, defaultPinned) ? 1 : 0;
  const requireLock = parseBoolFlag(body.requireLock ?? body.require_lock, false) ? 1 : 0;
  const isHidden = parseBoolFlag(body.isHidden ?? body.is_hidden, false) ? 1 : 0;
  const userAgent = String(body.userAgent ?? body.user_agent ?? '').trim().slice(0, 255);
  const edgeSwipeBack = body.edgeSwipeBack === false || body.edgeSwipeBack === 'false' || body.edge_swipe_back === false ? 0 : 1;

  await pool.query(
    `INSERT INTO apps (
      id, owner_user_id, scope, name, subtitle, entry_url, lan_url, icon_url, icon_data,
      symbol_name, accent_hex, category, sort_order, is_pinned, sso_group, bottom_bar_mode,
      enable_bridge, allow_insecure_tls, keep_alive, offline_zip_url, offline_sha256, offline_version,
      app_kind, sdui_schema_json, declared_permissions_json,
      require_lock, is_hidden, user_agent, edge_swipe_back, updated_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON DUPLICATE KEY UPDATE
      owner_user_id = VALUES(owner_user_id),
      scope = VALUES(scope),
      name = VALUES(name),
      subtitle = VALUES(subtitle),
      entry_url = VALUES(entry_url),
      lan_url = VALUES(lan_url),
      icon_url = VALUES(icon_url),
      icon_data = COALESCE(VALUES(icon_data), icon_data),
      symbol_name = VALUES(symbol_name),
      accent_hex = VALUES(accent_hex),
      category = VALUES(category),
      sort_order = VALUES(sort_order),
      is_pinned = VALUES(is_pinned),
      sso_group = VALUES(sso_group),
      bottom_bar_mode = VALUES(bottom_bar_mode),
      enable_bridge = VALUES(enable_bridge),
      allow_insecure_tls = VALUES(allow_insecure_tls),
      keep_alive = VALUES(keep_alive),
      offline_zip_url = VALUES(offline_zip_url),
      offline_sha256 = VALUES(offline_sha256),
      offline_version = VALUES(offline_version),
      app_kind = VALUES(app_kind),
      sdui_schema_json = VALUES(sdui_schema_json),
      declared_permissions_json = VALUES(declared_permissions_json),
      require_lock = VALUES(require_lock),
      is_hidden = VALUES(is_hidden),
      user_agent = VALUES(user_agent),
      edge_swipe_back = VALUES(edge_swipe_back),
      updated_at = VALUES(updated_at)`,
    [
      id,
      scope === 'global' ? null : ownerUserId,
      scope,
      name.slice(0, 120),
      String(body.subtitle || '').slice(0, 255),
      entry.slice(0, 1024),
      lanUrl.slice(0, 1024),
      iconUrl.slice(0, 1024),
      iconData,
      String(body.symbol || body.symbolName || (appKind === 'sdui' ? 'square.grid.2x2.fill' : 'cloud.fill')).slice(0, 120),
      normalizeHexColor(body.themeColor || body.accentHex || body.color || '#0284C7'),
      String(body.category || (appKind === 'sdui' ? '原生微应用' : '自有平台')).slice(0, 64),
      Number.isFinite(Number(body.sortOrder)) ? Number(body.sortOrder) : 50,
      pinned,
      String(body.ssoGroup || '').slice(0, 64),
      String(body.bottomBarMode || body.bottomBarStyle || 'dock').slice(0, 24),
      body.enableBridge === false || body.enableBridge === 'false' ? 0 : 1,
      parseBoolFlag(body.allowInsecureTLS, false) ? 1 : 0,
      body.keepAlive === false || body.keepAlive === 'false' ? 0 : 1,
      offlineZipUrl.slice(0, 1024),
      offlineSha256,
      offlineVersion,
      appKind,
      finalSduiSchemaJson,
      finalPermissionsJson,
      requireLock,
      isHidden,
      userAgent,
      edgeSwipeBack,
      now
    ]
  );

  const [rows] = await pool.query('SELECT * FROM apps WHERE id = ? LIMIT 1', [id]);
  return serializeAppRow(rows[0], baseUrl);
}

// ========= 自定义小组件写入与增量更新 =========
async function upsertWidgetRecord(rawItem, { ownerUserId, scope = 'user', isAdmin = false, fallbackAppId = null, fallbackId = null, allowIncremental = false }) {
  if (!rawItem || typeof rawItem !== 'object') {
    throw createHttpError(400, '小组件参数格式无效');
  }
  const pool = getPool();
  const now = new Date();
  const targetScope = (String(rawItem.scope || scope).toLowerCase() === 'global' && isAdmin) ? 'global' : 'user';
  if (String(rawItem.scope || '').toLowerCase() === 'global' && !isAdmin) {
    throw createHttpError(403, '仅管理员可创建或修改全局小组件');
  }

  let id = String(rawItem.id || fallbackId || '').trim().slice(0, 80);
  if (!id) {
    id = `wgt_${crypto.randomBytes(8).toString('hex')}`;
  }

  const [existingRows] = await pool.query('SELECT * FROM user_widgets WHERE id = ? LIMIT 1', [id]);
  const existing = existingRows[0] || null;

  if (existing) {
    if (!isAdmin) {
      if (existing.scope === 'global') {
        throw createHttpError(403, '无权修改全局小组件');
      }
      if (existing.user_id !== ownerUserId) {
        throw createHttpError(403, '无权覆盖他人的小组件');
      }
    }
  }

  const isIncrementalUpdate = Boolean(existing && allowIncremental);
  const title = rawItem.title !== undefined && String(rawItem.title).trim() !== ''
    ? String(rawItem.title).trim().slice(0, 80)
    : (isIncrementalUpdate ? existing.title : '');
  if (!title) {
    throw createHttpError(400, '新建小组件时标题 (title) 不能为空');
  }

  const subtitle = rawItem.subtitle !== undefined
    ? String(rawItem.subtitle).trim().slice(0, 140)
    : (isIncrementalUpdate ? (existing.subtitle || '') : '');

  const templateRaw = rawItem.template !== undefined
    ? String(rawItem.template).trim().toLowerCase()
    : (isIncrementalUpdate ? existing.template : 'metric');
  if (!VALID_WIDGET_TEMPLATES.has(templateRaw)) {
    throw createHttpError(400, `不支持的小组件模板：${templateRaw}（允许 metric/list/status/markdown/progress/actions）`);
  }

  const sizeRaw = rawItem.size !== undefined
    ? String(rawItem.size).trim().toLowerCase()
    : (isIncrementalUpdate ? existing.size : 'medium');
  if (!VALID_WIDGET_SIZES.has(sizeRaw)) {
    throw createHttpError(400, `不支持的小组件尺寸：${sizeRaw}（允许 small/medium/large）`);
  }

  const sourceModeRaw = rawItem.sourceMode !== undefined
    ? String(rawItem.sourceMode).trim().toLowerCase()
    : (isIncrementalUpdate ? existing.source_mode : 'push');
  if (!VALID_WIDGET_MODES.has(sourceModeRaw)) {
    throw createHttpError(400, `不支持的小组件数据模式：${sourceModeRaw}（允许 push/pull）`);
  }

  const accentHex = rawItem.accentHex !== undefined || rawItem.color !== undefined
    ? normalizeHexColor(rawItem.accentHex || rawItem.color)
    : (isIncrementalUpdate ? (existing.accent_hex || '#0284C7') : '#0284C7');

  const appId = rawItem.appId !== undefined
    ? (String(rawItem.appId || '').trim().slice(0, 80) || null)
    : (fallbackAppId ? String(fallbackAppId).slice(0, 80) : (isIncrementalUpdate ? existing.app_id : null));

  const dataUrl = rawItem.dataUrl !== undefined
    ? validateUrlProtocol(rawItem.dataUrl, { allowEmpty: true, fieldName: '小组件数据源 URL' })
    : (isIncrementalUpdate ? (existing.data_url || '') : '');

  const refreshSeconds = rawItem.refreshSeconds !== undefined
    ? Math.max(30, Math.min(86400, Number(rawItem.refreshSeconds) || 300))
    : (isIncrementalUpdate ? Number(existing.refresh_seconds ?? 300) : 300);

  const sortOrder = rawItem.sortOrder !== undefined
    ? (Number.isFinite(Number(rawItem.sortOrder)) ? Number(rawItem.sortOrder) : 50)
    : (isIncrementalUpdate ? Number(existing.sort_order ?? 50) : 50);

  const isEnabled = rawItem.isEnabled !== undefined
    ? (parseBoolFlag(rawItem.isEnabled, true) ? 1 : 0)
    : (isIncrementalUpdate ? Number(existing.is_enabled ?? 1) : 1);

  let payloadObj = rawItem.payload;
  if (payloadObj === undefined) {
    if (isIncrementalUpdate) {
      try { payloadObj = JSON.parse(existing.payload_json || '{}'); } catch { payloadObj = {}; }
    } else {
      payloadObj = {};
    }
  }
  if (typeof payloadObj !== 'object' || payloadObj === null) {
    throw createHttpError(400, '小组件 payload 必须为 JSON 对象');
  }
  const payloadJson = JSON.stringify(payloadObj);
  if (Buffer.byteLength(payloadJson, 'utf8') > 256 * 1024) {
    throw createHttpError(400, '小组件 payload 超过 256KB 上限');
  }

  const finalUserId = existing ? existing.user_id : ownerUserId;
  const finalScope = existing ? (rawItem.scope !== undefined ? targetScope : existing.scope) : targetScope;

  if (existing) {
    await pool.query(
      `UPDATE user_widgets SET
        scope = ?, app_id = ?, title = ?, subtitle = ?, template = ?, size = ?,
        accent_hex = ?, source_mode = ?, data_url = ?, refresh_seconds = ?,
        payload_json = ?, sort_order = ?, is_enabled = ?, updated_at = ?
       WHERE id = ?`,
      [
        finalScope, appId, title, subtitle, templateRaw, sizeRaw,
        accentHex, sourceModeRaw, dataUrl, refreshSeconds,
        payloadJson, sortOrder, isEnabled, now, id
      ]
    );
  } else {
    await pool.query(
      `INSERT INTO user_widgets (
        id, user_id, scope, app_id, title, subtitle, template, size, accent_hex,
        source_mode, data_url, refresh_seconds, payload_json, sort_order, is_enabled, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [
        id, finalUserId, finalScope, appId, title, subtitle, templateRaw, sizeRaw, accentHex,
        sourceModeRaw, dataUrl, refreshSeconds, payloadJson, sortOrder, isEnabled, now
      ]
    );
  }

  const [savedRows] = await pool.query('SELECT * FROM user_widgets WHERE id = ? LIMIT 1', [id]);
  return serializeWidgetRow(savedRows[0]);
}

function parsePlistKeyValue(xmlText, keyName) {
  const re = new RegExp(`<key>${keyName}<\\/key>\\s*<string>([^<]*)<\\/string>`, 'i');
  const m = xmlText.match(re);
  return m ? m[1].trim() : '';
}

// ========= SSO v1 一次性短期 Ticket =========
function signSsoTicket(rawId) {
  const secret = process.env.JWT_SECRET || 'clouddock-change-me-in-production-secret-2026';
  return crypto.createHmac('sha256', `sso-v1:${secret}`).update(rawId).digest('hex').slice(0, 32);
}

function issueSsoTicket(user, appId) {
  const now = Date.now();
  if (ssoTickets.size >= MAX_SSO_TICKETS) {
    for (const [k, v] of ssoTickets.entries()) {
      if (v.expiresAt <= now) ssoTickets.delete(k);
    }
    if (ssoTickets.size >= MAX_SSO_TICKETS) {
      const firstKey = ssoTickets.keys().next().value;
      if (firstKey) ssoTickets.delete(firstKey);
    }
  }
  const rawId = `cdtk_${crypto.randomBytes(16).toString('hex')}`;
  const sig = signSsoTicket(rawId);
  const ticket = `${rawId}.${sig}`;
  const expiresAt = now + SSO_TICKET_TTL_MS;
  ssoTickets.set(ticket, {
    user: {
      id: user.id,
      username: user.username,
      displayName: user.display_name,
      role: user.role
    },
    appId,
    expiresAt
  });
  return { ticket, expiresAt };
}

function consumeSsoTicket(ticket) {
  const raw = String(ticket || '').trim();
  const parts = raw.split('.');
  if (parts.length !== 2) return null;
  const [rawId, sig] = parts;
  const expected = signSsoTicket(rawId);
  const a = Buffer.from(sig);
  const b = Buffer.from(expected);
  if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) return null;

  const entry = ssoTickets.get(raw);
  if (!entry) return null;
  ssoTickets.delete(raw); // 消费即焚
  if (entry.expiresAt <= Date.now()) return null;
  return entry;
}

// ========= 通用流式写入 ZIP/IPA 临时文件 + 边写边算 SHA-256 + ZIP 魔数校验 =========
async function streamZipToTempFile(req, tmpPath, { maxBytes = MAX_IPA_BYTES, minBytes = 1024, label = 'IPA' } = {}) {
  return new Promise((resolve, reject) => {
    const hash = crypto.createHash('sha256');
    const ws = fs.createWriteStream(tmpPath, { flags: 'wx' });
    let totalBytes = 0;
    const magicChunks = [];
    let magicLen = 0;
    let settled = false;

    const fail = err => {
      if (settled) return;
      settled = true;
      req.unpipe?.(ws);
      ws.destroy();
      fs.promises.unlink(tmpPath).catch(() => {});
      reject(err);
    };

    ws.on('error', err => fail(err));

    req.on('data', chunk => {
      if (settled) return;
      totalBytes += chunk.length;
      if (totalBytes > maxBytes) {
        req.destroy();
        const limitMb = Math.round(maxBytes / (1024 * 1024));
        fail(createHttpError(413, `${label} 文件超过 ${limitMb}MB 上限`));
        return;
      }
      if (magicLen < 4) {
        const need = Math.min(4 - magicLen, chunk.length);
        magicChunks.push(chunk.subarray(0, need));
        magicLen += need;
      }
      hash.update(chunk);
      if (!ws.write(chunk)) {
        req.pause();
        ws.once('drain', () => req.resume());
      }
    });

    req.on('aborted', () => fail(createHttpError(400, '客户端中断上传')));
    req.on('error', err => fail(err));

    req.on('end', () => {
      if (settled) return;
      ws.end(() => {
        if (settled) return;
        if (totalBytes < minBytes) {
          fail(createHttpError(400, `上传的 ${label} 文件无效或过小`));
          return;
        }
        const magic = Buffer.concat(magicChunks);
        if (magic.length < 4 || magic[0] !== 0x50 || magic[1] !== 0x4b || magic[2] !== 0x03 || magic[3] !== 0x04) {
          fail(createHttpError(400, `上传的文件不是有效的 ${label}/ZIP 归档（魔数校验失败）`));
          return;
        }
        settled = true;
        resolve({ sizeBytes: totalBytes, sha256: hash.digest('hex') });
      });
    });
  });
}

async function streamIpaToTempFile(req, tmpPath) {
  return streamZipToTempFile(req, tmpPath, { maxBytes: MAX_IPA_BYTES, minBytes: 1024, label: 'IPA' });
}

function serveRangeDownload(req, res, dirPath, rawName, notFoundMsg = '文件不存在') {
  const filename = path.basename(rawName);
  if (!filename || filename !== rawName || filename.startsWith('.') || !/^[0-9A-Za-z._-]+$/.test(filename)) {
    sendJSON(res, 400, { error: '文件名不合法' });
    return;
  }
  const filePath = path.join(dirPath, filename);
  if (!fs.existsSync(filePath)) {
    sendJSON(res, 404, { error: notFoundMsg });
    return;
  }
  const stat = fs.statSync(filePath);
  const total = stat.size;
  const rangeHeader = req.headers.range;

  if (rangeHeader) {
    const m = /^bytes=(\d*)-(\d*)$/.exec(String(rangeHeader).trim());
    if (!m) {
      res.writeHead(416, { 'Content-Range': `bytes */${total}` });
      res.end();
      return;
    }
    let start = m[1] ? Number(m[1]) : 0;
    let end = m[2] ? Number(m[2]) : total - 1;
    if (!m[1] && m[2]) {
      const suffixLen = Number(m[2]);
      start = Math.max(0, total - suffixLen);
      end = total - 1;
    }
    if (!Number.isInteger(start) || !Number.isInteger(end) || start < 0 || start >= total || end < start) {
      res.writeHead(416, { 'Content-Range': `bytes */${total}` });
      res.end();
      return;
    }
    end = Math.min(end, total - 1);
    res.writeHead(206, {
      'Content-Type': 'application/octet-stream',
      'Accept-Ranges': 'bytes',
      'Content-Range': `bytes ${start}-${end}/${total}`,
      'Content-Length': end - start + 1,
      'X-Content-Type-Options': 'nosniff',
      'Content-Disposition': `attachment; filename="${filename}"`
    });
    fs.createReadStream(filePath, { start, end }).pipe(res);
    return;
  }

  res.writeHead(200, {
    'Content-Type': 'application/octet-stream',
    'Accept-Ranges': 'bytes',
    'Content-Length': total,
    'X-Content-Type-Options': 'nosniff',
    'Content-Disposition': `attachment; filename="${filename}"`
  });
  fs.createReadStream(filePath).pipe(res);
}

// ========= 脚本写入复用（用户态 + Circle Store 安装共用）=========
async function upsertScriptRecord(rawItem, { userId, fallbackId = null }) {
  const pool = getPool();
  const name = String(rawItem?.name || '').trim().slice(0, 120);
  const matchPattern = String(rawItem?.matchPattern || rawItem?.match_pattern || '').trim().slice(0, 255);
  if (!name || !matchPattern) {
    throw createHttpError(400, '脚本名称 (name) 与站点匹配规则 (matchPattern) 不能为空');
  }
  const id = String(rawItem?.id || fallbackId || '').trim().slice(0, 96) || `scr_${crypto.randomBytes(8).toString('hex')}`;
  const [existing] = await pool.query('SELECT id, user_id FROM user_scripts WHERE id = ? LIMIT 1', [id]);
  if (existing.length > 0 && existing[0].user_id !== userId) {
    throw createHttpError(403, '无权覆盖他人的脚本');
  }
  const jsCode = String(rawItem?.jsCode ?? rawItem?.js_code ?? '');
  const cssCode = String(rawItem?.cssCode ?? rawItem?.css_code ?? '');
  const runAt = rawItem?.runAt === 'start' || rawItem?.run_at === 'start' ? 'start' : 'end';
  const isEnabled = rawItem?.isEnabled === false || rawItem?.is_enabled === false ? 0 : 1;
  const now = new Date();

  if (existing.length > 0) {
    await pool.query(
      `UPDATE user_scripts SET name = ?, match_pattern = ?, js_code = ?, css_code = ?, run_at = ?, is_enabled = ?, updated_at = ?
       WHERE id = ? AND user_id = ?`,
      [name, matchPattern, jsCode, cssCode, runAt, isEnabled, now, id, userId]
    );
  } else {
    await pool.query(
      `INSERT INTO user_scripts (id, user_id, name, match_pattern, js_code, css_code, run_at, is_enabled, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [id, userId, name, matchPattern, jsCode, cssCode, runAt, isEnabled, now]
    );
  }
  const [savedRows] = await pool.query('SELECT * FROM user_scripts WHERE id = ? AND user_id = ? LIMIT 1', [id, userId]);
  return serializeScriptRow(savedRows[0]);
}

// ========= AI 摘要调用（复用 AI 代理环境变量配置，供 CloudFlow ai_summarize 使用）=========
async function callAiSummarize({ text = '', prompt = '请用简洁清晰的中文总结以下内容的核心要点', model = '' } = {}) {
  const apiBase = String(process.env.AI_API_BASE || '').trim();
  const apiKey = String(process.env.AI_API_KEY || '').trim();
  const finalModel = String(model || process.env.AI_MODEL || 'gpt-4o-mini').trim();
  if (!apiBase || !apiKey) {
    throw createHttpError(503, '服务端未配置 AI_API_BASE / AI_API_KEY，无法执行 ai_summarize 动作');
  }
  const endpoint = apiBase.replace(/\/+$/, '').endsWith('/chat/completions')
    ? apiBase.replace(/\/+$/, '')
    : `${apiBase.replace(/\/+$/, '')}/chat/completions`;

  let resp;
  try {
    resp = await fetch(endpoint, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Authorization': `Bearer ${apiKey}`
      },
      body: JSON.stringify({
        model: finalModel,
        stream: false,
        messages: [
          { role: 'system', content: String(prompt || '请用简洁中文总结核心要点').slice(0, 2000) },
          { role: 'user', content: String(text || '').slice(0, 30000) || '无输入内容' }
        ]
      }),
      redirect: 'error',
      signal: AbortSignal.timeout(45000)
    });
  } catch (err) {
    throw createHttpError(502, `AI 总结请求失败：${err?.message || '网络异常'}`);
  }
  if (!resp.ok) {
    const errText = (await resp.text().catch(() => '')).slice(0, 300);
    throw createHttpError(502, `AI 总结上游错误 (${resp.status})：${errText}`);
  }
  const data = await resp.json().catch(() => ({}));
  const reply = String(data?.choices?.[0]?.message?.content || '').trim();
  return reply || 'AI 未返回有效摘要';
}

// ========= 统一消息写入 + SSE 广播 + 异步触发 CloudFlow on_message =========
async function createMessageRecord({
  userId,
  title,
  body,
  group = '默认通知',
  level = 'info',
  jumpUrl = '',
  iconUrl = '',
  sound = 'default',
  extra = null,
  createdBy = '',
  depth = 0,
  isAdmin = null
}) {
  const pool = getPool();
  const safeTitle = (String(title || '').trim() || '新消息提醒').slice(0, 200);
  const safeBody = String(body || '').trim().slice(0, 4000);
  if (!safeBody) {
    throw createHttpError(400, '消息正文内容 (body) 不能为空');
  }
  const safeGroup = String(group || '默认通知').slice(0, 64);
  const safeLevel = ['info', 'warn', 'critical'].includes(level) ? level : 'info';
  const safeJumpUrl = validateUrlProtocol(jumpUrl || '', { allowCloudDock: true, allowEmpty: true, fieldName: 'jumpUrl' }).slice(0, 1024);
  const safeIconUrl = validateUrlProtocol(iconUrl || '', { allowEmpty: true, fieldName: 'iconUrl' }).slice(0, 1024);
  const safeSound = String(sound || 'default').slice(0, 64);
  const extraJson = extra && typeof extra === 'object' ? JSON.stringify(extra) : null;
  const now = new Date();

  const [ins] = await pool.query(
    `INSERT INTO messages (user_id, title, body, msg_group, level, jump_url, icon_url, sound, extra_json, is_read, created_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)`,
    [userId, safeTitle, safeBody, safeGroup, safeLevel, safeJumpUrl, safeIconUrl, safeSound, extraJson, now]
  );
  const [mRows] = await pool.query('SELECT * FROM messages WHERE id = ? LIMIT 1', [ins.insertId]);
  const msgObj = serializeMessageRow(mRows[0]);

  const pushInfo = await recordAndBroadcastPush({
    targetUserId: userId,
    eventType: 'message_new',
    refId: `msg.${msgObj.id}`,
    payload: msgObj,
    message: `${msgObj.title}：${msgObj.body}`,
    createdBy,
    barkJumpUrl: safeJumpUrl || 'clouddock://messages'
  });

  // 异步匹配该用户的 on_message 自动化流（携带 depth 防死循环）
  setImmediate(() => {
    flowEngine.handleIncomingMessage(userId, msgObj, { depth, isAdmin }).catch(err => {
      console.error('[CloudFlow] 入站消息异步触发异常:', err?.message || err);
    });
  });

  return { message: msgObj, onlineDelivered: pushInfo.onlineDelivered };
}

async function getUserRoleById(userId) {
  const pool = getPool();
  const [rows] = await pool.query('SELECT role FROM users WHERE id = ? LIMIT 1', [userId]);
  return rows.length ? rows[0].role : 'member';
}

const flowEngine = createFlowEngine({
  getPool,
  serializeFlowRow,
  serializeFlowRunRow,
  executeSafeWebhook,
  upsertWidgetRecord,
  recordAndBroadcastPush,
  createMessageRecord,
  callAiSummarize,
  getUserRoleById
});

// ========= 复合包原子同步（供 open/app/push、open/sdui/push、apps/sync-upload 共用）=========
async function syncAttachedWidgetsAndFlows(body, { ownerUserId, scope, isAdmin, app, baseUrl, createdBy }) {
  const rawWidgets = [];
  if (body.widget && typeof body.widget === 'object' && !Array.isArray(body.widget)) {
    rawWidgets.push(body.widget);
  }
  if (Array.isArray(body.widgets)) {
    for (const w of body.widgets) {
      if (w && typeof w === 'object') rawWidgets.push(w);
    }
  }
  const savedWidgets = [];
  for (let idx = 0; idx < rawWidgets.length; idx++) {
    const wInput = rawWidgets[idx];
    const fallbackId = app ? `${app.id}.widget.${idx}`.slice(0, 80) : null;
    const savedWidget = await upsertWidgetRecord(
      app ? { ...wInput, appId: app.id } : wInput,
      {
        ownerUserId,
        scope,
        isAdmin,
        fallbackAppId: app ? app.id : null,
        fallbackId,
        allowIncremental: true
      }
    );
    savedWidgets.push(savedWidget);
    await recordAndBroadcastPush({
      targetUserId: savedWidget.scope === 'global' ? null : ownerUserId,
      eventType: 'widget_upsert',
      refId: savedWidget.id,
      payload: savedWidget,
      message: app
        ? `应用「${app.name}」已同步主屏小组件「${savedWidget.title}」`
        : `小组件「${savedWidget.title}」已同步`,
      createdBy
    });
  }

  const rawFlows = [];
  if (body.flow && typeof body.flow === 'object' && !Array.isArray(body.flow)) {
    rawFlows.push(body.flow);
  }
  if (Array.isArray(body.flows)) {
    for (const f of body.flows) {
      if (f && typeof f === 'object') rawFlows.push(f);
    }
  }
  const savedFlows = [];
  for (let idx = 0; idx < rawFlows.length; idx++) {
    const fInput = rawFlows[idx];
    const fallbackId = app ? `${app.id}.flow.${idx}`.slice(0, 80) : null;
    const savedFlow = await flowEngine.upsertFlow(fInput, {
      userId: ownerUserId,
      isAdmin,
      baseUrl,
      fallbackId
    });
    savedFlows.push(savedFlow);
    await recordAndBroadcastPush({
      targetUserId: ownerUserId,
      eventType: 'flow_upsert',
      refId: savedFlow.id,
      payload: savedFlow,
      message: app
        ? `应用「${app.name}」已注册自动化流「${savedFlow.name}」`
        : `自动化流「${savedFlow.name}」已同步`,
      createdBy
    });
  }

  return { savedWidgets, savedFlows };
}

// ========= 解决多用户安装同一 Circle Store 包时的主键隔离 =========
async function resolveScopedInstallId(table, ownerCol, desiredId, userId) {
  const pool = getPool();
  const baseId = String(desiredId || '').trim().slice(0, 80);
  if (!baseId) return '';
  const [rows] = await pool.query(`SELECT id, \`${ownerCol}\` AS owner_id FROM \`${table}\` WHERE id = ? LIMIT 1`, [baseId]);
  if (!rows.length || rows[0].owner_id === userId) {
    return baseId;
  }
  return `${baseId}__${userId}`.slice(0, 80);
}

async function handleRequest(req, res) {
  if (req.method === 'OPTIONS') {
    res.writeHead(204, {
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Headers': 'Authorization, Content-Type, X-CloudDock-Auth, X-CloudDock-Server-Code, X-CloudDock-Ticket',
      'Access-Control-Allow-Methods': 'GET, POST, PUT, DELETE, OPTIONS'
    });
    res.end();
    return;
  }

  const pool = getPool();
  const urlObj = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const pathname = urlObj.pathname;
  const base = resolvePublicBase(req);

  if (await handlePublicRoutes({
    req, res, pool, urlObj, pathname, base,
    publicDir: path.join(__dirname, 'public'),
    RELEASES_DIR, STORE_ZIPS_DIR, ANISETTE_NAME, DEFAULT_BUNDLE_ID,
    sseClients, flowEngine, flowHookLimiter,
    proxyAnisette, checkAnisetteHealth, buildReleaseLinks, resolveReleaseByParam,
    parsePlistKeyValue, serveRangeDownload, enforceRateLimit,
    readRawBody, readJSONBody, sendJSON, sendHtml
  })) {
    return;
  }

  if (await handleOpenApiRoutes({
    req, res, pool, pathname, base,
    openApiLimiter, ssoVerifyLimiter, flowEngine,
    getServerCode,
    enforceRateLimit, readJSONWithRaw, authenticateOpenEncrypted,
    createMessageRecord, recordAndBroadcastPush, upsertAppRecord,
    upsertWidgetRecord, syncAttachedWidgetsAndFlows, consumeSsoTicket, sendJSON
  })) {
    return;
  }

  // 静态主页与图标
  if (req.method === 'GET' && (pathname === '/' || pathname === '/index.html')) {
    const html = fs.readFileSync(path.join(__dirname, 'public', 'index.html'), 'utf8');
    sendHtml(res, 200, html, { 'Cache-Control': 'no-cache' });
    return;
  }

  if (req.method === 'GET' && pathname === '/icon.png') {
    const fallbackIcon = path.join(__dirname, 'public', 'icon.png');
    const devIcon = path.join(__dirname, '..', '..', 'DesignAssets', 'app_icon_sky_light.png');
    const target = fs.existsSync(fallbackIcon) ? fallbackIcon : devIcon;
    if (fs.existsSync(target)) {
      res.writeHead(200, {
        'Content-Type': 'image/png',
        'X-Content-Type-Options': 'nosniff',
        'Cache-Control': 'public, max-age=86400'
      });
      fs.createReadStream(target).pipe(res);
      return;
    }
    res.writeHead(404).end();
    return;
  }

  // ========= 账户登录与自助注册（限流 + 异步 scrypt + 假校验防枚举）=========
  if (req.method === 'POST' && pathname === '/api/v1/auth/register') {
    if (!enforceRateLimit(registerLimiter, req, res, 'register')) return;
    if (!ALLOW_REGISTER) {
      sendJSON(res, 403, { error: '当前服务器已关闭自助注册，请联系管理员在用户管理中为你创建账号' });
      return;
    }
    const body = await readJSONBody(req);
    const username = String(body.username || '').trim();
    const password = String(body.password || '');
    const displayName = String(body.displayName || username).trim().slice(0, 120);
    if (username.length < 2 || username.length > 64 || password.length < 6) {
      sendJSON(res, 400, { error: '用户名需为 2~64 位，密码至少 6 位' });
      return;
    }
    const barkUrl = String(body.barkUrl || '').trim();
    if (barkUrl) {
      await assertSafeExternalUrl(barkUrl, { requireHttps: true, allowBarkHosts: true, fieldName: 'Bark 推送地址' });
    }
    const [exists] = await pool.query('SELECT id FROM users WHERE username = ? LIMIT 1', [username]);
    if (exists.length) { sendJSON(res, 409, { error: '该用户名已被注册' }); return; }
    const id = `user_${crypto.randomBytes(6).toString('hex')}`;
    const pushKey = generateUserKey();
    const passHash = await hashPasswordAsync(password);
    const now = new Date();
    await pool.query(
      `INSERT INTO users (id, username, display_name, password_hash, role, status, token_version, push_key, bark_url, created_at, updated_at)
       VALUES (?, ?, ?, ?, 'member', 'active', 1, ?, ?, ?, ?)`,
      [id, username, displayName, passHash, pushKey, barkUrl, now, now]
    );
    const [uRows] = await pool.query('SELECT * FROM users WHERE id = ? LIMIT 1', [id]);
    sendJSON(res, 201, { token: signToken(uRows[0]), user: serializeUserRow(uRows[0]) });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/auth/login') {
    if (!enforceRateLimit(loginLimiter, req, res, 'login')) return;
    const body = await readJSONBody(req);
    const username = String(body.username || '').trim();
    const password = String(body.password || '');
    const [rows] = await pool.query('SELECT * FROM users WHERE username = ? LIMIT 1', [username]);
    if (!rows.length) {
      await verifyPasswordDummy(password);
      sendJSON(res, 401, { error: '账号或密码错误' });
      return;
    }
    const matched = await verifyPassword(password, rows[0].password_hash);
    if (!matched) {
      sendJSON(res, 401, { error: '账号或密码错误' });
      return;
    }
    if (rows[0].status !== 'active') {
      sendJSON(res, 403, { error: '该账号已被管理员禁用，请联系管理员' });
      return;
    }
    sendJSON(res, 200, { token: signToken(rows[0]), user: serializeUserRow(rows[0]) });
    return;
  }

  // ========= 以下所有 /api/v1/* 接口必须携带有效 JWT（含 token_version 校验）=========
  const currentUser = await authenticateJWT(req, urlObj);
  if (!currentUser) {
    sendJSON(res, 401, { error: '未登录或登录已过期' });
    return;
  }

  if (req.method === 'GET' && pathname === '/api/v1/auth/me') {
    const [evRows] = await pool.query('SELECT COALESCE(MAX(id), 0) AS maxId FROM push_events');
    const [unreadRows] = await pool.query('SELECT COUNT(*) AS cnt FROM messages WHERE user_id = ? AND is_read = 0', [currentUser.id]);
    const latestRelease = await resolveReleaseByParam('latest');
    sendJSON(res, 200, {
      user: serializeUserRow(currentUser),
      unreadMessages: Number(unreadRows[0].cnt || 0),
      latestEventId: Number(evRows[0].maxId || 0),
      latestRelease: latestRelease ? buildReleaseLinks(latestRelease, base) : null,
      endpoints: {
        docsURL: `${base}/docs`,
        apiMarkdownURL: `${base}/docs/api.md`,
        notifyURL: `${base}/api/v1/open/notify`,
        appPushURL: `${base}/api/v1/open/app/push`,
        appRemoveURL: `${base}/api/v1/open/app/remove`,
        sduiPushURL: `${base}/api/v1/open/sdui/push`,
        flowPushURL: `${base}/api/v1/open/flow/push`,
        widgetPushURL: `${base}/api/v1/open/widget/push`,
        widgetRemoveURL: `${base}/api/v1/open/widget/remove`,
        storePackagesURL: `${base}/api/v1/store/packages`,
        ssoVerifyURL: `${base}/api/v1/sso/verify`,
        installPageURL: `${base}/install/latest`,
        autoInstallPageURL: `${base}/install/latest?auto=1`,
        udidPageURL: `${base}/udid`,
        anisetteURL: `${base}/anisette`,
        sidestoreSourceURL: `${base}/sidestore/source.json`,
        sidestoreAddSourceURL: `sidestore://source?url=${encodeURIComponent(`${base}/sidestore/source.json`)}`
      }
    });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/auth/rotate-key') {
    const newKey = generateUserKey();
    await pool.query('UPDATE users SET push_key = ?, updated_at = ? WHERE id = ?', [newKey, new Date(), currentUser.id]);
    sendJSON(res, 200, { ok: true, pushKey: newKey });
    return;
  }

  if (req.method === 'PUT' && pathname === '/api/v1/auth/profile') {
    const body = await readJSONBody(req);
    const displayName = String(body.displayName || currentUser.display_name).trim().slice(0, 120);
    const barkUrl = body.barkUrl !== undefined ? String(body.barkUrl).trim().slice(0, 512) : (currentUser.bark_url || '');
    if (barkUrl) {
      await assertSafeExternalUrl(barkUrl, { requireHttps: true, allowBarkHosts: true, fieldName: 'Bark 推送地址' });
    }
    const now = new Date();
    await pool.query('UPDATE users SET display_name = ?, bark_url = ?, updated_at = ? WHERE id = ?', [displayName, barkUrl, now, currentUser.id]);
    let newToken = null;
    if (body.newPassword && String(body.newPassword).length >= 6) {
      const nextHash = await hashPasswordAsync(body.newPassword);
      await pool.query(
        'UPDATE users SET password_hash = ?, token_version = token_version + 1, updated_at = ? WHERE id = ?',
        [nextHash, now, currentUser.id]
      );
      const [refreshed] = await pool.query('SELECT * FROM users WHERE id = ? LIMIT 1', [currentUser.id]);
      newToken = signToken(refreshed[0]);
    }
    sendJSON(res, 200, { ok: true, displayName, barkUrl, ...(newToken ? { token: newToken } : {}) });
    return;
  }

  // ========= 管理员专属：服务端固定加密 Code 管理 =========
  if (req.method === 'GET' && pathname === '/api/v1/admin/server-code') {
    if (currentUser.role !== 'admin') { sendJSON(res, 403, { error: '仅管理员可查看服务端固定 Code' }); return; }
    const info = await getServerCode();
    sendJSON(res, 200, { serverCode: info.code, updatedAt: info.updatedAt });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/admin/server-code') {
    if (currentUser.role !== 'admin') { sendJSON(res, 403, { error: '仅管理员可修改服务端固定 Code' }); return; }
    const body = await readJSONBody(req);
    const nextCode = body.random || !body.serverCode ? generateServerCode() : String(body.serverCode).trim();
    const info = await updateServerCode(nextCode);
    sendJSON(res, 200, { ok: true, serverCode: info.code, updatedAt: info.updatedAt });
    return;
  }

  // ========= 管理员专属：用户全生命周期管理 =========
  if (req.method === 'GET' && pathname === '/api/v1/admin/users') {
    if (currentUser.role !== 'admin') { sendJSON(res, 403, { error: '仅管理员可访问' }); return; }
    const [rows] = await pool.query(
      'SELECT id, username, display_name, role, status, push_key, bark_url, created_at FROM users ORDER BY created_at ASC'
    );
    sendJSON(res, 200, { users: rows.map(serializeUserRow) });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/admin/users') {
    if (currentUser.role !== 'admin') { sendJSON(res, 403, { error: '仅管理员可操作' }); return; }
    const body = await readJSONBody(req);
    const username = String(body.username || '').trim();
    const password = String(body.password || '');
    const role = body.role === 'admin' ? 'admin' : 'member';
    if (username.length < 2 || username.length > 64 || password.length < 6) {
      sendJSON(res, 400, { error: '用户名需为 2~64 位，密码至少 6 位' });
      return;
    }
    const barkUrl = String(body.barkUrl || '').trim();
    if (barkUrl) {
      await assertSafeExternalUrl(barkUrl, { requireHttps: true, allowBarkHosts: true, fieldName: 'Bark 推送地址' });
    }
    const [exists] = await pool.query('SELECT id FROM users WHERE username = ? LIMIT 1', [username]);
    if (exists.length) { sendJSON(res, 409, { error: '该用户名已存在' }); return; }
    const id = `user_${crypto.randomBytes(6).toString('hex')}`;
    const pushKey = generateUserKey();
    const passHash = await hashPasswordAsync(password);
    const now = new Date();
    await pool.query(
      `INSERT INTO users (id, username, display_name, password_hash, role, status, token_version, push_key, bark_url, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, 'active', 1, ?, ?, ?, ?)`,
      [id, username, String(body.displayName || username).slice(0, 120), passHash, role, pushKey, barkUrl, now, now]
    );
    const [rows] = await pool.query('SELECT * FROM users WHERE id = ? LIMIT 1', [id]);
    sendJSON(res, 201, { ok: true, user: serializeUserRow(rows[0]) });
    return;
  }

  if (req.method === 'PUT' && pathname.startsWith('/api/v1/admin/users/')) {
    if (currentUser.role !== 'admin') { sendJSON(res, 403, { error: '仅管理员可操作' }); return; }
    const targetId = safeDecodeURIComponent(pathname.slice('/api/v1/admin/users/'.length));
    const body = await readJSONBody(req);
    const [rows] = await pool.query('SELECT * FROM users WHERE id = ? LIMIT 1', [targetId]);
    if (!rows.length) { sendJSON(res, 404, { error: '用户不存在' }); return; }
    if (targetId === currentUser.id && body.status === 'disabled') {
      sendJSON(res, 400, { error: '不能禁用当前登录的管理员账号' });
      return;
    }
    const nextDisplay = body.displayName !== undefined ? String(body.displayName).trim().slice(0, 120) : rows[0].display_name;
    const nextRole = body.role === 'admin' || body.role === 'member' ? body.role : rows[0].role;
    const nextStatus = body.status === 'disabled' || body.status === 'active' ? body.status : rows[0].status;
    const now = new Date();
    const shouldRevoke = nextStatus === 'disabled' && rows[0].status !== 'disabled';
    await pool.query(
      `UPDATE users SET display_name = ?, role = ?, status = ?, token_version = token_version + ?, updated_at = ? WHERE id = ?`,
      [nextDisplay || rows[0].username, nextRole, nextStatus, shouldRevoke ? 1 : 0, now, targetId]
    );
    if (body.newPassword && String(body.newPassword).length >= 6) {
      const nextHash = await hashPasswordAsync(body.newPassword);
      await pool.query(
        'UPDATE users SET password_hash = ?, token_version = token_version + 1, updated_at = ? WHERE id = ?',
        [nextHash, now, targetId]
      );
    }
    const [updated] = await pool.query('SELECT * FROM users WHERE id = ? LIMIT 1', [targetId]);
    sendJSON(res, 200, { ok: true, user: serializeUserRow(updated[0]) });
    return;
  }

  if (req.method === 'DELETE' && pathname.startsWith('/api/v1/admin/users/')) {
    if (currentUser.role !== 'admin') { sendJSON(res, 403, { error: '仅管理员可操作' }); return; }
    const targetId = safeDecodeURIComponent(pathname.slice('/api/v1/admin/users/'.length));
    if (targetId === currentUser.id) {
      sendJSON(res, 400, { error: '不能删除当前正在登录的管理员自己' });
      return;
    }
    await pool.query("DELETE FROM apps WHERE owner_user_id = ? AND scope = 'user'", [targetId]);
    await pool.query("DELETE FROM user_widgets WHERE user_id = ? AND scope = 'user'", [targetId]);
    await pool.query('DELETE FROM user_flows WHERE user_id = ?', [targetId]);
    await pool.query('DELETE FROM flow_runs WHERE user_id = ?', [targetId]);
    const [info] = await pool.query('DELETE FROM users WHERE id = ?', [targetId]);
    if (!info.affectedRows) { sendJSON(res, 404, { error: '用户不存在' }); return; }
    sendJSON(res, 200, { ok: true, deletedUserId: targetId });
    return;
  }

  if (req.method === 'POST' && pathname.startsWith('/api/v1/admin/users/') && pathname.endsWith('/rotate-key')) {
    if (currentUser.role !== 'admin') { sendJSON(res, 403, { error: '仅管理员可操作' }); return; }
    const targetId = safeDecodeURIComponent(pathname.slice('/api/v1/admin/users/'.length, -'/rotate-key'.length));
    const newKey = generateUserKey();
    const [info] = await pool.query('UPDATE users SET push_key = ?, updated_at = ? WHERE id = ?', [newKey, new Date(), targetId]);
    if (!info.affectedRows) { sendJSON(res, 404, { error: '用户不存在' }); return; }
    sendJSON(res, 200, { ok: true, userId: targetId, pushKey: newKey });
    return;
  }

  // 管理员查看已收集的设备与 UDID 列表
  if (req.method === 'GET' && pathname === '/api/v1/admin/udids') {
    if (currentUser.role !== 'admin') { sendJSON(res, 403, { error: '仅管理员可访问' }); return; }
    const [rows] = await pool.query(
      `SELECT d.*, u.username, u.display_name
       FROM devices d LEFT JOIN users u ON u.id = d.user_id
       ORDER BY d.last_seen_at DESC`
    );
    const onlineSet = new Set(Array.from(sseClients).map(c => c.deviceId));
    sendJSON(res, 200, {
      devices: rows.map(r => ({
        deviceId: r.device_id,
        deviceName: r.device_name,
        model: r.model,
        osVersion: r.os_version,
        appVersion: r.app_version,
        udid: r.udid || '',
        username: r.username || '',
        displayName: r.display_name || '',
        online: onlineSet.has(r.device_id),
        lastSeenAt: r.last_seen_at ? new Date(r.last_seen_at).toISOString() : ''
      }))
    });
    return;
  }

  // ========= 设备注册（禁止普通用户覆盖已绑定他人的 device_id）=========
  if (req.method === 'POST' && pathname === '/api/v1/devices/register') {
    const body = await readJSONBody(req);
    const deviceId = String(body.deviceId || '').trim().slice(0, 96);
    if (!deviceId) { sendJSON(res, 400, { error: '缺少 deviceId' }); return; }

    const [existing] = await pool.query('SELECT user_id FROM devices WHERE device_id = ? LIMIT 1', [deviceId]);
    if (existing.length && existing[0].user_id && existing[0].user_id !== currentUser.id && currentUser.role !== 'admin') {
      sendJSON(res, 403, { error: '该设备已绑定到其他账号，禁止越权覆盖' });
      return;
    }

    const now = new Date();
    await pool.query(
      `INSERT INTO devices (device_id, user_id, device_name, model, os_version, app_version, udid, last_seen_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)
       ON DUPLICATE KEY UPDATE
         user_id = VALUES(user_id),
         device_name = VALUES(device_name),
         model = VALUES(model),
         os_version = VALUES(os_version),
         app_version = VALUES(app_version),
         udid = IF(VALUES(udid) <> '', VALUES(udid), udid),
         last_seen_at = VALUES(last_seen_at)`,
      [
        deviceId,
        currentUser.id,
        String(body.deviceName || 'iPhone').slice(0, 128),
        String(body.model || 'iPhone').slice(0, 64),
        String(body.osVersion || '').slice(0, 32),
        String(body.appVersion || '').slice(0, 32),
        String(body.udid || '').slice(0, 96),
        now
      ]
    );
    sendJSON(res, 200, { ok: true, deviceId, lastSeenAt: now.toISOString() });
    return;
  }

  // ========= 消息中心 API =========
  if (req.method === 'GET' && pathname === '/api/v1/messages') {
    const rawLimit = Number(urlObj.searchParams.get('limit') || 100);
    const limit = Number.isInteger(rawLimit) && rawLimit > 0 ? Math.min(rawLimit, 200) : 100;
    const [rows] = await pool.query(
      'SELECT * FROM messages WHERE user_id = ? ORDER BY id DESC LIMIT ?',
      [currentUser.id, limit]
    );
    const [unread] = await pool.query(
      'SELECT COUNT(*) AS cnt FROM messages WHERE user_id = ? AND is_read = 0',
      [currentUser.id]
    );
    sendJSON(res, 200, {
      unreadCount: Number(unread[0].cnt || 0),
      messages: rows.map(serializeMessageRow)
    });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/messages/read-all') {
    await pool.query('UPDATE messages SET is_read = 1 WHERE user_id = ? AND is_read = 0', [currentUser.id]);
    sendJSON(res, 200, { ok: true });
    return;
  }

  if (req.method === 'POST' && pathname.startsWith('/api/v1/messages/') && pathname.endsWith('/read')) {
    const id = parsePositiveInt(pathname.slice('/api/v1/messages/'.length, -'/read'.length), '消息 ID');
    await pool.query('UPDATE messages SET is_read = 1 WHERE id = ? AND user_id = ?', [id, currentUser.id]);
    sendJSON(res, 200, { ok: true });
    return;
  }

  // 消息交互式按钮安全代发：POST /api/v1/messages/:id/action
  if (req.method === 'POST' && pathname.startsWith('/api/v1/messages/') && pathname.endsWith('/action')) {
    const id = parsePositiveInt(pathname.slice('/api/v1/messages/'.length, -'/action'.length), '消息 ID');
    const body = await readJSONBody(req);
    const actionIndex = Number(body.actionIndex);
    if (!Number.isInteger(actionIndex) || actionIndex < 0) {
      sendJSON(res, 400, { error: 'actionIndex 必须为非负整数' });
      return;
    }
    const [rows] = await pool.query('SELECT * FROM messages WHERE id = ? AND user_id = ? LIMIT 1', [id, currentUser.id]);
    if (!rows.length) {
      sendJSON(res, 404, { error: '消息不存在' });
      return;
    }
    let extra = null;
    try { extra = rows[0].extra_json ? JSON.parse(rows[0].extra_json) : null; } catch { extra = null; }
    const actions = Array.isArray(extra?.actions) ? extra.actions : [];
    const targetAction = actions[actionIndex];
    if (!targetAction || typeof targetAction !== 'object' || !targetAction.url) {
      sendJSON(res, 404, { error: '该消息不存在对应的可执行操作按钮' });
      return;
    }
    const result = await executeSafeWebhook({
      url: targetAction.url,
      method: targetAction.method || 'POST',
      headers: targetAction.headers || {},
      bodyText: targetAction.body !== undefined ? targetAction.body : '',
      extractPath: targetAction.extractPath || '',
      isAdmin: currentUser.role === 'admin'
    });
    sendJSON(res, 200, {
      ok: result.ok,
      statusCode: result.statusCode,
      summary: result.summary
    });
    return;
  }

  if (req.method === 'DELETE' && pathname === '/api/v1/messages/clear-read') {
    const [info] = await pool.query('DELETE FROM messages WHERE user_id = ? AND is_read = 1', [currentUser.id]);
    sendJSON(res, 200, { ok: true, deleted: info.affectedRows });
    return;
  }

  if (req.method === 'DELETE' && pathname.startsWith('/api/v1/messages/')) {
    const id = parsePositiveInt(pathname.slice('/api/v1/messages/'.length), '消息 ID');
    await pool.query('DELETE FROM messages WHERE id = ? AND user_id = ?', [id, currentUser.id]);
    sendJSON(res, 200, { ok: true });
    return;
  }

  // ========= 应用管理 & 桌面布局云同步 =========
  if (req.method === 'GET' && pathname === '/api/v1/apps') {
    const apps = await visibleAppsForUser(currentUser, base);
    const [evRows] = await pool.query('SELECT COALESCE(MAX(id), 0) AS maxId FROM push_events');
    const [layoutRows] = await pool.query('SELECT layout_json, updated_at FROM desktop_layouts WHERE user_id = ? LIMIT 1', [currentUser.id]);
    let layout = null;
    if (layoutRows.length) {
      try { layout = JSON.parse(layoutRows[0].layout_json); } catch { layout = null; }
    }
    sendJSON(res, 200, { apps, layout, latestEventId: Number(evRows[0].maxId || 0) });
    return;
  }

  if (req.method === 'PUT' && pathname === '/api/v1/desktop/layout') {
    const body = await readJSONBody(req);
    const layoutPayload = {
      orderedIds: Array.isArray(body.orderedIds) ? body.orderedIds : [],
      pinnedIds: Array.isArray(body.pinnedIds) ? body.pinnedIds : [],
      widgets: Array.isArray(body.widgets) ? body.widgets : []
    };
    const now = new Date();
    await pool.query(
      `INSERT INTO desktop_layouts (user_id, layout_json, updated_at) VALUES (?, ?, ?)
       ON DUPLICATE KEY UPDATE layout_json = VALUES(layout_json), updated_at = VALUES(updated_at)`,
      [currentUser.id, JSON.stringify(layoutPayload), now]
    );
    sendJSON(res, 200, { ok: true, layout: layoutPayload, updatedAt: now.toISOString() });
    return;
  }

  if (req.method === 'GET' && pathname === '/api/v1/desktop/layout') {
    const [rows] = await pool.query('SELECT layout_json, updated_at FROM desktop_layouts WHERE user_id = ? LIMIT 1', [currentUser.id]);
    if (!rows.length) { sendJSON(res, 200, { layout: null }); return; }
    sendJSON(res, 200, { layout: JSON.parse(rows[0].layout_json), updatedAt: new Date(rows[0].updated_at).toISOString() });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/apps/sync-upload') {
    const body = await readJSONBody(req);
    const list = Array.isArray(body.apps) ? body.apps : [];
    const isAdmin = currentUser.role === 'admin';
    let count = 0;
    let skipped = 0;
    let syncedFlowsCount = 0;
    let syncedWidgetsCount = 0;
    for (const item of list) {
      const isSduiItem = String(item?.appKind || item?.app_kind || '').toLowerCase() === 'sdui' || Boolean(item?.sduiSchema);
      if ((!item?.entry && !isSduiItem) || String(item.entry || '').startsWith('clouddock-app://') || String(item.id || '').startsWith('sys.')) continue;
      const itemId = String(item.id || '').trim();
      const [existing] = itemId
        ? await pool.query('SELECT scope, owner_user_id FROM apps WHERE id = ? LIMIT 1', [itemId])
        : [[]];
      if (existing.length > 0 && !isAdmin) {
        if (existing[0].scope === 'global' || existing[0].owner_user_id !== currentUser.id) {
          // 跳过他人或全局记录，不覆盖并记录 skipped 计数
          skipped += 1;
          continue;
        }
      }
      const scope = existing.length && existing[0].scope === 'global' && isAdmin ? 'global' : 'user';
      try {
        const savedApp = await upsertAppRecord(item, {
          ownerUserId: currentUser.id,
          scope,
          baseUrl: base,
          defaultPinned: Boolean(item.pinned),
          isAdmin
        });
        count += 1;
        if (item.widget || item.widgets || item.flow || item.flows) {
          const attached = await syncAttachedWidgetsAndFlows(item, {
            ownerUserId: currentUser.id,
            scope,
            isAdmin,
            app: savedApp,
            baseUrl: base,
            createdBy: currentUser.username
          });
          syncedWidgetsCount += attached.savedWidgets.length;
          syncedFlowsCount += attached.savedFlows.length;
        }
      } catch (err) {
        if (err?.statusCode === 403) {
          skipped += 1;
          continue;
        }
        throw err;
      }
    }
    if (body.widgets || body.flows) {
      const topAttached = await syncAttachedWidgetsAndFlows(body, {
        ownerUserId: currentUser.id,
        scope: 'user',
        isAdmin,
        app: null,
        baseUrl: base,
        createdBy: currentUser.username
      });
      syncedWidgetsCount += topAttached.savedWidgets.length;
      syncedFlowsCount += topAttached.savedFlows.length;
    }
    if (body.layout) {
      await pool.query(
        `INSERT INTO desktop_layouts (user_id, layout_json, updated_at) VALUES (?, ?, ?)
         ON DUPLICATE KEY UPDATE layout_json = VALUES(layout_json), updated_at = VALUES(updated_at)`,
        [currentUser.id, JSON.stringify(body.layout), new Date()]
      );
    }
    sendJSON(res, 200, { ok: true, syncedCount: count, skippedCount: skipped, skipped, syncedWidgetsCount, syncedFlowsCount });
    return;
  }

  // 用户态原生微应用（SDUI）创建 / 保存并实时推送
  if (req.method === 'POST' && pathname === '/api/v1/sdui/apps') {
    const body = await readJSONBody(req);
    const isAdmin = currentUser.role === 'admin';
    const wantGlobal = String(body.scope || '').toLowerCase() === 'global';
    const scope = (wantGlobal && isAdmin) ? 'global' : 'user';
    const targetUserId = scope === 'global' ? null : currentUser.id;
    const rawId = String(body.id || '').trim().slice(0, 96);

    const saved = await upsertAppRecord(
      {
        ...body,
        id: rawId || undefined,
        appKind: 'sdui',
        entry: rawId ? `clouddock-sdui://${rawId}` : ''
      },
      {
        ownerUserId: currentUser.id,
        scope,
        baseUrl: base,
        defaultPinned: false,
        isAdmin
      }
    );

    const pushInfo = await recordAndBroadcastPush({
      targetUserId,
      eventType: 'app_upsert',
      refId: saved.id,
      payload: saved,
      message: body.message || `原生微应用「${saved.name}」已保存并热更新`,
      createdBy: currentUser.username
    });
    sendJSON(res, 200, { ok: true, app: saved, onlineDelivered: pushInfo.onlineDelivered });
    return;
  }

  // 推送应用（严格消除越权：非管理员强制 targetUserId = currentUser.id，按 appId 推送校验归属）
  if (req.method === 'POST' && pathname === '/api/v1/push/app') {
    const body = await readJSONBody(req);
    const isAdmin = currentUser.role === 'admin';
    const scope = (isAdmin && !body.targetUserId) ? 'global' : 'user';
    const targetUserId = isAdmin
      ? (scope === 'global' ? null : (body.targetUserId || currentUser.id))
      : currentUser.id;

    let appPayload = null;
    if (body.appId && !body.entry && !body.url) {
      const [rows] = await pool.query('SELECT * FROM apps WHERE id = ? LIMIT 1', [body.appId]);
      if (!rows.length) { sendJSON(res, 404, { error: '要推送的应用不存在' }); return; }
      const orig = rows[0];
      if (!isAdmin && orig.scope !== 'global' && orig.owner_user_id !== currentUser.id) {
        sendJSON(res, 403, { error: '无权推送他人私有应用' });
        return;
      }
      appPayload = serializeAppRow(orig, base);
    } else {
      appPayload = await upsertAppRecord(body, {
        ownerUserId: targetUserId || currentUser.id,
        scope,
        baseUrl: base,
        defaultPinned: false,
        isAdmin
      });
    }

    const pushInfo = await recordAndBroadcastPush({
      targetUserId,
      eventType: 'app_upsert',
      refId: appPayload.id,
      payload: appPayload,
      message: body.message || `已配置应用「${appPayload.name}」`,
      createdBy: currentUser.username
    });
    sendJSON(res, 200, { ok: true, app: appPayload, ...pushInfo });
    return;
  }

  // 合并去重后的唯一 DELETE /api/v1/apps/:id（含完整权限校验与 SSE 下架广播）
  if (req.method === 'DELETE' && pathname.startsWith('/api/v1/apps/')) {
    const appId = safeDecodeURIComponent(pathname.slice('/api/v1/apps/'.length));
    const [rows] = await pool.query('SELECT * FROM apps WHERE id = ? LIMIT 1', [appId]);
    if (!rows.length) { sendJSON(res, 404, { error: '应用不存在' }); return; }
    const row = rows[0];
    if (currentUser.role !== 'admin') {
      if (row.scope === 'global') {
        sendJSON(res, 403, { error: '无权删除全局应用' });
        return;
      }
      if (row.owner_user_id !== currentUser.id) {
        sendJSON(res, 403, { error: '无权删除他人私有应用' });
        return;
      }
    }
    await pool.query('DELETE FROM apps WHERE id = ?', [appId]);
    const pushInfo = await recordAndBroadcastPush({
      targetUserId: row.scope === 'global' ? null : row.owner_user_id,
      eventType: 'app_delete',
      refId: appId,
      payload: { id: appId, name: row.name },
      message: `已远程下架应用「${row.name}」`,
      createdBy: currentUser.username
    });
    sendJSON(res, 200, { ok: true, removedId: appId, push: pushInfo });
    return;
  }

  // ========= 用户级自动登录规则加密云同步（严格归属隔离 + key_version + 安全解密）=========
  if (req.method === 'GET' && pathname === '/api/v1/autologin/rules') {
    const [rows] = await pool.query(
      'SELECT * FROM user_auto_login_rules WHERE user_id = ? ORDER BY updated_at DESC',
      [currentUser.id]
    );
    const rules = rows.map(r => {
      const keyVersion = Number(r.key_version || 1);
      const dec = decryptVaultSecret(currentUser.id, r.id, r.secret_cipher, r.secret_iv, r.secret_tag, keyVersion);
      return {
        id: r.id,
        siteName: r.site_name,
        siteURL: r.site_url,
        username: r.username,
        password: dec.ok ? dec.value : null,
        decryptFailed: !dec.ok,
        keyVersion,
        autoSubmit: Boolean(r.auto_submit),
        requireBiometrics: Boolean(r.require_biometrics),
        isEnabled: Boolean(r.is_enabled),
        userSelector: r.user_selector || '',
        passSelector: r.pass_selector || '',
        submitSelector: r.submit_selector || '',
        updatedAt: r.updated_at ? new Date(r.updated_at).toISOString() : new Date().toISOString()
      };
    });
    sendJSON(res, 200, { rules });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/autologin/rules') {
    const body = await readJSONBody(req);
    const list = Array.isArray(body.rules) ? body.rules : [body];
    const now = new Date();
    let saved = 0;
    for (const item of list) {
      const siteURL = validateUrlProtocol(item?.siteURL || item?.siteUrl || '', { allowEmpty: true, autoHttps: true, fieldName: '站点 URL' });
      const username = String(item?.username || '').trim();
      if (!siteURL || !username) continue;

      let id = String(item.id || '').trim().slice(0, 96)
        || `al_${crypto.createHash('sha1').update(`${currentUser.id}:${siteURL.toLowerCase()}:${username}`).digest('hex').slice(0, 14)}`;

      // 强制检查归属：若 id 与其他用户冲突，隔离为 `${currentUser.id}_${id}`，绝不覆盖他人记录
      const [existing] = await pool.query('SELECT id, user_id FROM user_auto_login_rules WHERE id = ? LIMIT 1', [id]);
      let isOwnUpdate = false;
      if (existing.length > 0) {
        if (existing[0].user_id === currentUser.id) {
          isOwnUpdate = true;
        } else {
          const prefixed = `${currentUser.id}_${id}`.slice(0, 96);
          const [prefixedCheck] = await pool.query('SELECT id, user_id FROM user_auto_login_rules WHERE id = ? LIMIT 1', [prefixed]);
          if (prefixedCheck.length > 0 && prefixedCheck[0].user_id !== currentUser.id) {
            sendJSON(res, 403, { error: '自动登录规则 ID 冲突且归属其他用户' });
            return;
          }
          id = prefixed;
          isOwnUpdate = prefixedCheck.length > 0;
        }
      }

      const siteName = String(item.siteName || siteURL).trim().slice(0, 120);
      const rawPwd = item.password !== undefined && item.password !== null ? String(item.password) : '';
      const hasNewPwd = rawPwd.length > 0;
      const keyVersion = 1;
      const enc = hasNewPwd ? encryptVaultSecret(currentUser.id, id, rawPwd, keyVersion) : null;

      if (isOwnUpdate) {
        await pool.query(
          `UPDATE user_auto_login_rules SET
            site_name = ?, site_url = ?, username = ?,
            secret_cipher = IF(? <> '', ?, secret_cipher),
            secret_iv = IF(? <> '', ?, secret_iv),
            secret_tag = IF(? <> '', ?, secret_tag),
            key_version = IF(? <> '', ?, key_version),
            auto_submit = ?, require_biometrics = ?, is_enabled = ?,
            user_selector = ?, pass_selector = ?, submit_selector = ?, updated_at = ?
           WHERE id = ? AND user_id = ?`,
          [
            siteName, siteURL.slice(0, 1024), username.slice(0, 255),
            enc ? enc.cipher : '', enc ? enc.cipher : '',
            enc ? enc.iv : '', enc ? enc.iv : '',
            enc ? enc.tag : '', enc ? enc.tag : '',
            enc ? enc.cipher : '', keyVersion,
            item.autoSubmit === false ? 0 : 1,
            item.requireBiometrics === true ? 1 : 0,
            item.isEnabled === false ? 0 : 1,
            String(item.userSelector || '').slice(0, 255),
            String(item.passSelector || '').slice(0, 255),
            String(item.submitSelector || '').slice(0, 255),
            now,
            id, currentUser.id
          ]
        );
      } else {
        await pool.query(
          `INSERT INTO user_auto_login_rules (
            id, user_id, site_name, site_url, username, secret_cipher, secret_iv, secret_tag, key_version,
            auto_submit, require_biometrics, is_enabled, user_selector, pass_selector, submit_selector, updated_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
          [
            id, currentUser.id, siteName, siteURL.slice(0, 1024), username.slice(0, 255),
            enc ? enc.cipher : '', enc ? enc.iv : '', enc ? enc.tag : '', keyVersion,
            item.autoSubmit === false ? 0 : 1,
            item.requireBiometrics === true ? 1 : 0,
            item.isEnabled === false ? 0 : 1,
            String(item.userSelector || '').slice(0, 255),
            String(item.passSelector || '').slice(0, 255),
            String(item.submitSelector || '').slice(0, 255),
            now
          ]
        );
      }
      saved += 1;
    }
    sendJSON(res, 200, { ok: true, savedCount: saved });
    return;
  }

  if (req.method === 'DELETE' && pathname.startsWith('/api/v1/autologin/rules/')) {
    const ruleId = safeDecodeURIComponent(pathname.slice('/api/v1/autologin/rules/'.length));
    await pool.query('DELETE FROM user_auto_login_rules WHERE id = ? AND user_id = ?', [ruleId, currentUser.id]);
    sendJSON(res, 200, { ok: true, removedId: ruleId });
    return;
  }

  // ========= 自定义小组件引擎 CRUD（JWT 态）=========
  if (req.method === 'GET' && pathname === '/api/v1/widgets') {
    const [rows] = await pool.query(
      `SELECT * FROM user_widgets
       WHERE scope = 'global' OR user_id = ?
       ORDER BY sort_order ASC, updated_at DESC`,
      [currentUser.id]
    );
    sendJSON(res, 200, { widgets: rows.map(serializeWidgetRow) });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/widgets') {
    const body = await readJSONBody(req);
    const isAdmin = currentUser.role === 'admin';
    const wantGlobal = String(body.scope || '').toLowerCase() === 'global';
    const scope = (wantGlobal && isAdmin) ? 'global' : 'user';
    const widget = await upsertWidgetRecord(body, {
      ownerUserId: currentUser.id,
      scope,
      isAdmin,
      allowIncremental: true
    });
    await recordAndBroadcastPush({
      targetUserId: widget.scope === 'global' ? null : currentUser.id,
      eventType: 'widget_upsert',
      refId: widget.id,
      payload: widget,
      message: `小组件「${widget.title}」已更新`,
      createdBy: currentUser.username
    });
    sendJSON(res, 200, { ok: true, widget });
    return;
  }

  if (req.method === 'PUT' && pathname === '/api/v1/widgets/reorder') {
    const body = await readJSONBody(req);
    const orderedIds = Array.isArray(body.orderedIds) ? body.orderedIds : [];
    const now = new Date();
    for (let idx = 0; idx < orderedIds.length; idx++) {
      const wid = String(orderedIds[idx] || '').trim();
      if (!wid) continue;
      if (currentUser.role === 'admin') {
        await pool.query(
          "UPDATE user_widgets SET sort_order = ?, updated_at = ? WHERE id = ? AND (user_id = ? OR scope = 'global')",
          [idx * 10, now, wid, currentUser.id]
        );
      } else {
        await pool.query(
          "UPDATE user_widgets SET sort_order = ?, updated_at = ? WHERE id = ? AND user_id = ? AND scope = 'user'",
          [idx * 10, now, wid, currentUser.id]
        );
      }
    }
    sendJSON(res, 200, { ok: true });
    return;
  }

  if (req.method === 'DELETE' && pathname.startsWith('/api/v1/widgets/')) {
    const widgetId = safeDecodeURIComponent(pathname.slice('/api/v1/widgets/'.length));
    const [rows] = await pool.query('SELECT * FROM user_widgets WHERE id = ? LIMIT 1', [widgetId]);
    if (!rows.length) { sendJSON(res, 404, { error: '小组件不存在' }); return; }
    const row = rows[0];
    if (currentUser.role !== 'admin' && (row.scope === 'global' || row.user_id !== currentUser.id)) {
      sendJSON(res, 403, { error: '无权删除此小组件' });
      return;
    }
    await pool.query('DELETE FROM user_widgets WHERE id = ?', [row.id]);
    await recordAndBroadcastPush({
      targetUserId: row.scope === 'global' ? null : row.user_id,
      eventType: 'widget_delete',
      refId: row.id,
      payload: { id: row.id, title: row.title },
      message: `已移除小组件「${row.title}」`,
      createdBy: currentUser.username
    });
    sendJSON(res, 200, { ok: true, removedId: row.id });
    return;
  }

  // ========= 按站点 Userscript / 自定义 CSS =========
  if (req.method === 'GET' && pathname === '/api/v1/scripts') {
    const [rows] = await pool.query(
      'SELECT * FROM user_scripts WHERE user_id = ? ORDER BY updated_at DESC',
      [currentUser.id]
    );
    sendJSON(res, 200, { scripts: rows.map(serializeScriptRow) });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/scripts') {
    const body = await readJSONBody(req);
    const name = String(body.name || '').trim().slice(0, 120);
    const matchPattern = String(body.matchPattern || body.match_pattern || '').trim().slice(0, 255);
    if (!name || !matchPattern) {
      sendJSON(res, 400, { error: '脚本名称 (name) 与站点匹配规则 (matchPattern) 不能为空' });
      return;
    }
    const id = String(body.id || '').trim().slice(0, 96) || `scr_${crypto.randomBytes(8).toString('hex')}`;
    const [existing] = await pool.query('SELECT id, user_id FROM user_scripts WHERE id = ? LIMIT 1', [id]);
    if (existing.length > 0 && existing[0].user_id !== currentUser.id) {
      sendJSON(res, 403, { error: '无权覆盖他人的脚本' });
      return;
    }
    const jsCode = String(body.jsCode ?? body.js_code ?? '');
    const cssCode = String(body.cssCode ?? body.css_code ?? '');
    const runAt = body.runAt === 'start' || body.run_at === 'start' ? 'start' : 'end';
    const isEnabled = body.isEnabled === false || body.is_enabled === false ? 0 : 1;
    const now = new Date();

    if (existing.length > 0) {
      await pool.query(
        `UPDATE user_scripts SET name = ?, match_pattern = ?, js_code = ?, css_code = ?, run_at = ?, is_enabled = ?, updated_at = ?
         WHERE id = ? AND user_id = ?`,
        [name, matchPattern, jsCode, cssCode, runAt, isEnabled, now, id, currentUser.id]
      );
    } else {
      await pool.query(
        `INSERT INTO user_scripts (id, user_id, name, match_pattern, js_code, css_code, run_at, is_enabled, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        [id, currentUser.id, name, matchPattern, jsCode, cssCode, runAt, isEnabled, now]
      );
    }
    const [savedRows] = await pool.query('SELECT * FROM user_scripts WHERE id = ? AND user_id = ? LIMIT 1', [id, currentUser.id]);
    const script = serializeScriptRow(savedRows[0]);
    await recordAndBroadcastPush({
      targetUserId: currentUser.id,
      eventType: 'script_upsert',
      refId: script.id,
      payload: script,
      message: `脚本「${script.name}」已同步`,
      createdBy: currentUser.username
    });
    sendJSON(res, 200, { ok: true, script });
    return;
  }

  if (req.method === 'DELETE' && pathname.startsWith('/api/v1/scripts/')) {
    const scriptId = safeDecodeURIComponent(pathname.slice('/api/v1/scripts/'.length));
    const [info] = await pool.query('DELETE FROM user_scripts WHERE id = ? AND user_id = ?', [scriptId, currentUser.id]);
    if (!info.affectedRows) { sendJSON(res, 404, { error: '脚本不存在' }); return; }
    await recordAndBroadcastPush({
      targetUserId: currentUser.id,
      eventType: 'script_delete',
      refId: scriptId,
      payload: { id: scriptId },
      message: '已移除站点脚本',
      createdBy: currentUser.username
    });
    sendJSON(res, 200, { ok: true, removedId: scriptId });
    return;
  }

  // ========= 原生运维 Webhook 快捷动作面板 =========
  if (req.method === 'GET' && pathname === '/api/v1/actions') {
    const [rows] = await pool.query(
      'SELECT * FROM user_actions WHERE user_id = ? ORDER BY sort_order ASC, updated_at DESC',
      [currentUser.id]
    );
    sendJSON(res, 200, { actions: rows.map(serializeActionRow) });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/actions') {
    const body = await readJSONBody(req);
    const name = String(body.name || '').trim().slice(0, 120);
    const url = validateUrlProtocol(body.url || '', { allowEmpty: false, fieldName: 'Webhook URL' });
    const method = String(body.method || 'POST').toUpperCase();
    if (!name) { sendJSON(res, 400, { error: '快捷动作名称 (name) 不能为空' }); return; }
    if (!VALID_HTTP_METHODS.has(method)) { sendJSON(res, 400, { error: `不支持的请求方法：${method}` }); return; }

    const id = String(body.id || '').trim().slice(0, 96) || `act_${crypto.randomBytes(8).toString('hex')}`;
    const [existing] = await pool.query('SELECT * FROM user_actions WHERE id = ? LIMIT 1', [id]);
    if (existing.length > 0 && existing[0].user_id !== currentUser.id) {
      sendJSON(res, 403, { error: '无权覆盖他人的快捷动作' });
      return;
    }

    let headersEnc = existing.length ? (existing[0].headers_enc || '') : '';
    if (body.headers !== undefined) {
      if (body.headers && typeof body.headers === 'object' && Object.keys(body.headers).length > 0) {
        const keys = Object.keys(body.headers).map(k => String(k).trim()).filter(Boolean);
        const enc = encryptVaultSecret(currentUser.id, `action:${id}`, JSON.stringify(body.headers), 1);
        headersEnc = JSON.stringify({ ...enc, keys });
      } else {
        headersEnc = '';
      }
    }

    const subtitle = String(body.subtitle || '').trim().slice(0, 255);
    const icon = String(body.icon || 'bolt.fill').trim().slice(0, 80);
    const accentHex = normalizeHexColor(body.accentHex || body.color || '#0284C7');
    const bodyTemplate = typeof body.bodyTemplate === 'object' && body.bodyTemplate !== null
      ? JSON.stringify(body.bodyTemplate)
      : String(body.bodyTemplate ?? body.body_template ?? '');
    const requireConfirm = body.requireConfirm === false ? 0 : 1;
    const requireBiometrics = body.requireBiometrics === true ? 1 : 0;
    const extractPath = String(body.extractPath || body.extract_path || '').trim().slice(0, 120);
    const sortOrder = Number.isFinite(Number(body.sortOrder)) ? Number(body.sortOrder) : 50;
    const now = new Date();

    if (existing.length > 0) {
      await pool.query(
        `UPDATE user_actions SET
          name = ?, subtitle = ?, icon = ?, accent_hex = ?, method = ?, url = ?,
          headers_enc = ?, body_template = ?, require_confirm = ?, require_biometrics = ?,
          extract_path = ?, sort_order = ?, updated_at = ?
         WHERE id = ? AND user_id = ?`,
        [
          name, subtitle, icon, accentHex, method, url,
          headersEnc, bodyTemplate, requireConfirm, requireBiometrics,
          extractPath, sortOrder, now, id, currentUser.id
        ]
      );
    } else {
      await pool.query(
        `INSERT INTO user_actions (
          id, user_id, name, subtitle, icon, accent_hex, method, url,
          headers_enc, body_template, require_confirm, require_biometrics,
          extract_path, sort_order, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        [
          id, currentUser.id, name, subtitle, icon, accentHex, method, url,
          headersEnc, bodyTemplate, requireConfirm, requireBiometrics,
          extractPath, sortOrder, now
        ]
      );
    }
    const [savedRows] = await pool.query('SELECT * FROM user_actions WHERE id = ? AND user_id = ? LIMIT 1', [id, currentUser.id]);
    sendJSON(res, 200, { ok: true, action: serializeActionRow(savedRows[0]) });
    return;
  }

  if (req.method === 'POST' && pathname.startsWith('/api/v1/actions/') && pathname.endsWith('/run')) {
    const actionId = safeDecodeURIComponent(pathname.slice('/api/v1/actions/'.length, -'/run'.length));
    const [rows] = await pool.query('SELECT * FROM user_actions WHERE id = ? AND user_id = ? LIMIT 1', [actionId, currentUser.id]);
    if (!rows.length) { sendJSON(res, 404, { error: '快捷动作不存在' }); return; }
    const act = rows[0];
    let headersObj = {};
    if (act.headers_enc) {
      try {
        const meta = JSON.parse(act.headers_enc);
        const dec = decryptVaultSecret(currentUser.id, `action:${act.id}`, meta.cipher, meta.iv, meta.tag, meta.keyVersion || 1);
        if (!dec.ok) {
          sendJSON(res, 500, { error: '快捷动作敏感请求头解密失败，请重新保存该动作' });
          return;
        }
        headersObj = JSON.parse(dec.value || '{}');
      } catch {
        sendJSON(res, 500, { error: '快捷动作请求头数据损坏' });
        return;
      }
    }
    const result = await executeSafeWebhook({
      url: act.url,
      method: act.method,
      headers: headersObj,
      bodyText: act.body_template || '',
      extractPath: act.extract_path || '',
      isAdmin: currentUser.role === 'admin'
    });
    sendJSON(res, 200, result);
    return;
  }

  if (req.method === 'DELETE' && pathname.startsWith('/api/v1/actions/')) {
    const actionId = safeDecodeURIComponent(pathname.slice('/api/v1/actions/'.length));
    const [info] = await pool.query('DELETE FROM user_actions WHERE id = ? AND user_id = ?', [actionId, currentUser.id]);
    if (!info.affectedRows) { sendJSON(res, 404, { error: '快捷动作不存在' }); return; }
    sendJSON(res, 200, { ok: true, removedId: actionId });
    return;
  }

  // ========= 跨端云翼剪贴板 / 闪念暂存箱 =========
  if (req.method === 'GET' && pathname === '/api/v1/clips') {
    const [rows] = await pool.query(
      'SELECT * FROM user_clips WHERE user_id = ? ORDER BY is_pinned DESC, updated_at DESC LIMIT 100',
      [currentUser.id]
    );
    sendJSON(res, 200, { clips: rows.map(serializeClipRow) });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/clips') {
    const body = await readJSONBody(req);
    const content = String(body.content || '').trim();
    if (!content) { sendJSON(res, 400, { error: '剪贴板内容 (content) 不能为空' }); return; }
    const id = String(body.id || '').trim().slice(0, 96) || `clip_${crypto.randomBytes(8).toString('hex')}`;
    const [existing] = await pool.query('SELECT id, user_id FROM user_clips WHERE id = ? LIMIT 1', [id]);
    if (existing.length > 0 && existing[0].user_id !== currentUser.id) {
      sendJSON(res, 403, { error: '无权覆盖他人的剪贴板记录' });
      return;
    }
    const kind = VALID_CLIP_KINDS.has(String(body.kind || 'text')) ? String(body.kind || 'text') : 'text';
    const title = String(body.title || content.split('\n')[0]).trim().slice(0, 160);
    const sourceApp = String(body.sourceApp || body.source_app || '').trim().slice(0, 80);
    const isPinned = parseBoolFlag(body.isPinned ?? body.is_pinned, false) ? 1 : 0;
    const now = new Date();

    if (existing.length > 0) {
      await pool.query(
        `UPDATE user_clips SET title = ?, content = ?, kind = ?, source_app = ?, is_pinned = ?, updated_at = ?
         WHERE id = ? AND user_id = ?`,
        [title, content, kind, sourceApp, isPinned, now, id, currentUser.id]
      );
    } else {
      await pool.query(
        `INSERT INTO user_clips (id, user_id, title, content, kind, source_app, is_pinned, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        [id, currentUser.id, title, content, kind, sourceApp, isPinned, now, now]
      );
    }
    const [savedRows] = await pool.query('SELECT * FROM user_clips WHERE id = ? AND user_id = ? LIMIT 1', [id, currentUser.id]);
    const clip = serializeClipRow(savedRows[0]);
    await recordAndBroadcastPush({
      targetUserId: currentUser.id,
      eventType: 'clip_upsert',
      refId: clip.id,
      payload: clip,
      message: `云剪贴板已同步「${clip.title}」`,
      createdBy: currentUser.username
    });
    sendJSON(res, 200, { ok: true, clip });
    return;
  }

  if (req.method === 'DELETE' && pathname.startsWith('/api/v1/clips/')) {
    const clipId = safeDecodeURIComponent(pathname.slice('/api/v1/clips/'.length));
    const [info] = await pool.query('DELETE FROM user_clips WHERE id = ? AND user_id = ?', [clipId, currentUser.id]);
    if (!info.affectedRows) { sendJSON(res, 404, { error: '剪贴板记录不存在' }); return; }
    await recordAndBroadcastPush({
      targetUserId: currentUser.id,
      eventType: 'clip_delete',
      refId: clipId,
      payload: { id: clipId },
      message: '已删除剪贴板条目',
      createdBy: currentUser.username
    });
    sendJSON(res, 200, { ok: true, removedId: clipId });
    return;
  }

  // ========= AI 划词 / 整页速读问答流式代理 =========
  if (req.method === 'POST' && pathname === '/api/v1/ai/chat') {
    const body = await readJSONBody(req, 2 * 1024 * 1024);
    const userMessages = Array.isArray(body.messages) ? body.messages : [];
    const contextText = String(body.contextText || '').trim().slice(0, 60000);
    const mode = String(body.mode || 'qa').trim().toLowerCase();
    const wantStream = body.stream !== false;

    const envBase = String(process.env.AI_API_BASE || '').trim();
    const envKey = String(process.env.AI_API_KEY || '').trim();
    const envModel = String(process.env.AI_MODEL || 'gpt-4o-mini').trim();

    let apiBase = envBase;
    let apiKey = envKey;
    const model = String(body.model || envModel || 'gpt-4o-mini').trim();

    if (!apiBase || !apiKey) {
      const customBase = String(body.customBaseURL || '').trim();
      const customKey = String(body.customApiKey || '').trim();
      if (!customBase || !customKey) {
        sendJSON(res, 503, { error: '服务端未配置 AI_API_BASE / AI_API_KEY，请在服务端环境变量配置或在客户端提供 customBaseURL 与 customApiKey' });
        return;
      }
      await assertSafeExternalUrl(customBase, { requireHttps: false, allowAdminInternal: false, fieldName: 'customBaseURL' });
      apiBase = customBase;
      apiKey = customKey;
    }

    const endpoint = apiBase.replace(/\/+$/, '').endsWith('/chat/completions')
      ? apiBase.replace(/\/+$/, '')
      : `${apiBase.replace(/\/+$/, '')}/chat/completions`;

    const modePromptMap = {
      summarize: '你是云壳内置 AI 速读助手。请使用简洁清晰的中文总结以下页面/选中内容的核心要点与关键数据。',
      translate: '你是云壳内置翻译助手。请将用户提供的内容准确自然地翻译为简体中文（如原文已是中文则翻译为地道英文）。',
      explain: '你是云壳内置专业解读助手。请深入浅出地解释以下专业术语或段落含义。',
      qa: '你是云壳内置 AI 阅读问答助手。请结合提供的页面上下文，使用简洁准确的中文回答用户问题。'
    };

    const finalMessages = [];
    const sysPrompt = modePromptMap[mode] || modePromptMap.qa;
    finalMessages.push({
      role: 'system',
      content: contextText ? `${sysPrompt}\n\n【页面/划词上下文】\n${contextText}` : sysPrompt
    });
    for (const m of userMessages) {
      if (!m || typeof m !== 'object') continue;
      const role = ['system', 'user', 'assistant'].includes(m.role) ? m.role : 'user';
      const content = String(m.content || '').trim();
      if (content) finalMessages.push({ role, content });
    }
    if (finalMessages.length === 1) {
      finalMessages.push({ role: 'user', content: '请为我快速总结上述核心内容。' });
    }

    let upstreamResp;
    try {
      upstreamResp = await fetch(endpoint, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Authorization': `Bearer ${apiKey}`
        },
        body: JSON.stringify({
          model,
          messages: finalMessages,
          stream: wantStream
        }),
        redirect: 'error',
        signal: AbortSignal.timeout(90000)
      });
    } catch (err) {
      sendJSON(res, 502, { error: `AI 上游服务连接失败：${err?.message || '网络异常'}` });
      return;
    }

    if (!upstreamResp.ok) {
      const errText = (await upstreamResp.text().catch(() => '')).slice(0, 400);
      sendJSON(res, upstreamResp.status >= 400 && upstreamResp.status < 600 ? upstreamResp.status : 502, {
        error: `AI 上游返回错误 (${upstreamResp.status})：${errText || '未知错误'}`
      });
      return;
    }

    if (!wantStream) {
      const data = await upstreamResp.json().catch(() => ({}));
      const reply = data?.choices?.[0]?.message?.content || '';
      sendJSON(res, 200, { ok: true, reply, model: data?.model || model });
      return;
    }

    res.writeHead(200, {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'no-cache, no-transform',
      'Connection': 'keep-alive',
      'X-Accel-Buffering': 'no',
      'X-Content-Type-Options': 'nosniff',
      'Access-Control-Allow-Origin': '*'
    });

    const reader = upstreamResp.body?.getReader();
    if (!reader) {
      res.write('data: [DONE]\n\n');
      res.end();
      return;
    }
    const decoder = new TextDecoder('utf-8');
    let buffer = '';
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        const lines = buffer.split('\n');
        buffer = lines.pop() || '';
        for (const rawLine of lines) {
          const line = rawLine.trim();
          if (!line.startsWith('data:')) continue;
          const payloadStr = line.slice(5).trim();
          if (payloadStr === '[DONE]') {
            res.write('data: [DONE]\n\n');
            res.end();
            return;
          }
          try {
            const parsed = JSON.parse(payloadStr);
            const delta = parsed?.choices?.[0]?.delta?.content;
            if (typeof delta === 'string' && delta.length > 0) {
              res.write(`data: ${JSON.stringify({ delta })}\n\n`);
            }
          } catch {
            // ignore non-JSON SSE keepalive
          }
        }
      }
    } catch {
      // client disconnected or upstream aborted
    } finally {
      if (!res.writableEnded) {
        res.write('data: [DONE]\n\n');
        res.end();
      }
    }
    return;
  }

  // ========= 自有平台免密直达协议 CloudDock SSO v1：签发一次性 Ticket =========
  if (req.method === 'POST' && pathname === '/api/v1/sso/ticket') {
    const body = await readJSONBody(req);
    const appId = String(body.appId || '').trim().slice(0, 96);
    if (!appId) {
      sendJSON(res, 400, { error: '缺少 appId 参数' });
      return;
    }
    const [appRows] = await pool.query('SELECT id, scope, owner_user_id FROM apps WHERE id = ? LIMIT 1', [appId]);
    if (appRows.length > 0) {
      const targetApp = appRows[0];
      if (currentUser.role !== 'admin' && targetApp.scope !== 'global' && targetApp.owner_user_id !== currentUser.id) {
        sendJSON(res, 403, { error: '无权为该应用签发免密凭证' });
        return;
      }
    }
    const { ticket, expiresAt } = issueSsoTicket(currentUser, appId);
    sendJSON(res, 200, {
      ok: true,
      ticket,
      expiresAt: new Date(expiresAt).toISOString(),
      headerName: 'X-CloudDock-Ticket',
      queryParam: '_cd_ticket'
    });
    return;
  }

  // ========= 增量推送事件与 SSE 实时通道 =========
  if (req.method === 'GET' && pathname === '/api/v1/push/events') {
    const rawSince = Number(urlObj.searchParams.get('since') || 0);
    const since = Number.isInteger(rawSince) && rawSince >= 0 ? rawSince : 0;
    const [rows] = await pool.query(
      `SELECT * FROM push_events
       WHERE id > ? AND (target_user_id IS NULL OR target_user_id = ?)
       ORDER BY id ASC LIMIT 100`,
      [since, currentUser.id]
    );
    const events = rows.map(r => {
      let payload = {};
      try { payload = JSON.parse(r.payload_json || '{}'); } catch { payload = {}; }
      return {
        eventId: Number(r.id),
        targetUserId: r.target_user_id,
        eventType: r.event_type,
        appId: r.ref_id,
        payload,
        message: r.message,
        createdAt: r.created_at ? new Date(r.created_at).toISOString() : ''
      };
    });
    sendJSON(res, 200, { events });
    return;
  }

  if (req.method === 'GET' && pathname === '/api/v1/stream') {
    const deviceId = String(urlObj.searchParams.get('deviceId') || `web_${crypto.randomBytes(4).toString('hex')}`).slice(0, 96);
    // 先查 maxId 再 writeHead，避免 SQL 异常后已发送响应头
    const [evRows] = await pool.query('SELECT COALESCE(MAX(id), 0) AS maxId FROM push_events');
    const latestEventId = Number(evRows[0].maxId || 0);

    // 限制单用户最多 5 个并发 SSE 连接，超出时剔除最旧连接
    const userClients = Array.from(sseClients)
      .filter(c => c.userId === currentUser.id)
      .sort((a, b) => a.connectedAt - b.connectedAt);
    while (userClients.length >= MAX_SSE_PER_USER) {
      const oldest = userClients.shift();
      if (oldest) oldest.cleanup();
    }

    res.writeHead(200, {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'no-cache, no-transform',
      'Connection': 'keep-alive',
      'X-Accel-Buffering': 'no',
      'X-Content-Type-Options': 'nosniff',
      'Access-Control-Allow-Origin': '*'
    });

    let cleaned = false;
    let heartbeat = null;
    const client = {
      userId: currentUser.id,
      deviceId,
      res,
      connectedAt: Date.now(),
      cleanup() {
        if (cleaned) return;
        cleaned = true;
        if (heartbeat) clearInterval(heartbeat);
        sseClients.delete(client);
        try {
          if (!res.writableEnded) res.end();
        } catch {
          // ignore
        }
      }
    };
    sseClients.add(client);

    res.write(`event: connected\ndata: ${JSON.stringify({ userId: currentUser.id, deviceId, latestEventId })}\n\n`);

    heartbeat = setInterval(() => {
      try {
        res.write(': heartbeat\n\n');
      } catch {
        client.cleanup();
      }
    }, 25000);
    if (typeof heartbeat.unref === 'function') heartbeat.unref();

    req.on('close', () => client.cleanup());
    req.on('error', () => client.cleanup());
    res.on('close', () => client.cleanup());
    res.on('error', () => client.cleanup());
    return;
  }

  // ========= 已签名 IPA 安装包管理（OTA 分发）=========
  if (req.method === 'GET' && pathname === '/api/v1/releases') {
    const [rows] = await pool.query('SELECT * FROM releases ORDER BY id DESC LIMIT 15');
    const anisette = await checkAnisetteHealth();
    sendJSON(res, 200, {
      latestInstallURL: `${base}/install/latest`,
      latestAutoInstallURL: `${base}/install/latest?auto=1`,
      udidPageURL: `${base}/udid`,
      anisetteURL: `${base}/anisette`,
      sidestoreSourceURL: `${base}/sidestore/source.json`,
      sidestoreAddSourceURL: `sidestore://source?url=${encodeURIComponent(`${base}/sidestore/source.json`)}`,
      anisette,
      releases: rows.map(r => buildReleaseLinks(r, base))
    });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/releases/upload') {
    if (currentUser.role !== 'admin') { sendJSON(res, 403, { error: '仅管理员可发布已签名 IPA' }); return; }
    const appName = String(urlObj.searchParams.get('appName') || '云壳').slice(0, 60);
    const bundleId = String(urlObj.searchParams.get('bundleId') || DEFAULT_BUNDLE_ID).replace(/[^0-9A-Za-z._-]/g, '') || DEFAULT_BUNDLE_ID;
    const version = String(urlObj.searchParams.get('version') || '3.0.0').replace(/[^0-9A-Za-z._-]/g, '') || '3.0.0';
    const buildNumber = String(urlObj.searchParams.get('build') || '1').replace(/[^0-9A-Za-z._-]/g, '') || '1';
    const changelog = String(urlObj.searchParams.get('changelog') || '').slice(0, 500);
    const signingNote = String(urlObj.searchParams.get('signingNote') || '').slice(0, 200);
    const pushNow = parseBoolFlag(urlObj.searchParams.get('pushNow'), false);
    const targetUserId = (urlObj.searchParams.get('targetUserId') || '').trim() || null;

    const filename = `CloudDock-${version}-${buildNumber}-${Date.now()}.ipa`;
    const tmpPath = path.join(RELEASES_DIR, `.tmp-${Date.now()}-${crypto.randomBytes(6).toString('hex')}.ipa`);
    const finalPath = path.join(RELEASES_DIR, filename);

    const { sizeBytes, sha256 } = await streamIpaToTempFile(req, tmpPath);
    const now = new Date();
    let insertedId = null;
    try {
      const [ins] = await pool.query(
        `INSERT INTO releases (app_name, bundle_id, version, build_number, filename, size_bytes, sha256, changelog, signing_note, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        [appName, bundleId, version, buildNumber, filename, sizeBytes, sha256, changelog, signingNote, now]
      );
      insertedId = ins.insertId;
      await fs.promises.rename(tmpPath, finalPath);
    } catch (err) {
      await fs.promises.unlink(tmpPath).catch(() => {});
      if (insertedId) {
        await pool.query('DELETE FROM releases WHERE id = ?', [insertedId]).catch(() => {});
      }
      throw err;
    }

    const [rows] = await pool.query('SELECT * FROM releases WHERE id = ? LIMIT 1', [insertedId]);
    const releaseInfo = buildReleaseLinks(rows[0], base);

    let pushInfo = null;
    if (pushNow) {
      pushInfo = await recordAndBroadcastPush({
        targetUserId,
        eventType: 'ipa_install',
        refId: `release.${releaseInfo.id}`,
        payload: releaseInfo,
        message: `新安装包 ${releaseInfo.appName} v${releaseInfo.version} 已签好，轻点即可自动安装`,
        createdBy: currentUser.username,
        barkJumpUrl: releaseInfo.autoInstallPageURL
      });
    }
    sendJSON(res, 201, { ok: true, release: releaseInfo, push: pushInfo });
    return;
  }

  if (req.method === 'POST' && pathname.startsWith('/api/v1/releases/') && pathname.endsWith('/push')) {
    if (currentUser.role !== 'admin') { sendJSON(res, 403, { error: '仅管理员可推送安装包' }); return; }
    const idToken = pathname.slice('/api/v1/releases/'.length, -'/push'.length);
    const relRow = await resolveReleaseByParam(idToken);
    if (!relRow) { sendJSON(res, 404, { error: '未找到指定安装包版本' }); return; }
    const body = await readJSONBody(req).catch(() => ({}));
    const targetUserId = body.targetUserId || null;
    const releaseInfo = buildReleaseLinks(relRow, base);
    const pushInfo = await recordAndBroadcastPush({
      targetUserId,
      eventType: 'ipa_install',
      refId: `release.${releaseInfo.id}`,
      payload: releaseInfo,
      message: body.message || `收到已签名安装包 ${releaseInfo.appName} v${releaseInfo.version}，点击立即安装`,
      createdBy: currentUser.username,
      barkJumpUrl: releaseInfo.autoInstallPageURL
    });
    sendJSON(res, 200, { ok: true, release: releaseInfo, ...pushInfo });
    return;
  }

  if (await handleV3Routes({
    req, res, pool, urlObj, pathname, base, currentUser,
    STORE_ZIPS_DIR, MAX_STORE_ZIP_BYTES, VALID_PACKAGE_KINDS, VALID_STORE_VISIBILITIES,
    serializeStorePackageRow,
    flowEngine, readJSONBody, sendJSON, recordAndBroadcastPush,
    streamZipToTempFile, resolveScopedInstallId, upsertAppRecord,
    upsertWidgetRecord, upsertScriptRecord
  })) {
    return;
  }

  sendJSON(res, 404, { error: `未知接口: ${req.method} ${pathname}` });
}

async function pruneOldPushEvents() {
  try {
    const pool = getPool();
    const [info] = await pool.query('DELETE FROM push_events WHERE created_at < DATE_SUB(NOW(), INTERVAL 30 DAY)');
    if (info.affectedRows > 0) {
      console.log(`[CloudDockServer] 已清理 30 天前推送事件 ${info.affectedRows} 条`);
    }
  } catch (err) {
    console.error('[CloudDockServer] 清理 push_events 失败:', err?.message || err);
  }
}

async function bootstrap() {
  await initDatabase();

  // 启动 CloudFlow 7×24 Cron 定时调度器
  flowEngine.startCronScheduler();

  // 每小时清理一次 30 天前 push_events 记录
  pruneOldPushEvents();
  pushEventPruneTimer = setInterval(pruneOldPushEvents, 60 * 60 * 1000);
  if (typeof pushEventPruneTimer.unref === 'function') pushEventPruneTimer.unref();

  const server = http.createServer((req, res) => {
    handleRequest(req, res).catch(err => {
      const status = Number(err?.statusCode) || 500;
      if (status >= 500) {
        console.error('[CloudDockServer] error:', err);
      }
      if (!res.headersSent) {
        sendJSON(res, status, { error: err?.message || '服务器内部错误' });
      } else if (!res.writableEnded) {
        res.end();
      }
    });
  });

  server.listen(PORT, '0.0.0.0', () => {
    console.log(`[CloudDockServer v3.0] listening on http://0.0.0.0:${PORT} (MySQL=${process.env.MYSQL_HOST || '127.0.0.1'}/${process.env.MYSQL_DATABASE || 'clouddock'})`);
  });

  // 优雅退出（SIGTERM / SIGINT）
  let shuttingDown = false;
  const gracefulShutdown = async signal => {
    if (shuttingDown) return;
    shuttingDown = true;
    console.log(`[CloudDockServer] 收到 ${signal}，正在优雅退出...`);
    flowEngine.stopCronScheduler();
    clearInterval(bgCleanupTimer);
    if (pushEventPruneTimer) clearInterval(pushEventPruneTimer);
    clearAuthTimers();
    for (const client of Array.from(sseClients)) {
      client.cleanup();
    }
    const forceTimer = setTimeout(() => {
      console.error('[CloudDockServer] 优雅退出超时，强制结束进程');
      process.exit(1);
    }, 10000);
    if (typeof forceTimer.unref === 'function') forceTimer.unref();

    server.close(async () => {
      try {
        await closeDatabase();
      } catch (err) {
        console.error('[CloudDockServer] 关闭数据库连接池失败:', err?.message || err);
      }
      clearTimeout(forceTimer);
      process.exit(0);
    });
  };

  process.on('SIGTERM', () => gracefulShutdown('SIGTERM'));
  process.on('SIGINT', () => gracefulShutdown('SIGINT'));
}

bootstrap().catch(err => {
  console.error('[CloudDockServer] 致命启动错误:', err);
  process.exit(1);
});
