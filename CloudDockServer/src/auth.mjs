import crypto from 'node:crypto';
import { promisify } from 'node:util';

const scryptAsync = promisify(crypto.scrypt);
const JWT_SECRET = process.env.JWT_SECRET || 'clouddock-change-me-in-production-secret-2026';

// 防用户枚举假校验用的固定伪盐值
const DUMMY_SCRYPT_SALT = '00112233445566778899aabbccddeeff';

// 开放接口防重放内存缓存（TTL 600 秒 + 容量上限保护防内存爆）
const NONCE_TTL_MS = 600 * 1000;
const MAX_NONCE_CACHE = 50000;
const seenOpenNonces = new Map();

function pruneExpiredNonces(nowMs = Date.now()) {
  for (const [k, exp] of seenOpenNonces.entries()) {
    if (exp <= nowMs) {
      seenOpenNonces.delete(k);
    }
  }
  if (seenOpenNonces.size > MAX_NONCE_CACHE) {
    const excess = seenOpenNonces.size - MAX_NONCE_CACHE;
    let removed = 0;
    for (const k of seenOpenNonces.keys()) {
      seenOpenNonces.delete(k);
      removed += 1;
      if (removed >= excess) break;
    }
  }
}

const nonceCleanupTimer = setInterval(() => {
  pruneExpiredNonces(Date.now());
}, 60 * 1000);
if (typeof nonceCleanupTimer.unref === 'function') {
  nonceCleanupTimer.unref();
}

export function createHttpError(statusCode, message) {
  const err = new Error(message);
  err.statusCode = statusCode;
  return err;
}

export function hashPassword(password) {
  const salt = crypto.randomBytes(16).toString('hex');
  const derived = crypto.scryptSync(String(password), salt, 64).toString('hex');
  return `${salt}:${derived}`;
}

export async function hashPasswordAsync(password) {
  const salt = crypto.randomBytes(16).toString('hex');
  const derived = await scryptAsync(String(password), salt, 64);
  return `${salt}:${Buffer.from(derived).toString('hex')}`;
}

export async function verifyPassword(password, storedHash) {
  const [salt, keyHex] = String(storedHash || '').split(':');
  if (!salt || !keyHex) return false;
  try {
    const derived = Buffer.from(await scryptAsync(String(password), salt, 64));
    const stored = Buffer.from(keyHex, 'hex');
    if (derived.length !== stored.length) return false;
    return crypto.timingSafeEqual(derived, stored);
  } catch {
    return false;
  }
}

export async function verifyPasswordDummy(password) {
  try {
    await scryptAsync(String(password || 'dummy'), DUMMY_SCRYPT_SALT, 64);
  } catch {
    // ignore
  }
  return false;
}

