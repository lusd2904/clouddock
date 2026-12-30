import http from 'node:http';
import https from 'node:https';
import fs from 'node:fs';
import path from 'node:path';
import net from 'node:net';
import dns from 'node:dns';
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
import { buildAiMarkdownDocs, buildOpenApiSpec } from './docs.mjs';
import { createFlowEngine } from './flows.mjs';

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
const INTERNAL_WEBHOOK_ALLOWLIST = new Set(
  String(process.env.INTERNAL_WEBHOOK_ALLOWLIST || '')
    .split(',')
    .map(s => s.trim().toLowerCase())
    .filter(Boolean)
);
const BARK_ALLOW_HOSTS = new Set(
  String(process.env.BARK_ALLOW_HOSTS || '')
    .split(',')
    .map(s => s.trim().toLowerCase())
    .filter(Boolean)
);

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
const VALID_HTTP_METHODS = new Set(['GET', 'POST', 'PUT', 'PATCH', 'DELETE']);

fs.mkdirSync(RELEASES_DIR, { recursive: true });
fs.mkdirSync(STORE_ZIPS_DIR, { recursive: true });

// 实时 SSE 客户端连接池：{ userId, deviceId, res, connectedAt, cleanup }
const sseClients = new Set();

// 一次性 SSO Ticket 缓存（30 秒 TTL，消费即焚）
const SSO_TICKET_TTL_MS = 30 * 1000;
const MAX_SSO_TICKETS = 10000;
const ssoTickets = new Map();

// 轻量级滑动窗口限流器
class SlidingWindowLimiter {
  constructor(maxRequests, windowMs, maxKeys = 20000) {
    this.maxRequests = maxRequests;
    this.windowMs = windowMs;
    this.maxKeys = maxKeys;
    this.buckets = new Map();
  }

  check(key) {
    const now = Date.now();
    const cutoff = now - this.windowMs;
    if (this.buckets.size >= this.maxKeys) {
      this.prune(now);
    }
    let arr = this.buckets.get(key);
    if (!arr) {
      arr = [];
      this.buckets.set(key, arr);
    }
    while (arr.length > 0 && arr[0] <= cutoff) {
      arr.shift();
    }
    if (arr.length >= this.maxRequests) {
      const retryAfterSec = Math.max(1, Math.ceil((arr[0] + this.windowMs - now) / 1000));
      return { allowed: false, retryAfterSec };
    }
    arr.push(now);
    return { allowed: true, retryAfterSec: 0 };
  }

  prune(now = Date.now()) {
    const cutoff = now - this.windowMs;
    for (const [k, arr] of this.buckets.entries()) {
      while (arr.length > 0 && arr[0] <= cutoff) arr.shift();
      if (arr.length === 0) this.buckets.delete(k);
    }
    if (this.buckets.size > this.maxKeys) {
      const excess = this.buckets.size - this.maxKeys;
      let removed = 0;
      for (const k of this.buckets.keys()) {
        this.buckets.delete(k);
        removed += 1;
        if (removed >= excess) break;
      }
    }
  }
}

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

function getClientIp(req) {
  const xff = req.headers['x-forwarded-for'];
  if (typeof xff === 'string' && xff.trim()) {
    return xff.split(',')[0].trim();
  }
  return req.socket?.remoteAddress || 'unknown';
}

function enforceRateLimit(limiter, req, res, bucketPrefix) {
  const ip = getClientIp(req);
  const check = limiter.check(`${bucketPrefix}:${ip}`);
  if (!check.allowed) {
    sendJSON(res, 429, { error: '请求过于频繁，请稍后重试', retryAfter: check.retryAfterSec }, {
      'Retry-After': String(check.retryAfterSec)
    });
    return false;
  }
  return true;
}

function resolvePublicBase(req) {
  if (PUBLIC_BASE_URL) return PUBLIC_BASE_URL;
  const proto = (req.headers['x-forwarded-proto'] || 'http').toString().split(',')[0].trim();
  const host = (req.headers['x-forwarded-host'] || req.headers.host || `127.0.0.1:${PORT}`).toString().split(',')[0].trim();
  return `${proto}://${host}`;
}

function escapeXml(str) {
  return String(str || '')
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&apos;');
}

