import mysql from 'mysql2/promise';
import crypto from 'node:crypto';
import { hashPassword } from './auth.mjs';

export function generateUserKey() {
  return `cdk_${crypto.randomBytes(16).toString('hex')}`;
}

export function generateServerCode() {
  return `cdsec_${crypto.randomBytes(24).toString('hex')}`;
}

const MYSQL_HOST = process.env.MYSQL_HOST || '127.0.0.1';
const MYSQL_PORT = Number(process.env.MYSQL_PORT || 3306);
const MYSQL_USER = process.env.MYSQL_USER || 'root';
const MYSQL_PASSWORD = process.env.MYSQL_PASSWORD || '';
const MYSQL_DATABASE = process.env.MYSQL_DATABASE || 'clouddock';

let pool = null;

function validateDatabaseName(dbName) {
  if (!/^[a-zA-Z0-9_]+$/.test(String(dbName || ''))) {
    throw new Error(`MYSQL_DATABASE 配置不合法（仅允许字母、数字与下划线）：${dbName}`);
  }
}

export function getPool() {
  if (!pool) {
    throw new Error('MySQL 连接池尚未初始化');
  }
  return pool;
}

export async function closeDatabase() {
  if (pool) {
    const p = pool;
    pool = null;
    await p.end();
  }
}

async function waitForMySQL(retries = 25, delayMs = 1500) {
  validateDatabaseName(MYSQL_DATABASE);
  let lastErr = null;
  for (let i = 0; i < retries; i++) {
    try {
      const conn = await mysql.createConnection({
        host: MYSQL_HOST,
        port: MYSQL_PORT,
        user: MYSQL_USER,
        password: MYSQL_PASSWORD,
        database: MYSQL_DATABASE,
        charset: 'utf8mb4',
        connectTimeout: 10000,
        allowPublicKeyRetrieval: true
      });
      await conn.query('SELECT 1');
      await conn.end();
      return;
    } catch (err) {
      if (err && err.code === 'ER_BAD_DB_ERROR') {
        try {
          const rootConn = await mysql.createConnection({
            host: MYSQL_HOST,
            port: MYSQL_PORT,
            user: MYSQL_USER,
            password: MYSQL_PASSWORD,
            charset: 'utf8mb4',
            connectTimeout: 10000,
            allowPublicKeyRetrieval: true
          });
          await rootConn.query(`CREATE DATABASE IF NOT EXISTS \`${MYSQL_DATABASE}\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci`);
          await rootConn.end();
          return;
        } catch (createErr) {
          lastErr = createErr;
        }
      } else {
        lastErr = err;
      }
      console.log(`[CloudDockServer] waiting for MySQL (${MYSQL_HOST}:${MYSQL_PORT}) attempt ${i + 1}/${retries}: ${lastErr.message}`);
      await new Promise(r => setTimeout(r, delayMs));
    }
  }
  throw lastErr || new Error('连接 MySQL 超时');
}

async function ensureColumn(tableName, columnName, columnDef) {
  const [rows] = await pool.query(
    `SELECT COUNT(*) AS cnt
     FROM INFORMATION_SCHEMA.COLUMNS
     WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ? AND COLUMN_NAME = ?`,
    [MYSQL_DATABASE, tableName, columnName]
  );
  if (Number(rows[0].cnt) === 0) {
    await pool.query(`ALTER TABLE \`${tableName}\` ADD COLUMN \`${columnName}\` ${columnDef}`);
  }
}

async function ensureIndex(tableName, indexName, columnsSql) {
  const [rows] = await pool.query(
    `SELECT COUNT(*) AS cnt
     FROM INFORMATION_SCHEMA.STATISTICS
     WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ? AND INDEX_NAME = ?`,
    [MYSQL_DATABASE, tableName, indexName]
  );
  if (Number(rows[0].cnt) === 0) {
    await pool.query(`ALTER TABLE \`${tableName}\` ADD INDEX \`${indexName}\` (${columnsSql})`);
  }
}

