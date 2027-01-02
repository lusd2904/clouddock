import net from 'node:net';
import dns from 'node:dns';
import crypto from 'node:crypto';
import { createHttpError } from './auth.mjs';

export const VALID_HTTP_METHODS = new Set(['GET', 'POST', 'PUT', 'PATCH', 'DELETE']);

function getInternalWebhookAllowlist() {
  return new Set(
    String(process.env.INTERNAL_WEBHOOK_ALLOWLIST || '')
      .split(',')
      .map(s => s.trim().toLowerCase())
      .filter(Boolean)
  );
}

function getBarkAllowHosts() {
  return new Set(
    String(process.env.BARK_ALLOW_HOSTS || '')
      .split(',')
      .map(s => s.trim().toLowerCase())
      .filter(Boolean)
  );
}

// 轻量级滑动窗口限流器
export class SlidingWindowLimiter {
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


export function getClientIp(req) {
  const xff = req.headers['x-forwarded-for'];
  if (typeof xff === 'string' && xff.trim()) {
    return xff.split(',')[0].trim();
  }
  return req.socket?.remoteAddress || 'unknown';
}

export function enforceRateLimit(limiter, req, res, bucketPrefix, sendJSON) {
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


export function escapeXml(str) {
  return String(str || '')
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&apos;');
}

export function escapeHtml(str) {
  return String(str || '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

export function safeDecodeURIComponent(str) {
  try {
    return decodeURIComponent(String(str || ''));
  } catch {
    throw createHttpError(400, 'URL 路径参数编码无效');
  }
}

export function parsePositiveInt(val, fieldName = 'ID') {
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


export function validateUrlProtocol(raw, { allowCloudDock = false, allowSdui = false, allowEmpty = true, autoHttps = false, fieldName = 'URL' } = {}) {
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

export function normalizeEntryURL(raw, { allowSdui = false } = {}) {
  return validateUrlProtocol(raw, { allowSdui, allowEmpty: true, autoHttps: true, fieldName: '应用地址' });
}

export function normalizePermissionsList(raw) {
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

export function normalizeSduiSchemaJson(raw) {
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

export function normalizeHexColor(raw) {
  const val = String(raw || '').trim();
  if (!val) return '#0284C7';
  const normalized = val.startsWith('#') ? val : `#${val}`;
  if (!/^#[0-9a-fA-F]{3,8}$/.test(normalized)) return '#0284C7';
  return normalized;
}

export function parseBoolFlag(val, defaultVal = false) {
  if (val === undefined || val === null || val === '') return defaultVal;
  if (typeof val === 'boolean') return val;
  const s = String(val).trim().toLowerCase();
  return s === '1' || s === 'true' || s === 'yes' || s === 'on';
}

// ========= SSRF 校验（IPv4/IPv6 内网、回环、链路本地、保留段全面拦截）=========
export function isPrivateIPv4(ip) {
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

export function isPrivateIPv6(ip) {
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

export function isPrivateIP(ip) {
  const v = net.isIP(ip);
  if (v === 4) return isPrivateIPv4(ip);
  if (v === 6) return isPrivateIPv6(ip);
  return true;
}

export async function assertSafeExternalUrl(rawUrl, { requireHttps = false, allowAdminInternal = false, allowBarkHosts = false, fieldName = '目标 URL' } = {}) {
  const cleaned = validateUrlProtocol(rawUrl, { allowEmpty: false, fieldName });
  const parsed = new URL(cleaned);
  const hostname = parsed.hostname.replace(/^\[|\]$/g, '').toLowerCase();
  if (!hostname) {
    throw createHttpError(400, `${fieldName} 缺少有效主机名`);
  }

  const inBarkAllow = allowBarkHosts && getBarkAllowHosts().has(hostname);
  const inInternalAllow = allowAdminInternal && getInternalWebhookAllowlist().has(hostname);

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
export function parseJpegDimensions(buf) {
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

export function parseWebpDimensions(buf) {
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

export function validateAndNormalizeIconBase64(input) {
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


// ========= 凭据库 AES-256-GCM 加密（支持独立 VAULT_MASTER_KEY 与平滑过渡）=========
export function deriveVaultKey(userId, version = 1, useLegacyJwt = false) {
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

export function encryptVaultSecret(userId, ruleId, plain, keyVersion = 1) {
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

export function decryptVaultSecretWithKey(userId, ruleId, cipherHex, ivHex, tagHex, key) {
  const decipher = crypto.createDecipheriv('aes-256-gcm', key, Buffer.from(ivHex, 'hex'));
  decipher.setAAD(Buffer.from(`${userId}:${ruleId}`, 'utf8'));
  decipher.setAuthTag(Buffer.from(tagHex, 'hex'));
  const dec = Buffer.concat([decipher.update(Buffer.from(cipherHex, 'hex')), decipher.final()]);
  return dec.toString('utf8');
}

export function decryptVaultSecret(userId, ruleId, cipherHex, ivHex, tagHex, keyVersion = 1) {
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
export function extractJsonPath(data, dotPath) {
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

export async function executeSafeWebhook({ url, method = 'POST', headers = {}, bodyText = '', extractPath = '', isAdmin = false }) {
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

