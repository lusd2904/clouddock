import { after, describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  clearAuthTimers,
  decryptOpenAuth,
  encryptOpenAuth,
  extractBearerToken,
  hashPassword,
  hashPasswordAsync,
  signToken,
  verifyPassword,
  verifyPasswordDummy,
  verifyToken
} from '../src/auth.mjs';

after(() => {
  clearAuthTimers();
});

describe('Password hashing (scrypt)', () => {
  it('hashes and verifies passwords with random salt', async () => {
    const h1 = hashPassword('S3cur3-Pass!');
    const h2 = await hashPasswordAsync('S3cur3-Pass!');
    assert.notEqual(h1, h2);
    assert.equal(await verifyPassword('S3cur3-Pass!', h1), true);
    assert.equal(await verifyPassword('S3cur3-Pass!', h2), true);
    assert.equal(await verifyPassword('wrong-pass', h1), false);
    assert.equal(await verifyPassword('S3cur3-Pass!', 'malformed'), false);
    assert.equal(await verifyPasswordDummy('any'), false);
  });
});

describe('JWT signing & verification', () => {
  it('signs and verifies valid tokens with claims', () => {
    const token = signToken({ id: 42, username: 'alice', role: 'admin', token_version: 3 }, 3600);
    const claims = verifyToken(token);
    assert.ok(claims);
    assert.equal(claims.sub, 42);
    assert.equal(claims.username, 'alice');
    assert.equal(claims.role, 'admin');
    assert.equal(claims.tv, 3);
  });

  it('rejects tampered or expired JWTs', () => {
    const token = signToken({ id: 1, username: 'bob', role: 'user', token_version: 1 }, 3600);
    const parts = token.split('.');
    const tampered = `${parts[0]}.${parts[1]}.deadbeef`;
    assert.equal(verifyToken(tampered), null);
    assert.equal(verifyToken('not-a-jwt'), null);

    const expired = signToken({ id: 1, username: 'bob', role: 'user', token_version: 1 }, -10);
    assert.equal(verifyToken(expired), null);
  });

  it('extracts bearer token from Authorization header before query param', () => {
    const req = { headers: { authorization: 'Bearer header-tok' } };
    const urlObj = new URL('https://dock.example.com/api?token=query-tok');
    assert.equal(extractBearerToken(req, urlObj), 'header-tok');
    assert.equal(extractBearerToken({ headers: {} }, urlObj), 'query-tok');
    assert.equal(extractBearerToken({ headers: {} }, new URL('https://dock.example.com/api')), '');
  });
});

describe('Open API AES-256-GCM auth (v1 & v2)', () => {
  const serverCode = 'test-server-code-2026';
  const userKey = 'cdk_unit_test_user_key_123456';

  it('encrypts and decrypts v1 credentials and blocks replay', () => {
    const token = encryptOpenAuth(userKey, serverCode);
    assert.ok(token.startsWith('v1.'));
    const decoded = decryptOpenAuth(token, serverCode);
    assert.equal(decoded.version, 'v1');
    assert.equal(decoded.userKey, userKey);

    assert.throws(
      () => decryptOpenAuth(token, serverCode),
      err => err.statusCode === 401 && err.message.includes('防重放')
    );
  });

  it('encrypts and decrypts v2 credentials with AAD binding', () => {
    const rawBody = Buffer.from(JSON.stringify({ id: 'w1', title: 'Test' }), 'utf8');
    const ctx = { method: 'POST', pathname: '/api/v1/open/widget/push', rawBody };
    const token = encryptOpenAuth(userKey, serverCode, Math.floor(Date.now() / 1000), ctx);
    assert.ok(token.startsWith('v2.'));

    // Tampering body, path, or method must fail before nonce consumption
    assert.throws(
      () => decryptOpenAuth(token, serverCode, { ...ctx, rawBody: Buffer.from('{"id":"tampered"}') }),
      err => err.statusCode === 401
    );
    assert.throws(
      () => decryptOpenAuth(token, serverCode, { ...ctx, pathname: '/api/v1/open/notify' }),
      err => err.statusCode === 401
    );
    assert.throws(
      () => decryptOpenAuth(token, serverCode, { ...ctx, method: 'DELETE' }),
      err => err.statusCode === 401
    );

    const decoded = decryptOpenAuth(token, serverCode, ctx);
    assert.equal(decoded.version, 'v2');
    assert.equal(decoded.userKey, userKey);
  });

  it('rejects wrong server code, expired timestamps, and malformed tokens', () => {
    const token = encryptOpenAuth(userKey, serverCode);
    assert.throws(
      () => decryptOpenAuth(token, 'wrong-server-code'),
      err => err.statusCode === 401
    );

    const staleTs = Math.floor(Date.now() / 1000) - 600;
    const staleToken = encryptOpenAuth(userKey, serverCode, staleTs);
    assert.throws(
      () => decryptOpenAuth(staleToken, serverCode, { maxSkewSeconds: 300 }),
      err => err.statusCode === 401 && err.message.includes('时间戳')
    );

    assert.throws(
      () => decryptOpenAuth('v3.bad.token.format', serverCode),
      err => err.statusCode === 401
    );
  });
});