function base64UrlEncode(input) {
  return Buffer.from(input).toString('base64')
    .replace(/=/g, '').replace(/\+/g, '-').replace(/\//g, '_');
}

function base64UrlDecode(str) {
  const pad = str.length % 4 === 0 ? '' : '='.repeat(4 - (str.length % 4));
  const b64 = str.replace(/-/g, '+').replace(/_/g, '/') + pad;
  return Buffer.from(b64, 'base64').toString('utf8');
}

export function signToken(user, expiresInSeconds = 60 * 60 * 24 * 30) {
  const header = base64UrlEncode(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const now = Math.floor(Date.now() / 1000);
  const payload = base64UrlEncode(JSON.stringify({
    sub: user.id,
    username: user.username,
    role: user.role,
    tv: Number(user.token_version ?? 1),
    iat: now,
    exp: now + expiresInSeconds
  }));
  const signature = crypto
    .createHmac('sha256', JWT_SECRET)
    .update(`${header}.${payload}`)
    .digest('base64')
    .replace(/=/g, '').replace(/\+/g, '-').replace(/\//g, '_');
  return `${header}.${payload}.${signature}`;
}

export function verifyToken(token) {
  try {
    const parts = String(token || '').split('.');
    if (parts.length !== 3) return null;
    const [header, payload, sig] = parts;
    const expected = crypto
      .createHmac('sha256', JWT_SECRET)
      .update(`${header}.${payload}`)
      .digest('base64')
      .replace(/=/g, '').replace(/\+/g, '-').replace(/\//g, '_');
    const sigBuf = Buffer.from(sig);
    const expBuf = Buffer.from(expected);
    if (sigBuf.length !== expBuf.length || !crypto.timingSafeEqual(sigBuf, expBuf)) {
      return null;
    }
    const claims = JSON.parse(base64UrlDecode(payload));
    if (!claims.exp || claims.exp < Math.floor(Date.now() / 1000)) {
      return null;
    }
    return claims;
  } catch {
    return null;
  }
}

export function extractBearerToken(req, urlObj) {
  const auth = req.headers.authorization || '';
  if (auth.startsWith('Bearer ')) {
    return auth.slice(7).trim();
  }
  const qToken = urlObj?.searchParams?.get('token');
  return qToken ? qToken.trim() : '';
}

function buildOpenAuthV2AAD(method, pathname, rawBody) {
  const bodyBuf = Buffer.isBuffer(rawBody)
    ? rawBody
    : Buffer.from(String(rawBody || ''), 'utf8');
  const bodySha = crypto.createHash('sha256').update(bodyBuf).digest('hex');
  return Buffer.from(`${String(method || 'POST').toUpperCase()}\n${String(pathname || '/')}\n${bodySha}`, 'utf8');
}

/**
 * 开放平台统一加密凭证规范（AES-256-GCM）：
 *   派生密钥 K = SHA256(serverCode) (32 bytes)
 *   明文载荷 JSON = { "userKey": "cdk_...", "ts": <unixSeconds>, "nonce": "<random>" }
 *   v1 凭证格式 = "v1.<iv_hex(24)>.<cipher_hex>.<authTag_hex(32)>"
 *   v2 凭证格式 = "v2.<iv_hex(24)>.<cipher_hex>.<authTag_hex(32)>"（附加 AAD = METHOD\nPATH\nSHA256(rawBody)）
 */
export function encryptOpenAuth(userKey, serverCode, ts = Math.floor(Date.now() / 1000), v2Context = null) {
  const key = crypto.createHash('sha256').update(String(serverCode), 'utf8').digest();
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  const version = v2Context ? 'v2' : 'v1';
  if (v2Context) {
    cipher.setAAD(buildOpenAuthV2AAD(v2Context.method, v2Context.pathname, v2Context.rawBody));
  }
  const payload = JSON.stringify({
    userKey: String(userKey),
    ts: Number(ts),
    nonce: crypto.randomBytes(8).toString('hex')
  });
  const encrypted = Buffer.concat([cipher.update(payload, 'utf8'), cipher.final()]);
  const tag = cipher.getAuthTag();
  return `${version}.${iv.toString('hex')}.${encrypted.toString('hex')}.${tag.toString('hex')}`;
}

export function decryptOpenAuth(tokenString, serverCode, options = {}) {
  const opts = typeof options === 'number' ? { maxSkewSeconds: options } : (options || {});
  const maxSkewSeconds = Number(opts.maxSkewSeconds ?? 300);

  const raw = String(tokenString || '').trim();
  const parts = raw.split('.');
  if (parts.length !== 4 || (parts[0] !== 'v1' && parts[0] !== 'v2')) {
    throw createHttpError(401, '加密凭证格式无效，需符合 v1.<iv_hex>.<cipher_hex>.<tag_hex> 或 v2.<iv_hex>.<cipher_hex>.<tag_hex>');
  }
  const [version, ivHex, cipherHex, tagHex] = parts;
  if (!/^[0-9a-fA-F]+$/.test(ivHex) || !/^[0-9a-fA-F]+$/.test(cipherHex) || !/^[0-9a-fA-F]+$/.test(tagHex)) {
    throw createHttpError(401, '加密凭证必须为有效的十六进制编码');
  }
  const iv = Buffer.from(ivHex, 'hex');
  const encrypted = Buffer.from(cipherHex, 'hex');
  const tag = Buffer.from(tagHex, 'hex');
  if (iv.length !== 12 || tag.length !== 16 || encrypted.length === 0) {
    throw createHttpError(401, '加密凭证分段长度无效');
  }

  const key = crypto.createHash('sha256').update(String(serverCode), 'utf8').digest();
  let plainText = '';
  try {
    const decipher = crypto.createDecipheriv('aes-256-gcm', key, iv);
    if (version === 'v2') {
      decipher.setAAD(buildOpenAuthV2AAD(opts.method, opts.pathname, opts.rawBody));
    }
    decipher.setAuthTag(tag);
    plainText = Buffer.concat([decipher.update(encrypted), decipher.final()]).toString('utf8');
  } catch {
    throw createHttpError(401, version === 'v2'
      ? '解密失败：服务端固定 Code 不匹配、请求体 AAD 校验失败或密文被篡改'
      : '解密失败：服务端固定 Code 不匹配或密文被篡改');
  }

  let data;
  try {
    data = JSON.parse(plainText);
  } catch {
    throw createHttpError(401, '解密载荷 JSON 无效');
  }

  const userKey = String(data.userKey || '').trim();
  const ts = Number(data.ts || 0);
  const nonce = String(data.nonce || '').trim();
  if (!userKey) {
    throw createHttpError(401, '解密载荷缺少 userKey');
  }
  const nowSec = Math.floor(Date.now() / 1000);
  if (!Number.isFinite(ts) || Math.abs(nowSec - ts) > maxSkewSeconds) {
    throw createHttpError(401, `请求时间戳已过期或偏差超过 ${maxSkewSeconds} 秒（防重放保护）`);
  }

  // Nonce 与凭证哈希双维度防重放（600 秒 TTL）
  const nowMs = Date.now();
  if (seenOpenNonces.size >= MAX_NONCE_CACHE) {
    pruneExpiredNonces(nowMs);
  }
  const tokenDigest = `tok:${crypto.createHash('sha256').update(raw, 'utf8').digest('hex')}`;
  const nonceDigest = nonce
    ? `nc:${crypto.createHash('sha256').update(`${userKey}:${nonce}`, 'utf8').digest('hex')}`
    : null;

  const existingTokExp = seenOpenNonces.get(tokenDigest);
  if (existingTokExp && existingTokExp > nowMs) {
    throw createHttpError(401, '检测到重复的加密请求凭证（防重放保护已拦截）');
  }
  if (nonceDigest) {
    const existingNonceExp = seenOpenNonces.get(nonceDigest);
    if (existingNonceExp && existingNonceExp > nowMs) {
      throw createHttpError(401, '检测到重复的 Nonce（防重放保护已拦截）');
    }
  }

  const expAt = nowMs + NONCE_TTL_MS;
  seenOpenNonces.set(tokenDigest, expAt);
  if (nonceDigest) {
    seenOpenNonces.set(nonceDigest, expAt);
  }

  return { version, userKey, ts, nonce };
}

export function clearAuthTimers() {
  clearInterval(nonceCleanupTimer);
}