export async function initDatabase() {
  await waitForMySQL();

  pool = mysql.createPool({
    host: MYSQL_HOST,
    port: MYSQL_PORT,
    user: MYSQL_USER,
    password: MYSQL_PASSWORD,
    database: MYSQL_DATABASE,
    charset: 'utf8mb4',
    allowPublicKeyRetrieval: true,
    waitForConnections: true,
    connectionLimit: 12,
    queueLimit: 0,
    enableKeepAlive: true,
    keepAliveInitialDelay: 10000,
    connectTimeout: 10000,
    timezone: 'Z'
  });

  // 1. 系统配置表（存放数据库随机生成的服务端固定加密 Code）
  await pool.query(`
    CREATE TABLE IF NOT EXISTS system_config (
      cfg_key VARCHAR(64) PRIMARY KEY,
      cfg_value TEXT NOT NULL,
      updated_at DATETIME NOT NULL
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  // 2. 用户表（账户体系 + 角色权限 + 禁用态 + 令牌版本 + 唯一加密推送 user_key）
  await pool.query(`
    CREATE TABLE IF NOT EXISTS users (
      id VARCHAR(64) PRIMARY KEY,
      username VARCHAR(64) NOT NULL UNIQUE,
      display_name VARCHAR(120) NOT NULL,
      password_hash VARCHAR(255) NOT NULL,
      role ENUM('admin', 'member') NOT NULL DEFAULT 'member',
      status ENUM('active', 'disabled') NOT NULL DEFAULT 'active',
      token_version INT NOT NULL DEFAULT 1,
      push_key VARCHAR(128) UNIQUE,
      bark_url VARCHAR(512) DEFAULT '',
      created_at DATETIME NOT NULL,
      updated_at DATETIME NOT NULL
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);
  await ensureColumn('users', 'token_version', 'INT NOT NULL DEFAULT 1');

  // 3. 设备绑定与 UDID 采集表
  await pool.query(`
    CREATE TABLE IF NOT EXISTS devices (
      device_id VARCHAR(96) PRIMARY KEY,
      user_id VARCHAR(64) NULL,
      device_name VARCHAR(128) NOT NULL DEFAULT 'iPhone',
      model VARCHAR(64) DEFAULT '',
      os_version VARCHAR(32) DEFAULT '',
      app_version VARCHAR(32) DEFAULT '',
      udid VARCHAR(96) DEFAULT '',
      last_seen_at DATETIME NOT NULL,
      INDEX idx_devices_user (user_id),
      CONSTRAINT fk_devices_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE SET NULL
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  // 4. 云端应用配置表（含桌面顺序、底部 Dock 固定状态、生物锁、隐私隐藏与 UA）
  await pool.query(`
    CREATE TABLE IF NOT EXISTS apps (
      id VARCHAR(96) PRIMARY KEY,
      owner_user_id VARCHAR(64) NULL,
      scope ENUM('global', 'user') NOT NULL DEFAULT 'user',
      name VARCHAR(120) NOT NULL,
      subtitle VARCHAR(255) DEFAULT '',
      entry_url VARCHAR(1024) NOT NULL,
      lan_url VARCHAR(1024) DEFAULT '',
      icon_url VARCHAR(1024) DEFAULT '',
      icon_data LONGTEXT NULL,
      symbol_name VARCHAR(120) DEFAULT 'cloud.fill',
      accent_hex VARCHAR(16) DEFAULT '#0284C7',
      category VARCHAR(64) DEFAULT '自有平台',
      sort_order INT NOT NULL DEFAULT 0,
      is_pinned TINYINT(1) NOT NULL DEFAULT 0,
      sso_group VARCHAR(64) DEFAULT '',
      bottom_bar_mode VARCHAR(24) DEFAULT 'dock',
      enable_bridge TINYINT(1) NOT NULL DEFAULT 1,
      allow_insecure_tls TINYINT(1) NOT NULL DEFAULT 0,
      keep_alive TINYINT(1) NOT NULL DEFAULT 1,
      offline_zip_url VARCHAR(1024) DEFAULT '',
      offline_sha256 VARCHAR(128) DEFAULT '',
      offline_version VARCHAR(32) DEFAULT '',
      app_kind VARCHAR(16) NOT NULL DEFAULT 'web',
      sdui_schema_json LONGTEXT DEFAULT NULL,
      declared_permissions_json TEXT DEFAULT NULL,
      require_lock TINYINT(1) NOT NULL DEFAULT 0,
      is_hidden TINYINT(1) NOT NULL DEFAULT 0,
      user_agent VARCHAR(255) DEFAULT '',
      edge_swipe_back TINYINT(1) NOT NULL DEFAULT 1,
      updated_at DATETIME NOT NULL,
      INDEX idx_apps_owner (owner_user_id),
      INDEX idx_apps_scope (scope)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);
  await ensureColumn('apps', 'require_lock', 'TINYINT(1) NOT NULL DEFAULT 0');
  await ensureColumn('apps', 'is_hidden', 'TINYINT(1) NOT NULL DEFAULT 0');
  await ensureColumn('apps', 'user_agent', "VARCHAR(255) DEFAULT ''");
  await ensureColumn('apps', 'edge_swipe_back', 'TINYINT(1) NOT NULL DEFAULT 1');
  await ensureColumn('apps', 'app_kind', "VARCHAR(16) NOT NULL DEFAULT 'web'");
  await ensureColumn('apps', 'sdui_schema_json', 'LONGTEXT DEFAULT NULL');
  await ensureColumn('apps', 'declared_permissions_json', 'TEXT DEFAULT NULL');
  await ensureColumn('apps', 'offline_sha256', "VARCHAR(128) DEFAULT ''");
  await ensureColumn('apps', 'offline_version', "VARCHAR(32) DEFAULT ''");

  // 5. 桌面排版同步表
  await pool.query(`
    CREATE TABLE IF NOT EXISTS desktop_layouts (
      user_id VARCHAR(64) PRIMARY KEY,
      layout_json LONGTEXT NOT NULL,
      updated_at DATETIME NOT NULL,
      CONSTRAINT fk_layout_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  // 6. 消息中心表（类 Bark 通用提醒）
  await pool.query(`
    CREATE TABLE IF NOT EXISTS messages (
      id BIGINT AUTO_INCREMENT PRIMARY KEY,
      user_id VARCHAR(64) NOT NULL,
      title VARCHAR(200) NOT NULL,
      body TEXT NOT NULL,
      msg_group VARCHAR(64) NOT NULL DEFAULT '默认通知',
      level ENUM('info', 'warn', 'critical') NOT NULL DEFAULT 'info',
      jump_url VARCHAR(1024) DEFAULT '',
      icon_url VARCHAR(1024) DEFAULT '',
      sound VARCHAR(64) DEFAULT 'default',
      extra_json TEXT NULL,
      is_read TINYINT(1) NOT NULL DEFAULT 0,
      created_at DATETIME NOT NULL,
      INDEX idx_msg_user_time (user_id, id DESC),
      CONSTRAINT fk_msg_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  // 7. 实时/离线推送事件队列
  await pool.query(`
    CREATE TABLE IF NOT EXISTS push_events (
      id BIGINT AUTO_INCREMENT PRIMARY KEY,
      target_user_id VARCHAR(64) NULL,
      event_type VARCHAR(32) NOT NULL,
      ref_id VARCHAR(96) NOT NULL,
      payload_json LONGTEXT NOT NULL,
      message VARCHAR(512) DEFAULT '',
      created_by VARCHAR(96) DEFAULT '',
      created_at DATETIME NOT NULL,
      INDEX idx_push_user_id (target_user_id, id),
      INDEX idx_push_created_at (created_at)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);
  await ensureIndex('push_events', 'idx_push_created_at', 'created_at');

  // 8. 已签名 IPA 安装包托管表（OTA 无线安装）
  await pool.query(`
    CREATE TABLE IF NOT EXISTS releases (
      id INT AUTO_INCREMENT PRIMARY KEY,
      app_name VARCHAR(100) NOT NULL DEFAULT '云壳',
      bundle_id VARCHAR(128) NOT NULL DEFAULT 'io.clouddock.app',
      version VARCHAR(32) NOT NULL,
      build_number VARCHAR(32) NOT NULL,
      filename VARCHAR(255) NOT NULL,
      size_bytes BIGINT NOT NULL,
      sha256 VARCHAR(64) NOT NULL,
      changelog TEXT NULL,
      signing_note VARCHAR(255) DEFAULT '',
      created_at DATETIME NOT NULL
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  // 9. 用户级加密自动登录规则表
  await pool.query(`
    CREATE TABLE IF NOT EXISTS user_auto_login_rules (
      id VARCHAR(96) PRIMARY KEY,
      user_id VARCHAR(64) NOT NULL,
      site_name VARCHAR(120) NOT NULL,
      site_url VARCHAR(1024) NOT NULL,
      username VARCHAR(255) NOT NULL DEFAULT '',
      secret_cipher TEXT NULL,
      secret_iv VARCHAR(48) DEFAULT '',
      secret_tag VARCHAR(48) DEFAULT '',
      key_version SMALLINT NOT NULL DEFAULT 1,
      auto_submit TINYINT(1) NOT NULL DEFAULT 1,
      require_biometrics TINYINT(1) NOT NULL DEFAULT 0,
      is_enabled TINYINT(1) NOT NULL DEFAULT 1,
      user_selector VARCHAR(255) DEFAULT '',
      pass_selector VARCHAR(255) DEFAULT '',
      submit_selector VARCHAR(255) DEFAULT '',
      updated_at DATETIME NOT NULL,
      INDEX idx_autologin_user (user_id),
      CONSTRAINT fk_autologin_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);
  await ensureColumn('user_auto_login_rules', 'key_version', 'SMALLINT NOT NULL DEFAULT 1');

  // 10. 自定义小组件引擎表
  await pool.query(`
    CREATE TABLE IF NOT EXISTS user_widgets (
      id VARCHAR(80) PRIMARY KEY,
      user_id VARCHAR(64) NOT NULL,
      scope VARCHAR(16) NOT NULL DEFAULT 'user',
      app_id VARCHAR(80) DEFAULT NULL,
      title VARCHAR(80) NOT NULL,
      subtitle VARCHAR(140) DEFAULT '',
      template VARCHAR(32) NOT NULL DEFAULT 'metric',
      size VARCHAR(16) NOT NULL DEFAULT 'medium',
      accent_hex VARCHAR(16) DEFAULT '#0284C7',
      source_mode VARCHAR(16) NOT NULL DEFAULT 'push',
      data_url TEXT,
      refresh_seconds INT NOT NULL DEFAULT 300,
      payload_json LONGTEXT NOT NULL,
      sort_order INT NOT NULL DEFAULT 0,
      is_enabled TINYINT(1) NOT NULL DEFAULT 1,
      updated_at DATETIME NOT NULL,
      INDEX idx_widgets_user (user_id, sort_order)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  // 11. 按站点 Userscript / 自定义 CSS 表
  await pool.query(`
    CREATE TABLE IF NOT EXISTS user_scripts (
      id VARCHAR(96) PRIMARY KEY,
      user_id VARCHAR(64) NOT NULL,
      name VARCHAR(120) NOT NULL,
      match_pattern VARCHAR(255) NOT NULL,
      js_code MEDIUMTEXT,
      css_code MEDIUMTEXT,
      run_at VARCHAR(16) NOT NULL DEFAULT 'end',
      is_enabled TINYINT(1) NOT NULL DEFAULT 1,
      updated_at DATETIME NOT NULL,
      INDEX idx_scripts_user (user_id),
      CONSTRAINT fk_scripts_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  // 12. 原生运维 Webhook 快捷动作表
  await pool.query(`
    CREATE TABLE IF NOT EXISTS user_actions (
      id VARCHAR(96) PRIMARY KEY,
      user_id VARCHAR(64) NOT NULL,
      name VARCHAR(120) NOT NULL,
      subtitle VARCHAR(255) DEFAULT '',
      icon VARCHAR(80) DEFAULT 'bolt.fill',
      accent_hex VARCHAR(16) DEFAULT '#0284C7',
      method VARCHAR(16) NOT NULL DEFAULT 'POST',
      url TEXT NOT NULL,
      headers_enc TEXT,
      body_template TEXT,
      require_confirm TINYINT(1) NOT NULL DEFAULT 1,
      require_biometrics TINYINT(1) NOT NULL DEFAULT 0,
      extract_path VARCHAR(120) DEFAULT '',
      sort_order INT NOT NULL DEFAULT 0,
      updated_at DATETIME NOT NULL,
      INDEX idx_actions_user (user_id, sort_order),
      CONSTRAINT fk_actions_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  // 13. 跨端云翼剪贴板 / 闪念暂存箱表
  await pool.query(`
    CREATE TABLE IF NOT EXISTS user_clips (
      id VARCHAR(96) PRIMARY KEY,
      user_id VARCHAR(64) NOT NULL,
      title VARCHAR(160) NOT NULL DEFAULT '',
      content MEDIUMTEXT NOT NULL,
      kind VARCHAR(16) NOT NULL DEFAULT 'text',
      source_app VARCHAR(80) DEFAULT '',
      is_pinned TINYINT(1) NOT NULL DEFAULT 0,
      created_at DATETIME NOT NULL,
      updated_at DATETIME NOT NULL,
      INDEX idx_clips_user (user_id, is_pinned DESC, updated_at DESC),
      CONSTRAINT fk_clips_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  // 14. CloudFlow 端云自动化流表
  await pool.query(`
    CREATE TABLE IF NOT EXISTS user_flows (
      id VARCHAR(80) PRIMARY KEY,
      user_id VARCHAR(64) NOT NULL,
      name VARCHAR(100) NOT NULL,
      description VARCHAR(240) DEFAULT '',
      trigger_type VARCHAR(24) NOT NULL,
      trigger_config_json TEXT NOT NULL,
      actions_json LONGTEXT NOT NULL,
      hook_token VARCHAR(64) DEFAULT NULL,
      cooldown_seconds INT NOT NULL DEFAULT 15,
      is_enabled TINYINT(1) NOT NULL DEFAULT 1,
      last_run_at DATETIME DEFAULT NULL,
      run_count INT NOT NULL DEFAULT 0,
      created_at DATETIME NOT NULL,
      updated_at DATETIME NOT NULL,
      INDEX idx_flows_user (user_id),
      UNIQUE KEY uniq_flow_hook (hook_token)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  // 15. CloudFlow 自动化流执行历史表（自动保留最近 500 条）
  await pool.query(`
    CREATE TABLE IF NOT EXISTS flow_runs (
      id BIGINT AUTO_INCREMENT PRIMARY KEY,
      flow_id VARCHAR(80) NOT NULL,
      user_id VARCHAR(64) NOT NULL,
      trigger_source VARCHAR(32) NOT NULL,
      status VARCHAR(16) NOT NULL,
      summary TEXT,
      duration_ms INT NOT NULL DEFAULT 0,
      created_at DATETIME NOT NULL,
      INDEX idx_flow_runs_flow (flow_id, created_at)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  // 16. Circle Store 私有小程序/插件/SDUI 复合包市场表
  await pool.query(`
    CREATE TABLE IF NOT EXISTS store_packages (
      id VARCHAR(80) PRIMARY KEY,
      author_user_id VARCHAR(64) NOT NULL,
      author_name VARCHAR(80) NOT NULL,
      name VARCHAR(80) NOT NULL,
      subtitle VARCHAR(200) DEFAULT '',
      description TEXT,
      category VARCHAR(40) DEFAULT '工具',
      package_kind VARCHAR(24) NOT NULL DEFAULT 'miniapp',
      version VARCHAR(32) NOT NULL DEFAULT '1.0.0',
      visibility VARCHAR(16) NOT NULL DEFAULT 'circle',
      icon_symbol VARCHAR(64) DEFAULT 'cube.box.fill',
      accent_hex VARCHAR(16) DEFAULT '#0284C7',
      permissions_json TEXT,
      zip_filename VARCHAR(200) DEFAULT '',
      zip_sha256 VARCHAR(128) DEFAULT '',
      zip_size_bytes BIGINT NOT NULL DEFAULT 0,
      manifest_json LONGTEXT NOT NULL,
      install_count INT NOT NULL DEFAULT 0,
      changelog TEXT,
      created_at DATETIME NOT NULL,
      updated_at DATETIME NOT NULL,
      INDEX idx_store_vis (visibility, updated_at)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  `);

  await seedInitialData();
  return pool;
}

async function seedInitialData() {
  const now = new Date();

  // 1. 初始化数据库随机生成的服务端固定 Code
  const [cfgRows] = await pool.query("SELECT cfg_value FROM system_config WHERE cfg_key = 'server_code'");
  if (cfgRows.length === 0) {
    const initialCode = (process.env.INITIAL_SERVER_CODE || '').trim() || generateServerCode();
    await pool.query(
      "INSERT INTO system_config (cfg_key, cfg_value, updated_at) VALUES ('server_code', ?, ?)",
      [initialCode, now]
    );
    console.log('[CloudDockServer] 已在 MySQL 中随机生成初始服务端固定加密 Code（请以管理员登录查看）');
  }

  // 2. 初始化管理员账号
  const [uRows] = await pool.query('SELECT COUNT(*) AS cnt FROM users');
  if (Number(uRows[0].cnt) === 0) {
    const adminUser = (process.env.ADMIN_USERNAME || 'admin').trim();
    const envPass = (process.env.ADMIN_PASSWORD || '').trim();
    const adminPass = envPass || crypto.randomBytes(12).toString('base64url');
    const adminKey = (process.env.ADMIN_PUSH_KEY || '').trim() || generateUserKey();
    await pool.query(
      `INSERT INTO users (id, username, display_name, password_hash, role, status, token_version, push_key, bark_url, created_at, updated_at)
       VALUES ('user_admin', ?, '超级管理员', ?, 'admin', 'active', 1, ?, ?, ?, ?)`,
      [adminUser, hashPassword(adminPass), adminKey, process.env.BARK_PUSH_URL || '', now, now]
    );
    if (!envPass) {
      console.log(`[CloudDockServer] 未配置 ADMIN_PASSWORD，已为初始管理员 ${adminUser} 生成一次性随机密码: ${adminPass} （仅本次打印，请登录后尽快修改）`);
    }
  }

  // 3. 开源版首次启动保持 apps 表干净，由管理员或用户在控制中心 / 开放接口按需添加或推送应用
}

export async function getServerCode() {
  const [rows] = await pool.query("SELECT cfg_value, updated_at FROM system_config WHERE cfg_key = 'server_code'");
  if (rows.length > 0) {
    return {
      code: rows[0].cfg_value,
      updatedAt: new Date(rows[0].updated_at).toISOString()
    };
  }
  const code = generateServerCode();
  const now = new Date();
  await pool.query(
    "INSERT INTO system_config (cfg_key, cfg_value, updated_at) VALUES ('server_code', ?, ?)",
    [code, now]
  );
  return { code, updatedAt: now.toISOString() };
}

export async function updateServerCode(newCode) {
  const cleaned = String(newCode || '').trim() || generateServerCode();
  if (cleaned.length < 12) {
    throw new Error('服务端固定 Code 长度不能少于 12 位');
  }
  const now = new Date();
  await pool.query(
    `INSERT INTO system_config (cfg_key, cfg_value, updated_at) VALUES ('server_code', ?, ?)
     ON DUPLICATE KEY UPDATE cfg_value = VALUES(cfg_value), updated_at = VALUES(updated_at)`,
    [cleaned, now]
  );
  return { code: cleaned, updatedAt: now.toISOString() };
}

export function serializeAppRow(row, baseUrl = '') {
  const iconDataUrl = row.icon_data && baseUrl
    ? `${baseUrl.replace(/\/+$/, '')}/api/public/app-icon/${encodeURIComponent(row.id)}`
    : null;
  let sduiSchema = null;
  if (row.sdui_schema_json) {
    try {
      const parsed = JSON.parse(row.sdui_schema_json);
      if (parsed && typeof parsed === 'object') sduiSchema = parsed;
    } catch {
      sduiSchema = null;
    }
  }
  let permissions = [];
  if (row.declared_permissions_json) {
    try {
      const parsed = JSON.parse(row.declared_permissions_json);
      if (Array.isArray(parsed)) {
        permissions = parsed.map(x => String(x || '').trim()).filter(Boolean);
      }
    } catch {
      permissions = [];
    }
  }
  return {
    id: row.id,
    ownerUserId: row.owner_user_id || null,
    scope: row.scope,
    name: row.name,
    subtitle: row.subtitle || '',
    entry: row.entry_url,
    lanEntry: row.lan_url || null,
    icon: row.icon_url || iconDataUrl || null,
    symbol: row.symbol_name || 'cloud.fill',
    themeColor: row.accent_hex || '#0284C7',
    category: row.category || '自有平台',
    sortOrder: Number(row.sort_order ?? 0),
    pinned: Boolean(row.is_pinned),
    ssoGroup: row.sso_group || null,
    bottomBarMode: row.bottom_bar_mode || 'dock',
    enableBridge: Boolean(row.enable_bridge),
    allowInsecureTLS: Boolean(row.allow_insecure_tls),
    keepAlive: Boolean(row.keep_alive),
    offlineZipUrl: row.offline_zip_url || null,
    offlineSha256: row.offline_sha256 || '',
    offlineVersion: row.offline_version || '',
    appKind: row.app_kind || 'web',
    sduiSchema,
    permissions,
    requireLock: Boolean(row.require_lock),
    isHidden: Boolean(row.is_hidden),
    userAgent: row.user_agent || '',
    edgeSwipeBack: row.edge_swipe_back === undefined || row.edge_swipe_back === null ? true : Boolean(row.edge_swipe_back),
    updatedAt: row.updated_at ? new Date(row.updated_at).toISOString() : new Date().toISOString()
  };
}

export function serializeUserRow(row) {
  return {
    id: row.id,
    username: row.username,
    displayName: row.display_name,
    role: row.role,
    status: row.status || 'active',
    barkUrl: row.bark_url || '',
    pushKey: row.push_key || '',
    createdAt: row.created_at ? new Date(row.created_at).toISOString() : ''
  };
}

export function serializeMessageRow(row) {
  let extra = null;
  if (row.extra_json) {
    try { extra = JSON.parse(row.extra_json); } catch { extra = null; }
  }
  return {
    id: Number(row.id),
    userId: row.user_id,
    title: row.title,
    body: row.body,
    group: row.msg_group || '默认通知',
    level: row.level || 'info',
    jumpUrl: row.jump_url || '',
    iconUrl: row.icon_url || '',
    sound: row.sound || 'default',
    extra,
    isRead: Boolean(row.is_read),
    createdAt: row.created_at ? new Date(row.created_at).toISOString() : new Date().toISOString()
  };
}

export function serializeWidgetRow(row) {
  let payload = {};
  if (row.payload_json) {
    try { payload = JSON.parse(row.payload_json); } catch { payload = {}; }
  }
  return {
    id: row.id,
    userId: row.user_id,
    scope: row.scope || 'user',
    appId: row.app_id || null,
    title: row.title,
    subtitle: row.subtitle || '',
    template: row.template || 'metric',
    size: row.size || 'medium',
    accentHex: row.accent_hex || '#0284C7',
    sourceMode: row.source_mode || 'push',
    dataUrl: row.data_url || '',
    refreshSeconds: Number(row.refresh_seconds ?? 300),
    payload,
    sortOrder: Number(row.sort_order ?? 0),
    isEnabled: Boolean(row.is_enabled),
    updatedAt: row.updated_at ? new Date(row.updated_at).toISOString() : new Date().toISOString()
  };
}

export function serializeScriptRow(row) {
  return {
    id: row.id,
    userId: row.user_id,
    name: row.name,
    matchPattern: row.match_pattern,
    jsCode: row.js_code || '',
    cssCode: row.css_code || '',
    runAt: row.run_at || 'end',
    isEnabled: Boolean(row.is_enabled),
    updatedAt: row.updated_at ? new Date(row.updated_at).toISOString() : new Date().toISOString()
  };
}

export function serializeActionRow(row) {
  let hasHeaders = false;
  let headerKeys = [];
  if (row.headers_enc) {
    try {
      const parsed = JSON.parse(row.headers_enc);
      if (parsed && parsed.cipher) {
        hasHeaders = true;
        if (Array.isArray(parsed.keys)) headerKeys = parsed.keys;
      }
    } catch {
      hasHeaders = true;
    }
  }
  return {
    id: row.id,
    userId: row.user_id,
    name: row.name,
    subtitle: row.subtitle || '',
    icon: row.icon || 'bolt.fill',
    accentHex: row.accent_hex || '#0284C7',
    method: row.method || 'POST',
    url: row.url,
    hasHeaders,
    headerKeys,
    bodyTemplate: row.body_template || '',
    requireConfirm: Boolean(row.require_confirm),
    requireBiometrics: Boolean(row.require_biometrics),
    extractPath: row.extract_path || '',
    sortOrder: Number(row.sort_order ?? 0),
    updatedAt: row.updated_at ? new Date(row.updated_at).toISOString() : new Date().toISOString()
  };
}

export function serializeClipRow(row) {
  return {
    id: row.id,
    userId: row.user_id,
    title: row.title || '',
    content: row.content || '',
    kind: row.kind || 'text',
    sourceApp: row.source_app || '',
    isPinned: Boolean(row.is_pinned),
    createdAt: row.created_at ? new Date(row.created_at).toISOString() : new Date().toISOString(),
    updatedAt: row.updated_at ? new Date(row.updated_at).toISOString() : new Date().toISOString()
  };
}

export function serializeFlowRow(row, baseUrl = '') {
  let triggerConfig = {};
  if (row.trigger_config_json) {
    try {
      const parsed = JSON.parse(row.trigger_config_json);
      if (parsed && typeof parsed === 'object') triggerConfig = parsed;
    } catch {
      triggerConfig = {};
    }
  }
  let actions = [];
  if (row.actions_json) {
    try {
      const parsed = JSON.parse(row.actions_json);
      if (Array.isArray(parsed)) actions = parsed;
    } catch {
      actions = [];
    }
  }
  const hookToken = row.hook_token || null;
  const hookUrl = hookToken && baseUrl
    ? `${baseUrl.replace(/\/+$/, '')}/api/v1/flow-hook/${encodeURIComponent(hookToken)}`
    : null;
  return {
    id: row.id,
    userId: row.user_id,
    name: row.name,
    description: row.description || '',
    triggerType: row.trigger_type,
    triggerConfig,
    actions,
    hookToken,
    hookUrl,
    cooldownSeconds: Number(row.cooldown_seconds ?? 15),
    isEnabled: Boolean(row.is_enabled),
    lastRunAt: row.last_run_at ? new Date(row.last_run_at).toISOString() : null,
    runCount: Number(row.run_count ?? 0),
    createdAt: row.created_at ? new Date(row.created_at).toISOString() : new Date().toISOString(),
    updatedAt: row.updated_at ? new Date(row.updated_at).toISOString() : new Date().toISOString()
  };
}

export function serializeFlowRunRow(row) {
  return {
    id: Number(row.id),
    flowId: row.flow_id,
    userId: row.user_id,
    triggerSource: row.trigger_source,
    status: row.status,
    summary: row.summary || '',
    durationMs: Number(row.duration_ms ?? 0),
    createdAt: row.created_at ? new Date(row.created_at).toISOString() : new Date().toISOString()
  };
}

export function serializeStorePackageRow(row, baseUrl = '') {
  let permissions = [];
  if (row.permissions_json) {
    try {
      const parsed = JSON.parse(row.permissions_json);
      if (Array.isArray(parsed)) {
        permissions = parsed.map(x => String(x || '').trim()).filter(Boolean);
      }
    } catch {
      permissions = [];
    }
  }
  let manifest = {};
  if (row.manifest_json) {
    try {
      const parsed = JSON.parse(row.manifest_json);
      if (parsed && typeof parsed === 'object') manifest = parsed;
    } catch {
      manifest = {};
    }
  }
  const zipFilename = row.zip_filename || '';
  const zipUrl = zipFilename && baseUrl
    ? `${baseUrl.replace(/\/+$/, '')}/store-zips/${encodeURIComponent(zipFilename)}`
    : '';
  return {
    id: row.id,
    authorUserId: row.author_user_id,
    authorName: row.author_name,
    name: row.name,
    subtitle: row.subtitle || '',
    description: row.description || '',
    category: row.category || '工具',
    packageKind: row.package_kind || 'miniapp',
    version: row.version || '1.0.0',
    visibility: row.visibility || 'circle',
    iconSymbol: row.icon_symbol || 'cube.box.fill',
    accentHex: row.accent_hex || '#0284C7',
    permissions,
    zipFilename,
    zipSha256: row.zip_sha256 || '',
    zipSizeBytes: Number(row.zip_size_bytes ?? 0),
    zipUrl,
    manifest,
    installCount: Number(row.install_count ?? 0),
    changelog: row.changelog || '',
    createdAt: row.created_at ? new Date(row.created_at).toISOString() : new Date().toISOString(),
    updatedAt: row.updated_at ? new Date(row.updated_at).toISOString() : new Date().toISOString()
  };
}
