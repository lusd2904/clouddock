import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  SlidingWindowLimiter,
  assertSafeExternalUrl,
  decryptVaultSecret,
  encryptVaultSecret,
  escapeHtml,
  escapeXml,
  extractJsonPath,
  isPrivateIP,
  normalizeHexColor,
  validateAndNormalizeIconBase64,
  validateUrlProtocol
} from '../src/security.mjs';

describe('SSRF & IP validation', () => {
  it('identifies private, loopback, link-local, CGNAT, and mapped IPv6 addresses', () => {
    for (const ip of [
      '127.0.0.1',
      '10.0.0.1',
      '100.64.0.1',
      '169.254.169.254',
      '172.16.0.1',
      '172.31.255.254',
      '192.168.1.1',
      '::1',
      'fe80::1',
      'fc00::1',
      '::ffff:127.0.0.1',
      '::ffff:7f00:1'
    ]) {
      assert.equal(isPrivateIP(ip), true, `expected private: ${ip}`);
    }

    for (const ip of ['8.8.8.8', '1.1.1.1', '172.15.0.1', '172.32.0.1', '2606:4700:4700::1111']) {
      assert.equal(isPrivateIP(ip), false, `expected public: ${ip}`);
    }
  });

  it('blocks localhost, .local, private IPs, and javascript: URLs', async () => {
    await assert.rejects(
      () => assertSafeExternalUrl('http://127.0.0.1:8080/hook'),
      err => err.statusCode === 400
    );
    await assert.rejects(
      () => assertSafeExternalUrl('http://169.254.169.254/latest/meta-data/'),
      err => err.statusCode === 400
    );
    await assert.rejects(
      () => assertSafeExternalUrl('https://nas.local/api'),
      err => err.statusCode === 400
    );
    await assert.rejects(
      () => assertSafeExternalUrl('http://1.1.1.1/test', { requireHttps: true }),
      err => err.statusCode === 400
    );
    const parsed = await assertSafeExternalUrl('https://1.1.1.1/health', { requireHttps: true });
    assert.equal(parsed.hostname, '1.1.1.1');
  });

  it('validates allowed URL protocols strictly', () => {
    assert.equal(validateUrlProtocol('example.com/a', { autoHttps: true }), 'https://example.com/a');
    assert.equal(validateUrlProtocol('clouddock://sync', { allowCloudDock: true }), 'clouddock://sync');
    assert.throws(
      () => validateUrlProtocol('javascript:alert(1)'),
      err => err.statusCode === 400
    );
    assert.throws(
      () => validateUrlProtocol('file:///etc/passwd'),
      err => err.statusCode === 400
    );
  });
});

describe('Vault AES-256-GCM encryption', () => {
  it('encrypts and decrypts secrets bound to userId and ruleId AAD', () => {
    const enc = encryptVaultSecret(7, 'rule-abc', 'MySuperSecret#99');
    assert.ok(enc.cipher && enc.iv && enc.tag);

    const ok = decryptVaultSecret(7, 'rule-abc', enc.cipher, enc.iv, enc.tag, enc.keyVersion);
    assert.deepEqual(ok, { ok: true, value: 'MySuperSecret#99' });

    // Wrong user or rule AAD must fail authentication
    const wrongUser = decryptVaultSecret(8, 'rule-abc', enc.cipher, enc.iv, enc.tag, enc.keyVersion);
    assert.equal(wrongUser.ok, false);

    const wrongRule = decryptVaultSecret(7, 'rule-other', enc.cipher, enc.iv, enc.tag, enc.keyVersion);
    assert.equal(wrongRule.ok, false);
  });
});

describe('Rate limiter, JSON path, escaping, and icon validation', () => {
  it('enforces sliding window rate limits per key', () => {
    const limiter = new SlidingWindowLimiter(2, 60_000);
    assert.equal(limiter.check('ip:1').allowed, true);
    assert.equal(limiter.check('ip:1').allowed, true);
    assert.equal(limiter.check('ip:1').allowed, false);
    assert.equal(limiter.check('ip:2').allowed, true);
  });

  it('extracts nested JSON paths while blocking prototype keys', () => {
    const sample = { data: { metrics: { score: 98 } } };
    assert.equal(extractJsonPath(sample, 'data.metrics.score'), 98);
    assert.equal(extractJsonPath(sample, '__proto__.toString'), undefined);
    assert.equal(extractJsonPath(sample, 'constructor.prototype'), undefined);
  });

  it('escapes HTML/XML and normalizes hex colors', () => {
    assert.equal(escapeHtml('<script>"x"</script>'), '&lt;script&gt;&quot;x&quot;&lt;/script&gt;');
    assert.equal(escapeXml("a&b'c"), 'a&amp;b&apos;c');
    assert.equal(normalizeHexColor('10B981'), '#10B981');
    assert.equal(normalizeHexColor('not-a-color'), '#0284C7');
  });

  it('validates real PNG icon magic and 1:1 dimensions while rejecting fake payloads', () => {
    // Minimal 32-byte buffer starting with valid PNG signature + IHDR width=256 height=256
    const png = Buffer.alloc(40);
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(png, 0);
    png.writeUInt32BE(256, 16);
    png.writeUInt32BE(256, 20);
    const out = validateAndNormalizeIconBase64(png.toString('base64'));
    assert.ok(out.startsWith('data:image/png;base64,'));

    // Non-square PNG must be rejected
    png.writeUInt32BE(400, 16);
    png.writeUInt32BE(200, 20);
    assert.throws(
      () => validateAndNormalizeIconBase64(png.toString('base64')),
      err => err.statusCode === 400
    );

    // Random text disguised as data:image/png must be rejected
    assert.throws(
      () => validateAndNormalizeIconBase64('data:image/png;base64,' + Buffer.from('A'.repeat(64)).toString('base64')),
      err => err.statusCode === 400
    );
  });
});