function escapeHtml(str) {
  return String(str || '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function safeDecodeURIComponent(str) {
  try {
    return decodeURIComponent(String(str || ''));
  } catch {
    throw createHttpError(400, 'URL 路径参数编码无效');
  }
}

function parsePositiveInt(val, fieldName = 'ID') {
  const str = String(val ?? '').trim();
  if (!/^\d+$/.test(str)) {
    throw createHttpError(400, `${fieldName} 必须为正整数`);
  }
  const num = Number(str);
  if (!Number.isSafeInteger(num) || num <= 0) {
    throw createHttpError(400, `${fieldName} 必须为有效的正整数`);
  }
  return num;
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

function validateUrlProtocol(raw, { allowCloudDock = false, allowSdui = false, allowEmpty = true, autoHttps = false, fieldName = 'URL' } = {}) {
  let trimmed = String(raw || '').trim();
  if (!trimmed) {
    if (allowEmpty) return '';
    throw createHttpError(400, `${fieldName} 不能为空`);
  }
  if (autoHttps && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(trimmed)) {
    trimmed = `https://${trimmed}`;
  }
  let parsed;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw createHttpError(400, `${fieldName} 格式无效`);
  }
  const proto = parsed.protocol.toLowerCase();
  if (proto === 'http:' || proto === 'https:') {
    return trimmed;
  }
  if (allowCloudDock && proto === 'clouddock:') {
    return trimmed;
  }
  if (allowSdui && proto === 'clouddock-sdui:') {
    return trimmed;
  }
  const allowedDesc = ['http', 'https', ...(allowCloudDock ? ['clouddock'] : []), ...(allowSdui ? ['clouddock-sdui'] : [])].join(' / ');
  throw createHttpError(400, `${fieldName} 仅允许 ${allowedDesc} 协议`);
}

function normalizeEntryURL(raw, { allowSdui = false } = {}) {
  return validateUrlProtocol(raw, { allowSdui, allowEmpty: true, autoHttps: true, fieldName: '应用地址' });
}

function normalizePermissionsList(raw) {
  if (raw === undefined || raw === null) return null;
  if (!Array.isArray(raw)) {
    throw createHttpError(400, 'permissions 必须为字符串数组');
  }
  const dedup = new Set();
  for (const item of raw) {
    const clean = String(item || '').trim().slice(0, 64);
    if (clean) dedup.add(clean);
    if (dedup.size >= 30) break;
  }
  return Array.from(dedup);
}

function normalizeSduiSchemaJson(raw) {
  if (raw === undefined) return undefined;
  if (raw === null) return null;
  let obj = raw;
  if (typeof raw === 'string') {
    const trimmed = raw.trim();
    if (!trimmed) return null;
    try { obj = JSON.parse(trimmed); } catch {
      throw createHttpError(400, 'sduiSchema JSON 字符串解析失败');
    }
  }
  if (!obj || typeof obj !== 'object' || Array.isArray(obj)) {
    throw createHttpError(400, 'sduiSchema 必须为 JSON 对象');
  }
  const serialized = JSON.stringify(obj);
  if (Buffer.byteLength(serialized, 'utf8') > 512 * 1024) {
    throw createHttpError(400, 'sduiSchema 超过 512KB 上限');
  }
  return serialized;
}

function normalizeHexColor(raw) {
  const val = String(raw || '').trim();
  if (!val) return '#0284C7';
  const normalized = val.startsWith('#') ? val : `#${val}`;
  if (!/^#[0-9a-fA-F]{3,8}$/.test(normalized)) return '#0284C7';
  return normalized;
}

function parseBoolFlag(val, defaultVal = false) {
  if (val === undefined || val === null || val === '') return defaultVal;
  if (typeof val === 'boolean') return val;
  const s = String(val).trim().toLowerCase();
  return s === '1' || s === 'true' || s === 'yes' || s === 'on';
}

// ========= SSRF 校验（IPv4/IPv6 内网、回环、链路本地、保留段全面拦截）=========
function isPrivateIPv4(ip) {
  const parts = ip.split('.').map(Number);
  if (parts.length !== 4 || parts.some(n => !Number.isInteger(n) || n < 0 || n > 255)) return true;
  const [a, b] = parts;
  if (a === 0) return true;                            // 0.0.0.0/8
  if (a === 10) return true;                           // 10.0.0.0/8
  if (a === 100 && b >= 64 && b <= 127) return true;   // 100.64.0.0/10 (CGNAT)
  if (a === 127) return true;                          // 127.0.0.0/8 (loopback)
  if (a === 169 && b === 254) return true;             // 169.254.0.0/16 (link-local / cloud metadata)
  if (a === 172 && b >= 16 && b <= 31) return true;    // 172.16.0.0/12
  if (a === 192 && b === 168) return true;             // 192.168.0.0/16
  if (a === 192 && b === 0 && parts[2] === 0) return true;
  if (a === 192 && b === 0 && parts[2] === 2) return true;
  if (a === 198 && (b === 18 || b === 19)) return true;
  if (a >= 224) return true;                           // multicast & reserved
  return false;
}

function isPrivateIPv6(ip) {
  const lower = ip.toLowerCase().split('%')[0];
  if (lower === '::' || lower === '::1') return true;
  if (lower.startsWith('::ffff:')) {
    const mapped = lower.slice('::ffff:'.length);
    if (net.isIPv4(mapped)) return isPrivateIPv4(mapped);
    const hexParts = mapped.split(':');
    if (hexParts.length === 2) {
      const hi = parseInt(hexParts[0], 16);
      const lo = parseInt(hexParts[1], 16);
      if (!Number.isNaN(hi) && !Number.isNaN(lo)) {
        const ipv4 = `${(hi >> 8) & 255}.${hi & 255}.${(lo >> 8) & 255}.${lo & 255}`;
        return isPrivateIPv4(ipv4);
      }
    }
    return true;
  }
  const firstHex = lower.split(':')[0] || '0';
  const firstWord = parseInt(firstHex, 16);
  if (Number.isNaN(firstWord)) return true;
  if ((firstWord & 0xfe00) === 0xfc00) return true; // fc00::/7 (ULA)
  if ((firstWord & 0xffc0) === 0xfe80) return true; // fe80::/10 (link-local)
  if ((firstWord & 0xff00) === 0xff00) return true; // ff00::/8 (multicast)
  return false;
}

function isPrivateIP(ip) {
  const v = net.isIP(ip);
  if (v === 4) return isPrivateIPv4(ip);
  if (v === 6) return isPrivateIPv6(ip);
  return true;
}

async function assertSafeExternalUrl(rawUrl, { requireHttps = false, allowAdminInternal = false, allowBarkHosts = false, fieldName = '目标 URL' } = {}) {
  const cleaned = validateUrlProtocol(rawUrl, { allowEmpty: false, fieldName });
  const parsed = new URL(cleaned);
  const hostname = parsed.hostname.replace(/^\[|\]$/g, '').toLowerCase();
  if (!hostname) {
    throw createHttpError(400, `${fieldName} 缺少有效主机名`);
  }

  const inBarkAllow = allowBarkHosts && BARK_ALLOW_HOSTS.has(hostname);
  const inInternalAllow = allowAdminInternal && INTERNAL_WEBHOOK_ALLOWLIST.has(hostname);

  if (requireHttps && parsed.protocol !== 'https:' && !inBarkAllow && !inInternalAllow) {
    throw createHttpError(400, `${fieldName} 仅允许使用 HTTPS 协议`);
  }

  if (inInternalAllow || inBarkAllow) {
    return parsed;
  }

  if (hostname === 'localhost' || hostname.endsWith('.localhost') || hostname.endsWith('.local') || hostname.endsWith('.internal')) {
    throw createHttpError(400, `${fieldName} 禁止指向本机或内网域名`);
  }

  if (net.isIP(hostname)) {
    if (isPrivateIP(hostname)) {
      throw createHttpError(400, `${fieldName} 禁止指向内网或回环 IP 地址`);
    }
    return parsed;
  }

  let addresses;
  try {
    addresses = await dns.promises.lookup(hostname, { all: true, verbatim: true });
  } catch {
    throw createHttpError(400, `${fieldName} 域名解析失败`);
  }
  if (!addresses || addresses.length === 0) {
    throw createHttpError(400, `${fieldName} 域名未解析到有效地址`);
  }
  for (const entry of addresses) {
    if (isPrivateIP(entry.address)) {
      throw createHttpError(400, `${fieldName} 解析到内网或受限地址，已拒绝访问`);
    }
  }
  return parsed;
}

/**
 * 解析并校验自定义图标 Base64（强制校验 PNG / JPEG / WebP 魔数与像素尺寸）：
 * 规范：1:1 正方形，宽高 180~1024 px（推荐 512×512），文件大小 ≤ 512KB
 */
function parseJpegDimensions(buf) {
  let offset = 2; // skip FF D8
  while (offset + 4 <= buf.length) {
    if (buf[offset] !== 0xff) {
      offset += 1;
      continue;
    }
    while (offset < buf.length && buf[offset] === 0xff) offset += 1;
    if (offset >= buf.length) break;
    const marker = buf[offset];
    offset += 1;
    // Standalone markers
    if (marker === 0xd8 || marker === 0xd9 || marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) {
      continue;
    }
    if (offset + 2 > buf.length) break;
    const segLen = buf.readUInt16BE(offset);
    if (segLen < 2 || offset + segLen > buf.length) break;
    // SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15
    const isSOF = (marker >= 0xc0 && marker <= 0xcf) && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc;
    if (isSOF && segLen >= 7) {
      const height = buf.readUInt16BE(offset + 3);
      const width = buf.readUInt16BE(offset + 5);
      return { width, height };
    }
    offset += segLen;
  }
  return { width: 0, height: 0 };
}

function parseWebpDimensions(buf) {
  if (buf.length < 30) return { width: 0, height: 0 };
  const chunkType = buf.toString('ascii', 12, 16);
  if (chunkType === 'VP8X' && buf.length >= 30) {
    return {
      width: 1 + buf.readUIntLE(24, 3),
      height: 1 + buf.readUIntLE(27, 3)
    };
  }
  if (chunkType === 'VP8 ' && buf.length >= 30) {
    // VP8 keyframe starts at byte 20; signature 9d 01 2a at 23..26
    if (buf[23] === 0x9d && buf[24] === 0x01 && buf[25] === 0x2a) {
      const width = buf.readUInt16LE(26) & 0x3fff;
      const height = buf.readUInt16LE(28) & 0x3fff;
      return { width, height };
    }
  }
  if (chunkType === 'VP8L' && buf.length >= 25) {
    if (buf[20] === 0x2f) {
      const bits = buf.readUInt32LE(21);
      const width = (bits & 0x3fff) + 1;
      const height = ((bits >> 14) & 0x3fff) + 1;
      return { width, height };
    }
  }
  return { width: 0, height: 0 };
}

function validateAndNormalizeIconBase64(input) {
  const raw = String(input || '').trim();
  if (!raw) return null;
  let b64 = raw;
  const match = raw.match(/^data:(image\/(?:png|jpeg|jpg|webp));base64,(.+)$/i);
  if (match) {
    b64 = match[2];
  }
  const buf = Buffer.from(b64, 'base64');
  if (buf.length < 32) {
    throw createHttpError(400, '自定义图标内容无效');
  }
  if (buf.length > 512 * 1024) {
    throw createHttpError(400, '自定义图标超过 512KB 上限，请压缩为 512×512 PNG/WebP 后重试');
  }

  let mime = '';
  let width = 0;
  let height = 0;

  // 严格检验 PNG / WebP / JPEG 魔数
  if (
    buf.length >= 24 &&
    buf[0] === 0x89 && buf[1] === 0x50 && buf[2] === 0x4e && buf[3] === 0x47 &&
    buf[4] === 0x0d && buf[5] === 0x0a && buf[6] === 0x1a && buf[7] === 0x0a
  ) {
    mime = 'image/png';
    width = buf.readUInt32BE(16);
    height = buf.readUInt32BE(20);
  } else if (
    buf.length >= 30 &&
    buf.toString('ascii', 0, 4) === 'RIFF' &&
    buf.toString('ascii', 8, 12) === 'WEBP'
  ) {
    mime = 'image/webp';
    ({ width, height } = parseWebpDimensions(buf));
  } else if (buf.length >= 4 && buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) {
    mime = 'image/jpeg';
    ({ width, height } = parseJpegDimensions(buf));
  } else {
    throw createHttpError(400, '自定义图标格式非法：仅允许真实的 PNG、JPEG 或 WebP 图片');
  }

  if (width <= 0 || height <= 0) {
    throw createHttpError(400, '无法解析自定义图标尺寸，请重新导出为标准 512×512 PNG/JPEG/WebP');
  }
  if (width < 180 || height < 180 || width > 1024 || height > 1024) {
    throw createHttpError(400, `自定义图标尺寸为 ${width}×${height}px，不符合规范（要求 180×180 至 1024×1024 px，推荐 512×512 px）`);
  }
  if (Math.abs(width - height) > 8) {
    throw createHttpError(400, `自定义图标比例为 ${width}×${height}px，要求为 1:1 正方形（推荐 512×512 px）`);
  }

  return `data:${mime};base64,${buf.toString('base64')}`;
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

// ========= 凭据库 AES-256-GCM 加密（支持独立 VAULT_MASTER_KEY 与平滑过渡）=========
function deriveVaultKey(userId, version = 1, useLegacyJwt = false) {
  let master;
  if (version === 1) {
    master = useLegacyJwt
      ? (process.env.JWT_SECRET || 'clouddock-vault-fallback-key')
      : (process.env.VAULT_MASTER_KEY || process.env.JWT_SECRET || 'clouddock-vault-fallback-key');
  } else {
    master = process.env.VAULT_MASTER_KEY || process.env.JWT_SECRET || 'clouddock-vault-fallback-key';
  }
  return crypto.createHash('sha256').update(`clouddock-vault-v${version}:${master}:${userId}`, 'utf8').digest();
}

function encryptVaultSecret(userId, ruleId, plain, keyVersion = 1) {
  const text = String(plain || '');
  if (!text) return { cipher: '', iv: '', tag: '', keyVersion };
  const key = deriveVaultKey(userId, keyVersion, false);
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  cipher.setAAD(Buffer.from(`${userId}:${ruleId}`, 'utf8'));
  const enc = Buffer.concat([cipher.update(text, 'utf8'), cipher.final()]);
  return {
    cipher: enc.toString('hex'),
    iv: iv.toString('hex'),
    tag: cipher.getAuthTag().toString('hex'),
    keyVersion
  };
}

function decryptVaultSecretWithKey(userId, ruleId, cipherHex, ivHex, tagHex, key) {
  const decipher = crypto.createDecipheriv('aes-256-gcm', key, Buffer.from(ivHex, 'hex'));
  decipher.setAAD(Buffer.from(`${userId}:${ruleId}`, 'utf8'));
  decipher.setAuthTag(Buffer.from(tagHex, 'hex'));
  const dec = Buffer.concat([decipher.update(Buffer.from(cipherHex, 'hex')), decipher.final()]);
  return dec.toString('utf8');
}

function decryptVaultSecret(userId, ruleId, cipherHex, ivHex, tagHex, keyVersion = 1) {
  if (!cipherHex && !ivHex && !tagHex) {
    return { ok: true, value: '' };
  }
  if (!cipherHex || !ivHex || !tagHex) {
    return { ok: false, value: '' };
  }
  try {
    const key = deriveVaultKey(userId, keyVersion, false);
    const val = decryptVaultSecretWithKey(userId, ruleId, cipherHex, ivHex, tagHex, key);
    return { ok: true, value: val };
  } catch {
    // 兼容平滑过渡：若近期新增了 VAULT_MASTER_KEY，v1 旧密文可尝试使用原 JWT_SECRET 解密
    if (keyVersion === 1 && process.env.VAULT_MASTER_KEY && process.env.JWT_SECRET && process.env.VAULT_MASTER_KEY !== process.env.JWT_SECRET) {
      try {
        const legacyKey = deriveVaultKey(userId, 1, true);
        const val = decryptVaultSecretWithKey(userId, ruleId, cipherHex, ivHex, tagHex, legacyKey);
        return { ok: true, value: val };
      } catch {
        return { ok: false, value: '' };
      }
    }
    return { ok: false, value: '' };
  }
}

// ========= Webhook 执行与安全点路径提取 =========
function extractJsonPath(data, dotPath) {
  const clean = String(dotPath || '').trim();
  if (!clean || data === null || data === undefined) return undefined;
  const segments = clean.split('.').filter(Boolean);
  let cur = data;
  for (const seg of segments) {
    if (seg === '__proto__' || seg === 'constructor' || seg === 'prototype') return undefined;
    if (cur === null || cur === undefined || typeof cur !== 'object') return undefined;
    if (!Object.prototype.hasOwnProperty.call(cur, seg)) return undefined;
    cur = cur[seg];
  }
  return cur;
}

async function executeSafeWebhook({ url, method = 'POST', headers = {}, bodyText = '', extractPath = '', isAdmin = false }) {
  const upperMethod = String(method || 'POST').toUpperCase();
  if (!VALID_HTTP_METHODS.has(upperMethod)) {
    throw createHttpError(400, `不支持的 HTTP 方法：${upperMethod}`);
  }
  await assertSafeExternalUrl(url, {
    requireHttps: false,
    allowAdminInternal: isAdmin,
    fieldName: 'Webhook URL'
  });

  const cleanHeaders = {};
  if (headers && typeof headers === 'object') {
    for (const [k, v] of Object.entries(headers)) {
      const key = String(k || '').trim();
      if (!key || /^host$|^content-length$/i.test(key)) continue;
      cleanHeaders[key] = String(v ?? '');
    }
  }
  const fetchOpts = {
    method: upperMethod,
    headers: cleanHeaders,
    redirect: 'error',
    signal: AbortSignal.timeout(15000)
  };
  if (upperMethod !== 'GET' && upperMethod !== 'HEAD' && bodyText !== undefined && bodyText !== null && bodyText !== '') {
    if (typeof bodyText === 'object') {
      if (!Object.keys(cleanHeaders).some(k => k.toLowerCase() === 'content-type')) {
        cleanHeaders['Content-Type'] = 'application/json';
      }
      fetchOpts.body = JSON.stringify(bodyText);
    } else {
      fetchOpts.body = String(bodyText);
    }
  }

  let resp;
  try {
    resp = await fetch(url, fetchOpts);
  } catch (err) {
    throw createHttpError(502, `Webhook 请求失败：${err?.message || '网络异常或超时'}`);
  }

  const buf = Buffer.from(await resp.arrayBuffer());
  const rawBody = buf.subarray(0, 4096).toString('utf8');
  let summary = rawBody.trim().slice(0, 240);
  if (extractPath) {
    try {
      const parsed = JSON.parse(rawBody);
      const extracted = extractJsonPath(parsed, extractPath);
      if (extracted !== undefined) {
        summary = typeof extracted === 'string' ? extracted : JSON.stringify(extracted);
      }
    } catch {
      // ignore non-JSON
    }
  }
  if (!summary) {
    summary = `HTTP ${resp.status}`;
  }
  return {
    ok: resp.ok,
    statusCode: resp.status,
    summary: String(summary).slice(0, 500),
    rawBody
  };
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

  // 0. 内置自建 Anisette v3 反代
  if (pathname === '/anisette' || pathname.startsWith('/anisette/')) {
    const subPath = pathname.slice('/anisette'.length) || '/';
    proxyAnisette(req, res, subPath);
    return;
  }

  // 0.4 SideStore 官方 WireGuard 本地回环配置文件
  if (req.method === 'GET' && pathname === '/sidestore/SideStore.conf') {
    const confPath = path.join(__dirname, 'public', 'SideStore.conf');
    if (!fs.existsSync(confPath)) { res.writeHead(404).end(); return; }
    const content = fs.readFileSync(confPath);
    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'Content-Length': content.length,
      'X-Content-Type-Options': 'nosniff',
      'Content-Disposition': 'attachment; filename="SideStore.conf"'
    });
    res.end(content);
    return;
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
    return;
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
    return;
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
    return;
  }

  // 1.5 公开最新安装包元数据接口（免登录供 App 检查更新）
  if (req.method === 'GET' && pathname === '/api/public/latest-release') {
    const rel = await resolveReleaseByParam('latest');
    sendJSON(res, 200, {
      release: rel ? buildReleaseLinks(rel, base) : null,
      udidPageURL: `${base}/udid`
    });
    return;
  }

  // 2. 开放平台接口规范文档（AI 直读纯 Markdown /docs/api.md & /llms.txt + 网页版 /docs + JSON 版 /api/v1/open/spec）
  if (req.method === 'GET' && pathname === '/api/v1/open/spec') {
    sendJSON(res, 200, buildOpenApiSpec(base));
    return;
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
    return;
  }

  if (req.method === 'GET' && (pathname === '/docs' || pathname === '/docs/')) {
    const html = fs.readFileSync(path.join(__dirname, 'public', 'docs.html'), 'utf8')
      .split('{{BASE_URL}}').join(escapeHtml(base));
    sendHtml(res, 200, html, { 'Cache-Control': 'no-cache' });
    return;
  }

  // 3. 公开自定义应用图标读取 (/api/public/app-icon/:id)
  if (req.method === 'GET' && pathname.startsWith('/api/public/app-icon/')) {
    const appId = safeDecodeURIComponent(pathname.slice('/api/public/app-icon/'.length));
    const [rows] = await pool.query('SELECT icon_data FROM apps WHERE id = ? LIMIT 1', [appId]);
    if (!rows.length || !rows[0].icon_data) {
      res.writeHead(404).end();
      return;
    }
    const m = String(rows[0].icon_data).match(/^data:(image\/(?:png|jpeg|webp));base64,(.+)$/);
    if (!m) { res.writeHead(404).end(); return; }
    const bin = Buffer.from(m[2], 'base64');
    res.writeHead(200, {
      'Content-Type': m[1],
      'Content-Length': bin.length,
      'X-Content-Type-Options': 'nosniff',
      'Cache-Control': 'public, max-age=86400'
    });
    res.end(bin);
    return;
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
    return;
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
    return;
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
    return;
  }

  // 5. iOS OTA 无线安装 manifest.plist & 手机自动安装页
  if (req.method === 'GET' && pathname.startsWith('/ota/manifest/') && pathname.endsWith('.plist')) {
    const idToken = pathname.slice('/ota/manifest/'.length, -'.plist'.length);
    const rel = await resolveReleaseByParam(idToken);
    if (!rel) { sendJSON(res, 404, { error: '尚未上传任何已签名 IPA 安装包' }); return; }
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
    return;
  }

  if (req.method === 'GET' && (pathname === '/install' || pathname.startsWith('/install/'))) {
    const idToken = pathname === '/install' ? 'latest' : pathname.slice('/install/'.length);
    const rel = await resolveReleaseByParam(idToken);
    if (!rel) {
      sendHtml(res, 404, '<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><body style="font-family:-apple-system;background:#020617;color:#e2e8f0;padding:40px;text-align:center;"><h2>尚未发布签名安装包</h2><p style="opacity:.7;margin-top:10px;">请先在云壳控制中心上传已签名的 .ipa 文件。</p></body>');
      return;
    }
    const links = buildReleaseLinks(rel, base);
    let html = fs.readFileSync(path.join(__dirname, 'public', 'install.html'), 'utf8');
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
    return;
  }

  // IPA 下载：严格清洗文件名 + 支持 Range: bytes / 206 Partial Content
  if (req.method === 'GET' && pathname.startsWith('/releases/')) {
    const rawName = safeDecodeURIComponent(pathname.slice('/releases/'.length));
    serveRangeDownload(req, res, RELEASES_DIR, rawName, 'IPA 文件不存在');
    return;
  }

  // Circle Store 私有小程序 ZIP 下载：严格清洗文件名 + 支持 Range: bytes / 206 Partial Content
  if (req.method === 'GET' && pathname.startsWith('/store-zips/')) {
    const rawName = safeDecodeURIComponent(pathname.slice('/store-zips/'.length));
    serveRangeDownload(req, res, STORE_ZIPS_DIR, rawName, 'ZIP 包文件不存在');
    return;
  }

  // CloudFlow 外部 Webhook 触发入口（按唯一 hookToken 鉴权 + 滑动窗口限流）
  if (req.method === 'POST' && pathname.startsWith('/api/v1/flow-hook/')) {
    if (!enforceRateLimit(flowHookLimiter, req, res, 'flow_hook')) return;
    const hookToken = safeDecodeURIComponent(pathname.slice('/api/v1/flow-hook/'.length)).trim();
    if (!hookToken || !/^[0-9a-fA-F]{16,64}$/.test(hookToken)) {
      sendJSON(res, 400, { error: '无效的 Webhook Token' });
      return;
    }
    const [rows] = await pool.query('SELECT * FROM user_flows WHERE hook_token = ? LIMIT 1', [hookToken]);
    if (!rows.length) {
      sendJSON(res, 404, { error: '未找到对应的自动化流 Webhook' });
      return;
    }
    const flowRow = rows[0];
    if (!flowRow.is_enabled) {
      sendJSON(res, 403, { error: '该自动化流已停用' });
      return;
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
    return;
  }

  // ========= 开放平台加密接口（AES-256-GCM + MySQL 固定 server_code + Nonce 防重放 + 限流）=========

  // 开放接口 1：通用消息提醒推送（类 Bark + 交互按钮 + 异步触发 CloudFlow on_message）
  if (req.method === 'POST' && pathname === '/api/v1/open/notify') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return;
    }

    const content = String(body.body || body.content || body.message || '').trim();
    if (!content) {
      sendJSON(res, 400, { error: '消息正文内容 (body) 不能为空' });
      return;
    }
    const created = await createMessageRecord({
      userId: ownerUser.id,
      title: body.title,
      body: content,
      group: body.group || '默认通知',
      level: body.level || 'info',
      jumpUrl: body.jumpUrl || body.url || '',
      iconUrl: body.iconUrl || body.icon || '',
      sound: body.sound || 'default',
      extra: body.extra && typeof body.extra === 'object' ? body.extra : null,
      createdBy: `open:${ownerUser.username}`,
      depth: 0,
      isAdmin: ownerUser.role === 'admin'
    });

    sendJSON(res, 200, {
      ok: true,
      targetUser: ownerUser.username,
      message: created.message,
      onlineDelivered: created.onlineDelivered
    });
    return;
  }

  // 开放接口 2：应用远程推送（支持 web/miniapp/sdui + 原子携带 widget/widgets 与 flow/flows！）
  if (req.method === 'POST' && pathname === '/api/v1/open/app/push') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return;
    }

    const isAdmin = ownerUser.role === 'admin';
    const wantGlobal = String(body.scope || '').toLowerCase() === 'global';
    const scope = (wantGlobal && isAdmin) ? 'global' : 'user';
    const targetUserId = scope === 'global' ? null : ownerUser.id;
    const saved = await upsertAppRecord(body, {
      ownerUserId: ownerUser.id,
      scope,
      baseUrl: base,
      defaultPinned: false,
      isAdmin
    });

    const pushInfo = await recordAndBroadcastPush({
      targetUserId,
      eventType: 'app_upsert',
      refId: saved.id,
      payload: saved,
      message: body.message || `新应用「${saved.name}」已配置到你的云壳桌面`,
      createdBy: `open:${ownerUser.username}`
    });

    const { savedWidgets, savedFlows } = await syncAttachedWidgetsAndFlows(body, {
      ownerUserId: ownerUser.id,
      scope,
      isAdmin,
      app: saved,
      baseUrl: base,
      createdBy: `open:${ownerUser.username}`
    });

    const respObj = {
      ok: true,
      targetUser: ownerUser.username,
      scope,
      app: saved,
      onlineDelivered: pushInfo.onlineDelivered
    };
    if (savedWidgets.length > 0) respObj.widgets = savedWidgets;
    if (savedFlows.length > 0) respObj.flows = savedFlows;
    sendJSON(res, 200, respObj);
    return;
  }

  // 开放接口 2.5：零前端原生微应用（SDUI）快捷推送 / 毫秒热更新
  if (req.method === 'POST' && pathname === '/api/v1/open/sdui/push') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return;
    }

    const isAdmin = ownerUser.role === 'admin';
    const wantGlobal = String(body.scope || '').toLowerCase() === 'global';
    const scope = (wantGlobal && isAdmin) ? 'global' : 'user';
    const targetUserId = scope === 'global' ? null : ownerUser.id;

    const rawId = String(body.id || '').trim().slice(0, 96);
    const sduiBody = {
      ...body,
      id: rawId || undefined,
      appKind: 'sdui',
      entry: rawId ? `clouddock-sdui://${rawId}` : ''
    };
    const saved = await upsertAppRecord(sduiBody, {
      ownerUserId: ownerUser.id,
      scope,
      baseUrl: base,
      defaultPinned: false,
      isAdmin
    });

    const pushInfo = await recordAndBroadcastPush({
      targetUserId,
      eventType: 'app_upsert',
      refId: saved.id,
      payload: saved,
      message: body.message || `原生微应用「${saved.name}」已热更新至手机桌面`,
      createdBy: `open:${ownerUser.username}`
    });

    const { savedWidgets, savedFlows } = await syncAttachedWidgetsAndFlows(body, {
      ownerUserId: ownerUser.id,
      scope,
      isAdmin,
      app: saved,
      baseUrl: base,
      createdBy: `open:${ownerUser.username}`
    });

    const respObj = {
      ok: true,
      targetUser: ownerUser.username,
      scope,
      app: saved,
      onlineDelivered: pushInfo.onlineDelivered
    };
    if (savedWidgets.length > 0) respObj.widgets = savedWidgets;
    if (savedFlows.length > 0) respObj.flows = savedFlows;
    sendJSON(res, 200, respObj);
    return;
  }

  // 开放接口 2.8：CloudFlow 自动化流推送（单条或批量 { flows: [...] }）
  if (req.method === 'POST' && pathname === '/api/v1/open/flow/push') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return;
    }

    const isAdmin = ownerUser.role === 'admin';
    const items = Array.isArray(body.flows) ? body.flows : [body];
    if (items.length === 0) {
      sendJSON(res, 400, { error: '请提供至少一条自动化流定义' });
      return;
    }
    if (items.length > 10) {
      sendJSON(res, 400, { error: '单次最多批量推送 10 条自动化流' });
      return;
    }

    const savedFlows = [];
    let maxDelivered = 0;
    for (const item of items) {
      const savedFlow = await flowEngine.upsertFlow(item, {
        userId: ownerUser.id,
        isAdmin,
        baseUrl: base
      });
      savedFlows.push(savedFlow);
      const pushInfo = await recordAndBroadcastPush({
        targetUserId: ownerUser.id,
        eventType: 'flow_upsert',
        refId: savedFlow.id,
        payload: savedFlow,
        message: `自动化流「${savedFlow.name}」已配置`,
        createdBy: `open:${ownerUser.username}`
      });
      maxDelivered = Math.max(maxDelivered, pushInfo.onlineDelivered);
    }

    sendJSON(res, 200, {
      ok: true,
      targetUser: ownerUser.username,
      flow: savedFlows[0],
      flows: savedFlows,
      onlineDelivered: maxDelivered
    });
    return;
  }

  // 开放接口 3：应用远程下架
  if (req.method === 'POST' && pathname === '/api/v1/open/app/remove') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return;
    }

    const targetId = String(body.id || body.appId || '').trim();
    const targetUrl = normalizeEntryURL(body.url || body.entry || '');
    let rows = [];
    if (targetId) {
      [rows] = await pool.query('SELECT * FROM apps WHERE id = ? LIMIT 1', [targetId]);
    } else if (targetUrl) {
      [rows] = await pool.query('SELECT * FROM apps WHERE owner_user_id = ? AND entry_url = ? LIMIT 1', [ownerUser.id, targetUrl]);
    }
    if (!rows.length) { sendJSON(res, 404, { error: '未找到要下架的应用' }); return; }
    const row = rows[0];
    if (ownerUser.role !== 'admin' && (row.scope === 'global' || row.owner_user_id !== ownerUser.id)) {
      sendJSON(res, 403, { error: '无权移除此应用' });
      return;
    }

    await pool.query('DELETE FROM apps WHERE id = ?', [row.id]);
    const pushInfo = await recordAndBroadcastPush({
      targetUserId: row.scope === 'global' ? null : row.owner_user_id,
      eventType: 'app_delete',
      refId: row.id,
      payload: { id: row.id, name: row.name },
      message: `已远程下架应用「${row.name}」`,
      createdBy: `open:${ownerUser.username}`
    });
    sendJSON(res, 200, { ok: true, removedId: row.id, onlineDelivered: pushInfo.onlineDelivered });
    return;
  }

  // 开放接口 4：独立自定义小组件推送 / 批量推送 / 增量 payload 刷新
  if (req.method === 'POST' && pathname === '/api/v1/open/widget/push') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return;
    }

    const isAdmin = ownerUser.role === 'admin';
    const items = Array.isArray(body.widgets) ? body.widgets : [body];
    if (items.length === 0) {
      sendJSON(res, 400, { error: '请提供至少一个小组件定义' });
      return;
    }
    if (items.length > 20) {
      sendJSON(res, 400, { error: '单次最多批量推送 20 个小组件' });
      return;
    }

    const savedWidgets = [];
    let maxDelivered = 0;
    for (const item of items) {
      const wantGlobal = String(item?.scope || body.scope || '').toLowerCase() === 'global';
      const scope = (wantGlobal && isAdmin) ? 'global' : 'user';
      const savedWidget = await upsertWidgetRecord(item, {
        ownerUserId: ownerUser.id,
        scope,
        isAdmin,
        allowIncremental: true
      });
      savedWidgets.push(savedWidget);
      const pushInfo = await recordAndBroadcastPush({
        targetUserId: savedWidget.scope === 'global' ? null : ownerUser.id,
        eventType: 'widget_upsert',
        refId: savedWidget.id,
        payload: savedWidget,
        message: `小组件「${savedWidget.title}」数据已刷新`,
        createdBy: `open:${ownerUser.username}`
      });
      maxDelivered = Math.max(maxDelivered, pushInfo.onlineDelivered);
    }

    sendJSON(res, 200, {
      ok: true,
      targetUser: ownerUser.username,
      widget: savedWidgets[0],
      widgets: savedWidgets,
      onlineDelivered: maxDelivered
    });
    return;
  }

  // 开放接口 5：独立自定义小组件远程移除（支持 POST 与 DELETE）
  if ((req.method === 'POST' || req.method === 'DELETE') && pathname === '/api/v1/open/widget/remove') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return;
    }

    const widgetId = String(body.id || urlObj.searchParams.get('id') || '').trim();
    if (!widgetId) {
      sendJSON(res, 400, { error: '缺少要移除的小组件 id' });
      return;
    }
    const [rows] = await pool.query('SELECT * FROM user_widgets WHERE id = ? LIMIT 1', [widgetId]);
    if (!rows.length) {
      sendJSON(res, 404, { error: '小组件不存在' });
      return;
    }
    const row = rows[0];
    if (ownerUser.role !== 'admin' && (row.scope === 'global' || row.user_id !== ownerUser.id)) {
      sendJSON(res, 403, { error: '无权移除此小组件' });
      return;
    }
    await pool.query('DELETE FROM user_widgets WHERE id = ?', [row.id]);
    const pushInfo = await recordAndBroadcastPush({
      targetUserId: row.scope === 'global' ? null : row.user_id,
      eventType: 'widget_delete',
      refId: row.id,
      payload: { id: row.id, title: row.title },
      message: `已移除小组件「${row.title}」`,
      createdBy: `open:${ownerUser.username}`
    });
    sendJSON(res, 200, { ok: true, removedId: row.id, onlineDelivered: pushInfo.onlineDelivered });
    return;
  }

  // ========= 自有平台免密直达协议 CloudDock SSO v1：服务端核验并消费 Ticket =========
  if (req.method === 'POST' && pathname === '/api/v1/sso/verify') {
    if (!enforceRateLimit(ssoVerifyLimiter, req, res, 'sso_verify')) return;
    const { body, rawBuf } = await readJSONWithRaw(req);

    // 支持携带 X-CloudDock-Auth 加密头 OR 服务端固定 serverCode 校验头
    const openAuthHeader = String(req.headers['x-clouddock-auth'] || '').trim();
    const serverCodeHeader = String(req.headers['x-clouddock-server-code'] || req.headers['x-server-code'] || '').trim();

    if (openAuthHeader) {
      try {
        await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
      } catch (err) {
        sendJSON(res, err.statusCode || 401, { valid: false, error: err.message });
        return;
      }
    } else if (serverCodeHeader) {
      const { code: serverCode } = await getServerCode();
      const a = Buffer.from(serverCodeHeader, 'utf8');
      const b = Buffer.from(String(serverCode), 'utf8');
      if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) {
        sendJSON(res, 401, { valid: false, error: '服务端固定 Code 校验失败' });
        return;
      }
    } else {
      sendJSON(res, 401, { valid: false, error: '缺少鉴权头：请提供 X-CloudDock-Auth 或 X-CloudDock-Server-Code' });
      return;
    }

    const ticket = String(body.ticket || '').trim();
    if (!ticket) {
      sendJSON(res, 400, { valid: false, error: '缺少 ticket 参数' });
      return;
    }
    const consumed = consumeSsoTicket(ticket);
    if (!consumed) {
      sendJSON(res, 401, { valid: false, error: 'Ticket 无效、已过期或已被消费' });
      return;
    }
    sendJSON(res, 200, {
      valid: true,
      user: consumed.user,
      appId: consumed.appId
    });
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

  // ========= CloudFlow 端云自动化引擎 CRUD 与执行（JWT 态）=========
  if (req.method === 'GET' && pathname === '/api/v1/flows') {
    const flows = await flowEngine.listFlows(currentUser.id, base);
    sendJSON(res, 200, { flows });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/flows') {
    const body = await readJSONBody(req);
    const savedFlow = await flowEngine.upsertFlow(body, {
      userId: currentUser.id,
      isAdmin: currentUser.role === 'admin',
      baseUrl: base
    });
    await recordAndBroadcastPush({
      targetUserId: savedFlow.userId,
      eventType: 'flow_upsert',
      refId: savedFlow.id,
      payload: savedFlow,
      message: `自动化流「${savedFlow.name}」已保存`,
      createdBy: currentUser.username
    });
    sendJSON(res, 200, { ok: true, flow: savedFlow });
    return;
  }

  if (req.method === 'POST' && pathname.startsWith('/api/v1/flows/') && pathname.endsWith('/run')) {
    const flowId = safeDecodeURIComponent(pathname.slice('/api/v1/flows/'.length, -'/run'.length));
    const flowRow = await flowEngine.getFlowOwned(flowId, currentUser.id, currentUser.role === 'admin');
    const body = await readJSONBody(req).catch(() => ({}));
    const input = (body && typeof body.input === 'object' && body.input !== null) ? body.input : body;
    const result = await flowEngine.runFlow(flowRow, {
      triggerSource: 'manual',
      input,
      depth: 0,
      bypassCooldown: true,
      isAdmin: currentUser.role === 'admin'
    });
    sendJSON(res, 200, {
      ok: result.ok,
      status: result.status,
      summary: result.summary,
      durationMs: result.durationMs,
      steps: result.steps
    });
    return;
  }

  if (req.method === 'GET' && pathname.startsWith('/api/v1/flows/') && pathname.endsWith('/runs')) {
    const flowId = safeDecodeURIComponent(pathname.slice('/api/v1/flows/'.length, -'/runs'.length));
    const limit = Number(urlObj.searchParams.get('limit') || 30);
    const runs = await flowEngine.listFlowRuns(flowId, currentUser.id, currentUser.role === 'admin', Math.min(limit || 30, 30));
    sendJSON(res, 200, { runs });
    return;
  }

  if (req.method === 'DELETE' && pathname.startsWith('/api/v1/flows/')) {
    const flowId = safeDecodeURIComponent(pathname.slice('/api/v1/flows/'.length));
    const removed = await flowEngine.deleteFlow(flowId, currentUser.id, currentUser.role === 'admin');
    await recordAndBroadcastPush({
      targetUserId: removed.user_id,
      eventType: 'flow_delete',
      refId: removed.id,
      payload: { id: removed.id, name: removed.name },
      message: `已删除自动化流「${removed.name}」`,
      createdBy: currentUser.username
    });
    sendJSON(res, 200, { ok: true, removedId: removed.id });
    return;
  }

  // ========= Circle Store 私有小程序 / 插件 / SDUI 复合包市场（JWT 态）=========
  if (req.method === 'GET' && pathname === '/api/v1/store/packages') {
    const [rows] = await pool.query(
      `SELECT * FROM store_packages
       WHERE visibility IN ('circle', 'public') OR author_user_id = ?
       ORDER BY updated_at DESC`,
      [currentUser.id]
    );
    const kindFilter = String(urlObj.searchParams.get('kind') || '').trim().toLowerCase();
    const categoryFilter = String(urlObj.searchParams.get('category') || '').trim();
    const qFilter = String(urlObj.searchParams.get('q') || '').trim().toLowerCase();
    let packages = rows.map(r => serializeStorePackageRow(r, base));
    if (kindFilter) packages = packages.filter(p => p.packageKind === kindFilter);
    if (categoryFilter) packages = packages.filter(p => p.category === categoryFilter);
    if (qFilter) {
      packages = packages.filter(p =>
        p.name.toLowerCase().includes(qFilter) ||
        p.subtitle.toLowerCase().includes(qFilter) ||
        p.description.toLowerCase().includes(qFilter) ||
        p.authorName.toLowerCase().includes(qFilter)
      );
    }
    sendJSON(res, 200, { packages });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/store/upload-zip') {
    const filename = `pkg-${Date.now()}-${crypto.randomBytes(6).toString('hex')}.zip`;
    const tmpPath = path.join(STORE_ZIPS_DIR, `.tmp-${Date.now()}-${crypto.randomBytes(6).toString('hex')}.zip`);
    const finalPath = path.join(STORE_ZIPS_DIR, filename);

    const { sizeBytes, sha256 } = await streamZipToTempFile(req, tmpPath, {
      maxBytes: MAX_STORE_ZIP_BYTES,
      minBytes: 22,
      label: 'ZIP'
    });
    try {
      await fs.promises.rename(tmpPath, finalPath);
    } catch (err) {
      await fs.promises.unlink(tmpPath).catch(() => {});
      throw err;
    }
    sendJSON(res, 201, {
      ok: true,
      filename,
      sha256,
      sizeBytes,
      zipUrl: `${base}/store-zips/${encodeURIComponent(filename)}`
    });
    return;
  }

  if (req.method === 'POST' && pathname === '/api/v1/store/packages') {
    const body = await readJSONBody(req, 4 * 1024 * 1024);
    const name = String(body.name || '').trim().slice(0, 80);
    if (!name) {
      sendJSON(res, 400, { error: '包名称 (name) 不能为空' });
      return;
    }
    const packageKind = String(body.packageKind || body.package_kind || 'miniapp').trim().toLowerCase();
    if (!VALID_PACKAGE_KINDS.has(packageKind)) {
      sendJSON(res, 400, { error: `不支持的包类型：${packageKind}（允许 miniapp/web/sdui/plugin/widget）` });
      return;
    }
    const visibility = String(body.visibility || 'circle').trim().toLowerCase();
    if (!VALID_STORE_VISIBILITIES.has(visibility)) {
      sendJSON(res, 400, { error: `不支持的可见范围：${visibility}（允许 private/circle/public）` });
      return;
    }

    let manifestObj = body.manifest;
    if (typeof manifestObj === 'string') {
      try { manifestObj = JSON.parse(manifestObj); } catch {
        sendJSON(res, 400, { error: 'manifest JSON 字符串解析失败' });
        return;
      }
    }
    if (!manifestObj || typeof manifestObj !== 'object' || Array.isArray(manifestObj)) {
      manifestObj = {};
    }
    const manifestJson = JSON.stringify(manifestObj);
    if (Buffer.byteLength(manifestJson, 'utf8') > 1024 * 1024) {
      sendJSON(res, 400, { error: 'manifest 超过 1MB 上限' });
      return;
    }

    const id = String(body.id || '').trim().slice(0, 80) || `pkg_${crypto.randomBytes(8).toString('hex')}`;
    const [existingRows] = await pool.query('SELECT * FROM store_packages WHERE id = ? LIMIT 1', [id]);
    const existing = existingRows[0] || null;
    if (existing && existing.author_user_id !== currentUser.id && currentUser.role !== 'admin') {
      sendJSON(res, 403, { error: '仅包作者或管理员可更新此市场包' });
      return;
    }

    const subtitle = String(body.subtitle ?? (existing?.subtitle || '')).trim().slice(0, 200);
    const description = String(body.description ?? (existing?.description || '')).trim().slice(0, 4000);
    const category = String(body.category || existing?.category || '工具').trim().slice(0, 40);
    const version = String(body.version || existing?.version || '1.0.0').trim().slice(0, 32);
    const iconSymbol = String(body.iconSymbol || body.icon_symbol || existing?.icon_symbol || 'cube.box.fill').trim().slice(0, 64);
    const accentHex = normalizeHexColor(body.accentHex || body.accent_hex || existing?.accent_hex || '#0284C7');
    const changelog = String(body.changelog ?? (existing?.changelog || '')).trim().slice(0, 2000);

    const perms = body.permissions !== undefined
      ? normalizePermissionsList(body.permissions)
      : null;
    const permissionsJson = perms !== null
      ? JSON.stringify(perms)
      : (existing?.permissions_json || '[]');

    let zipFilename = String(body.zipFilename ?? body.zip_filename ?? (existing?.zip_filename || '')).trim().slice(0, 200);
    if (zipFilename) {
      const cleaned = path.basename(zipFilename);
      if (cleaned !== zipFilename || cleaned.startsWith('.') || !/^[0-9A-Za-z._-]+$/.test(cleaned)) {
        sendJSON(res, 400, { error: 'zipFilename 文件名不合法' });
        return;
      }
      zipFilename = cleaned;
    }
    const zipSha256 = String(body.zipSha256 ?? body.zip_sha256 ?? (existing?.zip_sha256 || '')).trim().slice(0, 128);
    let zipSizeBytes = Number(body.zipSizeBytes ?? body.zip_size_bytes ?? (existing?.zip_size_bytes || 0)) || 0;
    if (zipFilename && zipSizeBytes <= 0) {
      const fp = path.join(STORE_ZIPS_DIR, zipFilename);
      if (fs.existsSync(fp)) {
        zipSizeBytes = fs.statSync(fp).size;
      }
    }

    const now = new Date();
    if (existing) {
      await pool.query(
        `UPDATE store_packages SET
          name = ?, subtitle = ?, description = ?, category = ?, package_kind = ?,
          version = ?, visibility = ?, icon_symbol = ?, accent_hex = ?, permissions_json = ?,
          zip_filename = ?, zip_sha256 = ?, zip_size_bytes = ?, manifest_json = ?,
          changelog = ?, updated_at = ?
         WHERE id = ?`,
        [
          name, subtitle, description, category, packageKind,
          version, visibility, iconSymbol, accentHex, permissionsJson,
          zipFilename, zipSha256, zipSizeBytes, manifestJson,
          changelog, now, id
        ]
      );
    } else {
      await pool.query(
        `INSERT INTO store_packages (
          id, author_user_id, author_name, name, subtitle, description, category, package_kind,
          version, visibility, icon_symbol, accent_hex, permissions_json,
          zip_filename, zip_sha256, zip_size_bytes, manifest_json, install_count, changelog,
          created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?)`,
        [
          id, currentUser.id, String(currentUser.display_name || currentUser.username).slice(0, 80),
          name, subtitle, description, category, packageKind,
          version, visibility, iconSymbol, accentHex, permissionsJson,
          zipFilename, zipSha256, zipSizeBytes, manifestJson, changelog, now, now
        ]
      );
    }

    const [savedRows] = await pool.query('SELECT * FROM store_packages WHERE id = ? LIMIT 1', [id]);
    const pkgObj = serializeStorePackageRow(savedRows[0], base);

    // 若更新的是 miniapp 且版本号变化，通知所有安装了该 app.id 的用户进行静默 OTA 升级！
    let otaNotifiedUsers = 0;
    if (existing && packageKind === 'miniapp' && existing.version !== version) {
      const baseAppId = String(manifestObj?.app?.id || id).trim().slice(0, 96);
      const [installedApps] = await pool.query(
        'SELECT id, owner_user_id, scope FROM apps WHERE id = ? OR id LIKE ?',
        [baseAppId, `${baseAppId}__%`]
      );
      const notifiedTargets = new Set();
      for (const appRow of installedApps) {
        if (pkgObj.zipUrl) {
          await pool.query(
            'UPDATE apps SET offline_zip_url = ?, offline_sha256 = ?, offline_version = ?, updated_at = ? WHERE id = ?',
            [pkgObj.zipUrl, pkgObj.zipSha256, pkgObj.version, now, appRow.id]
          );
        }
        const targetKey = appRow.scope === 'global' ? '__global__' : (appRow.owner_user_id || '__global__');
        if (notifiedTargets.has(targetKey)) continue;
        notifiedTargets.add(targetKey);
        await recordAndBroadcastPush({
          targetUserId: targetKey === '__global__' ? null : targetKey,
          eventType: 'miniapp_update',
          refId: appRow.id,
          payload: {
            packageId: pkgObj.id,
            appId: appRow.id,
            baseAppId,
            name: pkgObj.name,
            version: pkgObj.version,
            previousVersion: existing.version,
            offlineZipUrl: pkgObj.zipUrl,
            offlineSha256: pkgObj.zipSha256,
            changelog: pkgObj.changelog
          },
          message: `私有小程序「${pkgObj.name}」已发布 v${pkgObj.version}，准备静默 OTA 升级`,
          createdBy: currentUser.username
        });
        otaNotifiedUsers += 1;
      }
    }

    sendJSON(res, existing ? 200 : 201, { ok: true, package: pkgObj, otaNotifiedUsers });
    return;
  }

  if (req.method === 'POST' && pathname.startsWith('/api/v1/store/packages/') && pathname.endsWith('/install')) {
    const pkgId = safeDecodeURIComponent(pathname.slice('/api/v1/store/packages/'.length, -'/install'.length));
    const [rows] = await pool.query('SELECT * FROM store_packages WHERE id = ? LIMIT 1', [pkgId]);
    if (!rows.length) {
      sendJSON(res, 404, { error: '市场包不存在' });
      return;
    }
    const pkgRow = rows[0];
    const isAdmin = currentUser.role === 'admin';
    if (!isAdmin && pkgRow.visibility === 'private' && pkgRow.author_user_id !== currentUser.id) {
      sendJSON(res, 403, { error: '无权安装该私有包' });
      return;
    }

    const pkgObj = serializeStorePackageRow(pkgRow, base);
    const manifest = pkgObj.manifest || {};
    let installedApp = null;
    const installedWidgets = [];
    const installedScripts = [];
    const installedFlows = [];

    // 1. 安装 App（支持 web / miniapp / sdui）
    const shouldInstallApp = Boolean(manifest.app) || ['miniapp', 'web', 'sdui'].includes(pkgObj.packageKind);
    if (shouldInstallApp) {
      const appSpec = (manifest.app && typeof manifest.app === 'object') ? manifest.app : {};
      const desiredAppId = String(appSpec.id || pkgObj.id).trim().slice(0, 96);
      const scopedAppId = await resolveScopedInstallId('apps', 'owner_user_id', desiredAppId, currentUser.id);
      const appKind = String(
        appSpec.appKind ||
        (pkgObj.packageKind === 'sdui' ? 'sdui' : (pkgObj.packageKind === 'miniapp' ? 'miniapp' : 'web'))
      ).toLowerCase();
      const sduiSchema = manifest.sduiSchema ?? appSpec.sduiSchema ?? null;
      const fallbackMiniappEntry = pkgObj.zipUrl || `https://clouddock.local/miniapp/${encodeURIComponent(scopedAppId)}`;
      const entry = appKind === 'sdui'
        ? `clouddock-sdui://${scopedAppId}`
        : (appSpec.entry || appSpec.url || fallbackMiniappEntry);

      installedApp = await upsertAppRecord(
        {
          ...appSpec,
          id: scopedAppId,
          name: appSpec.name || pkgObj.name,
          subtitle: appSpec.subtitle || pkgObj.subtitle,
          category: appSpec.category || pkgObj.category || '市场应用',
          symbol: appSpec.symbol || pkgObj.iconSymbol || 'cube.box.fill',
          themeColor: appSpec.themeColor || pkgObj.accentHex || '#0284C7',
          appKind,
          entry,
          sduiSchema,
          permissions: (Array.isArray(appSpec.permissions) && appSpec.permissions.length > 0)
            ? appSpec.permissions
            : pkgObj.permissions,
          offlineZipUrl: pkgObj.zipUrl || appSpec.offlineZipUrl || '',
          offlineSha256: pkgObj.zipSha256 || appSpec.offlineSha256 || '',
          offlineVersion: pkgObj.version || appSpec.offlineVersion || ''
        },
        {
          ownerUserId: currentUser.id,
          scope: 'user',
          baseUrl: base,
          defaultPinned: Boolean(appSpec.pinned),
          isAdmin
        }
      );

      await recordAndBroadcastPush({
        targetUserId: currentUser.id,
        eventType: 'app_upsert',
        refId: installedApp.id,
        payload: installedApp,
        message: `已从私有市场安装「${installedApp.name}」v${pkgObj.version}`,
        createdBy: `store:${pkgObj.id}`
      });
    }

    // 2. 安装 Widgets
    const rawWidgets = [];
    if (manifest.widget && typeof manifest.widget === 'object' && !Array.isArray(manifest.widget)) {
      rawWidgets.push(manifest.widget);
    }
    if (Array.isArray(manifest.widgets)) {
      for (const w of manifest.widgets) {
        if (w && typeof w === 'object') rawWidgets.push(w);
      }
    }
    for (let idx = 0; idx < rawWidgets.length; idx++) {
      const w = rawWidgets[idx];
      const desiredWId = String(w.id || `${pkgObj.id}.w.${idx}`).trim().slice(0, 80);
      const scopedWId = await resolveScopedInstallId('user_widgets', 'user_id', desiredWId, currentUser.id);
      const savedW = await upsertWidgetRecord(
        { ...w, id: scopedWId, appId: installedApp ? installedApp.id : (w.appId || null) },
        { ownerUserId: currentUser.id, scope: 'user', isAdmin, allowIncremental: true }
      );
      installedWidgets.push(savedW);
      await recordAndBroadcastPush({
        targetUserId: currentUser.id,
        eventType: 'widget_upsert',
        refId: savedW.id,
        payload: savedW,
        message: `私有市场包「${pkgObj.name}」已安装小组件「${savedW.title}」`,
        createdBy: `store:${pkgObj.id}`
      });
    }

    // 3. 安装 Scripts
    const rawScripts = Array.isArray(manifest.scripts) ? manifest.scripts : [];
    for (let idx = 0; idx < rawScripts.length; idx++) {
      const s = rawScripts[idx];
      if (!s || typeof s !== 'object') continue;
      const desiredSId = String(s.id || `${pkgObj.id}.s.${idx}`).trim().slice(0, 80);
      const scopedSId = await resolveScopedInstallId('user_scripts', 'user_id', desiredSId, currentUser.id);
      const savedS = await upsertScriptRecord({ ...s, id: scopedSId }, { userId: currentUser.id });
      installedScripts.push(savedS);
      await recordAndBroadcastPush({
        targetUserId: currentUser.id,
        eventType: 'script_upsert',
        refId: savedS.id,
        payload: savedS,
        message: `私有市场包「${pkgObj.name}」已安装脚本「${savedS.name}」`,
        createdBy: `store:${pkgObj.id}`
      });
    }

    // 4. 安装 Flows
    const rawFlows = Array.isArray(manifest.flows) ? manifest.flows : [];
    for (let idx = 0; idx < rawFlows.length; idx++) {
      const f = rawFlows[idx];
      if (!f || typeof f !== 'object') continue;
      const desiredFId = String(f.id || `${pkgObj.id}.f.${idx}`).trim().slice(0, 80);
      const scopedFId = await resolveScopedInstallId('user_flows', 'user_id', desiredFId, currentUser.id);
      const savedF = await flowEngine.upsertFlow(
        { ...f, id: scopedFId },
        { userId: currentUser.id, isAdmin, baseUrl: base }
      );
      installedFlows.push(savedF);
      await recordAndBroadcastPush({
        targetUserId: currentUser.id,
        eventType: 'flow_upsert',
        refId: savedF.id,
        payload: savedF,
        message: `私有市场包「${pkgObj.name}」已安装自动化流「${savedF.name}」`,
        createdBy: `store:${pkgObj.id}`
      });
    }

    await pool.query('UPDATE store_packages SET install_count = install_count + 1 WHERE id = ?', [pkgObj.id]);
    const [refreshedRows] = await pool.query('SELECT * FROM store_packages WHERE id = ? LIMIT 1', [pkgObj.id]);
    sendJSON(res, 200, {
      ok: true,
      package: serializeStorePackageRow(refreshedRows[0], base),
      installed: {
        app: installedApp,
        widgets: installedWidgets,
        scripts: installedScripts,
        flows: installedFlows
      }
    });
    return;
  }

  if (req.method === 'DELETE' && pathname.startsWith('/api/v1/store/packages/')) {
    const pkgId = safeDecodeURIComponent(pathname.slice('/api/v1/store/packages/'.length));
    const [rows] = await pool.query('SELECT * FROM store_packages WHERE id = ? LIMIT 1', [pkgId]);
    if (!rows.length) {
      sendJSON(res, 404, { error: '市场包不存在' });
      return;
    }
    const row = rows[0];
    if (row.author_user_id !== currentUser.id && currentUser.role !== 'admin') {
      sendJSON(res, 403, { error: '仅包作者或管理员可删除此市场包' });
      return;
    }
    await pool.query('DELETE FROM store_packages WHERE id = ?', [row.id]);
    if (row.zip_filename) {
      const [refs] = await pool.query('SELECT COUNT(*) AS cnt FROM store_packages WHERE zip_filename = ?', [row.zip_filename]);
      if (Number(refs[0].cnt) === 0) {
        const cleanName = path.basename(row.zip_filename);
        if (cleanName === row.zip_filename && /^[0-9A-Za-z._-]+$/.test(cleanName)) {
          fs.promises.unlink(path.join(STORE_ZIPS_DIR, cleanName)).catch(() => {});
        }
      }
    }
    sendJSON(res, 200, { ok: true, removedId: row.id });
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
