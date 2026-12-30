import crypto from 'node:crypto';
import { createHttpError } from './auth.mjs';

export const VALID_TRIGGER_TYPES = new Set(['on_message', 'cron', 'webhook', 'manual']);
export const SERVER_ACTION_TYPES = new Set(['call_webhook', 'ai_summarize', 'push_widget', 'send_notify']);
export const CLIENT_ACTION_TYPES = new Set(['tts_speak', 'add_calendar', 'open_app']);
export const VALID_ACTION_TYPES = new Set([...SERVER_ACTION_TYPES, ...CLIENT_ACTION_TYPES]);
export const MAX_FLOW_DEPTH = 3;
export const MAX_FLOW_RUNS_KEEP = 500;

function parseBool(val, defaultVal = true) {
  if (val === undefined || val === null || val === '') return defaultVal;
  if (typeof val === 'boolean') return val;
  const s = String(val).trim().toLowerCase();
  return s === '1' || s === 'true' || s === 'yes' || s === 'on';
}

// ========= 简易 5 段 Cron 表达式解析与匹配器 =========
// 格式：minute(0-59) hour(0-23) dayOfMonth(1-31) month(1-12) dayOfWeek(0-6, 7=0)
function parseCronPart(part, min, max, isDow = false) {
  const token = String(part || '').trim();
  if (!token) return null;
  const items = token.split(',');
  const values = new Set();

  const normalizeDow = v => (isDow && v === 7 ? 0 : v);

  for (const rawItem of items) {
    const item = rawItem.trim();
    if (!item) return null;

    const stepSplit = item.split('/');
    if (stepSplit.length > 2) return null;
    const rangePart = stepSplit[0];
    let step = 1;
    if (stepSplit.length === 2) {
      if (!/^\d+$/.test(stepSplit[1])) return null;
      step = Number(stepSplit[1]);
      if (!Number.isInteger(step) || step <= 0) return null;
    }

    let start = min;
    let end = max;
    if (rangePart === '*') {
      start = min;
      end = max;
    } else if (rangePart.includes('-')) {
      const [aStr, bStr] = rangePart.split('-');
      if (!/^\d+$/.test(aStr) || !/^\d+$/.test(bStr)) return null;
      start = Number(aStr);
      end = Number(bStr);
      const maxAllowed = isDow ? 7 : max;
      if (start < min || end > maxAllowed || start > end) return null;
    } else {
      if (!/^\d+$/.test(rangePart)) return null;
      const single = Number(rangePart);
      const maxAllowed = isDow ? 7 : max;
      if (single < min || single > maxAllowed) return null;
      if (stepSplit.length === 2) {
        start = single;
        end = max;
      } else {
        values.add(normalizeDow(single));
        continue;
      }
    }

    for (let v = start; v <= end; v += step) {
      values.add(normalizeDow(v));
    }
  }

  return values.size > 0 ? values : null;
}

export function parseCronExpression(expr) {
  const parts = String(expr || '').trim().split(/\s+/).filter(Boolean);
  if (parts.length !== 5) return null;
  const minutes = parseCronPart(parts[0], 0, 59, false);
  const hours = parseCronPart(parts[1], 0, 23, false);
  const daysOfMonth = parseCronPart(parts[2], 1, 31, false);
  const months = parseCronPart(parts[3], 1, 12, false);
  const daysOfWeek = parseCronPart(parts[4], 0, 6, true);
  if (!minutes || !hours || !daysOfMonth || !months || !daysOfWeek) return null;
  return {
    minutes,
    hours,
    daysOfMonth,
    months,
    daysOfWeek,
    domWildcard: parts[2] === '*',
    dowWildcard: parts[4] === '*'
  };
}

export function isValidCron(expr) {
  return parseCronExpression(expr) !== null;
}

export function matchesCron(expr, date = new Date()) {
  const parsed = parseCronExpression(expr);
  if (!parsed) return false;
  const minute = date.getMinutes();
  const hour = date.getHours();
  const dom = date.getDate();
  const month = date.getMonth() + 1;
  const dow = date.getDay();

  if (!parsed.minutes.has(minute)) return false;
  if (!parsed.hours.has(hour)) return false;
  if (!parsed.months.has(month)) return false;

  // 标准 Vixie Cron 语义：若日与周都非 *，满足其一即可；否则两者都需满足
  if (!parsed.domWildcard && !parsed.dowWildcard) {
    return parsed.daysOfMonth.has(dom) || parsed.daysOfWeek.has(dow);
  }
  return parsed.daysOfMonth.has(dom) && parsed.daysOfWeek.has(dow);
}

// ========= 模板变量渲染（支持 {{title}} / {{body}} / {{group}} / {{prev.summary}} / {{input.xxx}}）=========
function lookupTemplatePath(ctx, rawPath) {
  const clean = String(rawPath || '').trim();
  if (!clean || !ctx || typeof ctx !== 'object') return undefined;
  const segments = clean.split('.').filter(Boolean);
  let cur = ctx;
  for (const seg of segments) {
    if (seg === '__proto__' || seg === 'constructor' || seg === 'prototype') return undefined;
    if (cur === null || cur === undefined) return undefined;
    if (Array.isArray(cur)) {
      const idx = Number(seg);
      if (!Number.isInteger(idx) || idx < 0 || idx >= cur.length) return undefined;
      cur = cur[idx];
    } else if (typeof cur === 'object') {
      if (!Object.prototype.hasOwnProperty.call(cur, seg)) return undefined;
      cur = cur[seg];
    } else {
      return undefined;
    }
  }
  return cur;
}

export function renderTemplateString(str, ctx = {}) {
  if (typeof str !== 'string') return str;
  if (!str.includes('{{')) return str;
  return str.replace(/\{\{\s*([a-zA-Z0-9_.-]+)\s*\}\}/g, (_, keyPath) => {
    const val = lookupTemplatePath(ctx, keyPath);
    if (val === undefined || val === null) return '';
    if (typeof val === 'object') {
      try { return JSON.stringify(val); } catch { return ''; }
    }
    return String(val);
  });
}

export function renderTemplateValue(val, ctx = {}) {
  if (typeof val === 'string') return renderTemplateString(val, ctx);
  if (Array.isArray(val)) return val.map(item => renderTemplateValue(item, ctx));
  if (val && typeof val === 'object') {
    const out = {};
    for (const [k, v] of Object.entries(val)) {
      out[k] = renderTemplateValue(v, ctx);
    }
    return out;
  }
  return val;
}

// ========= 入站消息过滤匹配（group / level / keyword / regex）=========
export function matchesMessageTrigger(triggerConfig = {}, msg = {}) {
  const cfg = triggerConfig && typeof triggerConfig === 'object' ? triggerConfig : {};

  // 1. group 过滤（支持字符串或字符串数组）
  if (cfg.group !== undefined && cfg.group !== null && String(cfg.group).trim() !== '') {
    const msgGroup = String(msg.group || '').trim().toLowerCase();
    if (Array.isArray(cfg.group)) {
      const allowed = cfg.group.map(g => String(g || '').trim().toLowerCase()).filter(Boolean);
      if (allowed.length > 0 && !allowed.includes(msgGroup)) return false;
    } else {
      const targetGroup = String(cfg.group).trim().toLowerCase();
      if (targetGroup && targetGroup !== '*' && msgGroup !== targetGroup) return false;
    }
  }

  // 2. level 过滤（info / warn / critical，支持字符串或数组）
  if (cfg.level !== undefined && cfg.level !== null && String(cfg.level).trim() !== '') {
    const msgLevel = String(msg.level || 'info').trim().toLowerCase();
    if (Array.isArray(cfg.level)) {
      const allowed = cfg.level.map(l => String(l || '').trim().toLowerCase()).filter(Boolean);
      if (allowed.length > 0 && !allowed.includes(msgLevel)) return false;
    } else {
      const targetLevel = String(cfg.level).trim().toLowerCase();
      if (targetLevel && targetLevel !== '*' && msgLevel !== targetLevel) return false;
    }
  }

  const combinedText = `${msg.title || ''}\n${msg.body || ''}`;
  const combinedLower = combinedText.toLowerCase();

  // 3. keyword / keywords 过滤（大小写不敏感子串匹配）
  const rawKeywords = [];
  if (typeof cfg.keyword === 'string' && cfg.keyword.trim()) {
    rawKeywords.push(cfg.keyword.trim());
  }
  if (Array.isArray(cfg.keywords)) {
    for (const k of cfg.keywords) {
      if (String(k || '').trim()) rawKeywords.push(String(k).trim());
    }
  }
  if (rawKeywords.length > 0) {
    const hit = rawKeywords.some(kw => combinedLower.includes(kw.toLowerCase()));
    if (!hit) return false;
  }

  // 4. 可选 regex 匹配（限制长度防 ReDoS 滥用）
  if (typeof cfg.regex === 'string' && cfg.regex.trim()) {
    const pattern = cfg.regex.trim();
    if (pattern.length > 200) return false;
    try {
      const re = new RegExp(pattern, 'i');
      if (!re.test(combinedText)) return false;
    } catch {
      return false;
    }
  }

  return true;
}

// ========= 校验与标准化自动化流定义 =========
export function normalizeFlowInput(raw, { existing = null, fallbackId = null } = {}) {
  if (!raw || typeof raw !== 'object') {
    throw createHttpError(400, '自动化流定义格式无效');
  }
  const name = String(raw.name || '').trim().slice(0, 100);
  if (!name) {
    throw createHttpError(400, '自动化流名称 (name) 不能为空');
  }
  const description = String(raw.description || '').trim().slice(0, 240);
  const triggerType = String(raw.triggerType || raw.trigger_type || '').trim().toLowerCase();
  if (!VALID_TRIGGER_TYPES.has(triggerType)) {
    throw createHttpError(400, `不支持的触发类型：${triggerType}（允许 on_message / cron / webhook / manual）`);
  }

  const triggerConfig = (raw.triggerConfig ?? raw.trigger_config) && typeof (raw.triggerConfig ?? raw.trigger_config) === 'object'
    ? (raw.triggerConfig ?? raw.trigger_config)
    : {};

  if (triggerType === 'cron') {
    const expr = String(triggerConfig.cron || triggerConfig.expression || '').trim();
    if (!expr || !isValidCron(expr)) {
      throw createHttpError(400, 'Cron 触发器需要有效的 5 段表达式（例如 "*/5 * * * *" 或 "30 8 * * 1-5"）');
    }
    triggerConfig.cron = expr;
  }

  const rawActions = Array.isArray(raw.actions) ? raw.actions : [];
  if (rawActions.length === 0) {
    throw createHttpError(400, '自动化流至少需要包含 1 个动作 (actions)');
  }
  if (rawActions.length > 15) {
    throw createHttpError(400, '单个自动化流最多支持 15 个动作步骤');
  }

  const actions = rawActions.map((act, idx) => {
    if (!act || typeof act !== 'object') {
      throw createHttpError(400, `第 ${idx + 1} 个动作格式无效`);
    }
    const type = String(act.type || act.actionType || '').trim().toLowerCase();
    if (!VALID_ACTION_TYPES.has(type)) {
      throw createHttpError(400, `第 ${idx + 1} 个动作类型不受支持：${type}`);
    }
    const params = (act.params && typeof act.params === 'object')
      ? act.params
      : (act.config && typeof act.config === 'object' ? act.config : {});
    return {
      type,
      name: String(act.name || '').trim().slice(0, 80) || type,
      params
    };
  });

  const cooldownRaw = raw.cooldownSeconds ?? raw.cooldown_seconds;
  const cooldownSeconds = cooldownRaw !== undefined && cooldownRaw !== ''
    ? Math.max(0, Math.min(86400, Number(cooldownRaw) || 0))
    : (existing ? Number(existing.cooldown_seconds ?? 15) : 15);

  const isEnabled = parseBool(raw.isEnabled ?? raw.is_enabled, existing ? Boolean(existing.is_enabled) : true) ? 1 : 0;

  let id = String(raw.id || fallbackId || '').trim().slice(0, 80);
  if (!id) {
    id = `flow_${crypto.randomBytes(8).toString('hex')}`;
  }

  let hookToken = null;
  if (triggerType === 'webhook') {
    const existingToken = existing?.hook_token ? String(existing.hook_token).trim() : '';
    const requestedRegenerate = Boolean(raw.regenerateHookToken);
    hookToken = (!requestedRegenerate && existingToken)
      ? existingToken
      : crypto.randomBytes(16).toString('hex');
  }

  const triggerConfigJson = JSON.stringify(triggerConfig);
  const actionsJson = JSON.stringify(actions);
  if (Buffer.byteLength(actionsJson, 'utf8') > 256 * 1024) {
    throw createHttpError(400, '自动化流动作配置超过 256KB 上限');
  }

  return {
    id,
    name,
    description,
    triggerType,
    triggerConfig,
    triggerConfigJson,
    actions,
    actionsJson,
    hookToken,
    cooldownSeconds,
    isEnabled
  };
}

// ========= CloudFlow 7×24 自动化执行引擎 =========
export function createFlowEngine(deps) {
  const {
    getPool,
    serializeFlowRow,
    serializeFlowRunRow,
    executeSafeWebhook,
    upsertWidgetRecord,
    recordAndBroadcastPush,
    createMessageRecord,
    callAiSummarize,
    getUserRoleById
  } = deps;

  let cronTimer = null;
  const lastCronMinuteByFlow = new Map();

  async function pruneFlowRuns(userId) {
    const pool = getPool();
    try {
      const [cutoffRows] = await pool.query(
        'SELECT id FROM flow_runs WHERE user_id = ? ORDER BY id DESC LIMIT 1 OFFSET ?',
        [userId, MAX_FLOW_RUNS_KEEP]
      );
      if (cutoffRows.length > 0) {
        const cutoffId = Number(cutoffRows[0].id);
        await pool.query('DELETE FROM flow_runs WHERE user_id = ? AND id <= ?', [userId, cutoffId]);
      }
    } catch (err) {
      console.error('[CloudFlow] 清理 flow_runs 历史失败:', err?.message || err);
    }
  }

  async function recordFlowRun({ flowId, userId, triggerSource, status, summary, durationMs, now = new Date() }) {
    const pool = getPool();
    await pool.query(
      `INSERT INTO flow_runs (flow_id, user_id, trigger_source, status, summary, duration_ms, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?)`,
      [flowId, userId, String(triggerSource || 'manual').slice(0, 32), status, String(summary || '').slice(0, 4000), Math.max(0, Math.round(durationMs || 0)), now]
    );
    await pruneFlowRuns(userId);
  }

  async function upsertFlow(raw, { userId, isAdmin = false, baseUrl = '', fallbackId = null } = {}) {
    const pool = getPool();
    const candidateId = String(raw?.id || fallbackId || '').trim().slice(0, 80);
    let existing = null;
    if (candidateId) {
      const [rows] = await pool.query('SELECT * FROM user_flows WHERE id = ? LIMIT 1', [candidateId]);
      if (rows.length > 0) {
        existing = rows[0];
        if (!isAdmin && existing.user_id !== userId) {
          throw createHttpError(403, '无权修改他人的自动化流');
        }
      }
    }

    const normalized = normalizeFlowInput(raw, { existing, fallbackId: candidateId || null });
    const now = new Date();
    const ownerId = existing ? existing.user_id : userId;

    if (existing) {
      await pool.query(
        `UPDATE user_flows SET
          name = ?, description = ?, trigger_type = ?, trigger_config_json = ?,
          actions_json = ?, hook_token = ?, cooldown_seconds = ?, is_enabled = ?, updated_at = ?
         WHERE id = ?`,
        [
          normalized.name, normalized.description, normalized.triggerType, normalized.triggerConfigJson,
          normalized.actionsJson, normalized.hookToken, normalized.cooldownSeconds, normalized.isEnabled,
          now, normalized.id
        ]
      );
    } else {
      await pool.query(
        `INSERT INTO user_flows (
          id, user_id, name, description, trigger_type, trigger_config_json,
          actions_json, hook_token, cooldown_seconds, is_enabled, last_run_at, run_count, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, 0, ?, ?)`,
        [
          normalized.id, ownerId, normalized.name, normalized.description, normalized.triggerType,
          normalized.triggerConfigJson, normalized.actionsJson, normalized.hookToken,
          normalized.cooldownSeconds, normalized.isEnabled, now, now
        ]
      );
    }

    const [savedRows] = await pool.query('SELECT * FROM user_flows WHERE id = ? LIMIT 1', [normalized.id]);
    return serializeFlowRow(savedRows[0], baseUrl);
  }

  async function listFlows(userId, baseUrl = '') {
    const pool = getPool();
    const [rows] = await pool.query(
      'SELECT * FROM user_flows WHERE user_id = ? ORDER BY updated_at DESC',
      [userId]
    );
    return rows.map(r => serializeFlowRow(r, baseUrl));
  }

  async function getFlowOwned(flowId, userId, isAdmin = false) {
    const pool = getPool();
    const [rows] = await pool.query('SELECT * FROM user_flows WHERE id = ? LIMIT 1', [flowId]);
    if (!rows.length) {
      throw createHttpError(404, '自动化流不存在');
    }
    const row = rows[0];
    if (!isAdmin && row.user_id !== userId) {
      throw createHttpError(403, '无权访问该自动化流');
    }
    return row;
  }

  async function deleteFlow(flowId, userId, isAdmin = false) {
    const pool = getPool();
    const row = await getFlowOwned(flowId, userId, isAdmin);
    await pool.query('DELETE FROM user_flows WHERE id = ?', [row.id]);
    await pool.query('DELETE FROM flow_runs WHERE flow_id = ?', [row.id]);
    lastCronMinuteByFlow.delete(row.id);
    return row;
  }

  async function listFlowRuns(flowId, userId, isAdmin = false, limit = 30) {
    const pool = getPool();
    const row = await getFlowOwned(flowId, userId, isAdmin);
    const safeLimit = Math.max(1, Math.min(100, Number(limit) || 30));
    const [runs] = await pool.query(
      'SELECT * FROM flow_runs WHERE flow_id = ? ORDER BY id DESC LIMIT ?',
      [row.id, safeLimit]
    );
    return runs.map(serializeFlowRunRow);
  }

  async function runFlow(flowRow, { triggerSource = 'manual', input = {}, depth = 0, bypassCooldown = false, isAdmin = null } = {}) {
    const pool = getPool();
    const startMs = Date.now();
    const now = new Date(startMs);

    // 1. 强制防死循环熔断：depth <= 3
    if (depth > MAX_FLOW_DEPTH) {
      const summary = `防死循环熔断：触发深度 ${depth} 超过上限 ${MAX_FLOW_DEPTH}`;
      await recordFlowRun({
        flowId: flowRow.id,
        userId: flowRow.user_id,
        triggerSource,
        status: 'skipped',
        summary,
        durationMs: Date.now() - startMs,
        now
      });
      return { ok: false, status: 'skipped', summary, durationMs: Date.now() - startMs, steps: [] };
    }

    // 2. 冷却检查（手动测试 manual 允许绕过冷却）
    const cooldownSec = Number(flowRow.cooldown_seconds ?? 15);
    if (!bypassCooldown && cooldownSec > 0 && flowRow.last_run_at) {
      const lastMs = new Date(flowRow.last_run_at).getTime();
      if (Number.isFinite(lastMs) && (startMs - lastMs) < cooldownSec * 1000) {
        const remainSec = Math.ceil((cooldownSec * 1000 - (startMs - lastMs)) / 1000);
        const summary = `冷却期保护中（剩余 ${remainSec}s），已跳过本次触发`;
        await recordFlowRun({
          flowId: flowRow.id,
          userId: flowRow.user_id,
          triggerSource,
          status: 'skipped',
          summary,
          durationMs: Date.now() - startMs,
          now
        });
        return { ok: false, status: 'skipped', summary, durationMs: Date.now() - startMs, steps: [] };
      }
    }

    let actions = [];
    try {
      actions = JSON.parse(flowRow.actions_json || '[]');
    } catch {
      actions = [];
    }

    const ownerIsAdmin = isAdmin !== null
      ? Boolean(isAdmin)
      : (getUserRoleById ? (await getUserRoleById(flowRow.user_id)) === 'admin' : false);

    const safeInput = input && typeof input === 'object' ? input : { value: input };
    const ctx = {
      ...safeInput,
      input: safeInput,
      trigger: safeInput,
      flowId: flowRow.id,
      flowName: flowRow.name,
      triggerSource,
      now: now.toISOString(),
      prev: { summary: '', text: '' },
      steps: []
    };

    const steps = [];
    let hasError = false;

    for (let i = 0; i < actions.length; i++) {
      const act = actions[i] || {};
      const actionType = String(act.type || act.actionType || '').trim().toLowerCase();
      const rawParams = act.params && typeof act.params === 'object' ? act.params : {};
      const renderedParams = renderTemplateValue(rawParams, ctx);
      const stepStart = Date.now();

      try {
        let stepResult = null;

        if (actionType === 'call_webhook') {
          const url = String(renderedParams.url || '').trim();
          if (!url) throw createHttpError(400, 'call_webhook 缺少 url 参数');
          const res = await executeSafeWebhook({
            url,
            method: renderedParams.method || 'POST',
            headers: renderedParams.headers || {},
            bodyText: renderedParams.body !== undefined ? renderedParams.body : (renderedParams.bodyTemplate ?? ''),
            extractPath: renderedParams.extractPath || '',
            isAdmin: ownerIsAdmin
          });
          stepResult = {
            ok: res.ok,
            statusCode: res.statusCode,
            summary: res.summary,
            text: res.summary,
            rawBody: res.rawBody
          };
          if (!res.ok) hasError = true;
        } else if (actionType === 'ai_summarize') {
          const sourceText = String(
            renderedParams.text ||
            renderedParams.content ||
            ctx.prev?.summary ||
            `${ctx.title || ''}\n${ctx.body || ''}`
          ).trim();
          const prompt = String(renderedParams.prompt || renderedParams.instruction || '请用简洁中文总结核心要点').trim();
          const model = renderedParams.model ? String(renderedParams.model).trim() : '';
          const reply = await callAiSummarize({ text: sourceText, prompt, model });
          stepResult = {
            ok: true,
            summary: reply,
            text: reply
          };
        } else if (actionType === 'push_widget') {
          const widgetInput = renderedParams.widget && typeof renderedParams.widget === 'object'
            ? renderedParams.widget
            : renderedParams;
          const savedWidget = await upsertWidgetRecord(widgetInput, {
            ownerUserId: flowRow.user_id,
            scope: 'user',
            isAdmin: ownerIsAdmin,
            allowIncremental: true
          });
          const pushInfo = await recordAndBroadcastPush({
            targetUserId: flowRow.user_id,
            eventType: 'widget_upsert',
            refId: savedWidget.id,
            payload: savedWidget,
            message: `自动化流「${flowRow.name}」已刷新小组件「${savedWidget.title}」`,
            createdBy: `flow:${flowRow.id}`
          });
          stepResult = {
            ok: true,
            widgetId: savedWidget.id,
            summary: `已刷新小组件「${savedWidget.title}」`,
            text: `已刷新小组件「${savedWidget.title}」`,
            onlineDelivered: pushInfo.onlineDelivered
          };
        } else if (actionType === 'send_notify') {
          const notifyTitle = String(renderedParams.title || flowRow.name || '自动化提醒').trim();
          const notifyBody = String(renderedParams.body || ctx.prev?.summary || '自动化流执行完成').trim();
          const created = await createMessageRecord({
            userId: flowRow.user_id,
            title: notifyTitle,
            body: notifyBody,
            group: renderedParams.group || '自动化流',
            level: renderedParams.level || 'info',
            jumpUrl: renderedParams.jumpUrl || '',
            iconUrl: renderedParams.iconUrl || '',
            sound: renderedParams.sound || 'default',
            extra: renderedParams.extra || null,
            createdBy: `flow:${flowRow.id}`,
            depth: depth + 1
          });
          stepResult = {
            ok: true,
            messageId: created.message.id,
            summary: `已发送提醒「${notifyTitle}」`,
            text: notifyBody,
            onlineDelivered: created.onlineDelivered
          };
        } else if (CLIENT_ACTION_TYPES.has(actionType)) {
          const clientPayload = {
            flowId: flowRow.id,
            flowName: flowRow.name,
            actionType,
            params: renderedParams
          };
          const pushInfo = await recordAndBroadcastPush({
            targetUserId: flowRow.user_id,
            eventType: 'flow_client_action',
            refId: flowRow.id,
            payload: clientPayload,
            message: `自动化流「${flowRow.name}」下发端侧指令：${actionType}`,
            createdBy: `flow:${flowRow.id}`
          });
          stepResult = {
            ok: true,
            dispatched: true,
            actionType,
            summary: `已下发手机端侧动作 ${actionType}（触达 ${pushInfo.onlineDelivered} 台设备）`,
            text: `已下发手机端侧动作 ${actionType}`,
            onlineDelivered: pushInfo.onlineDelivered
          };
        } else {
          throw createHttpError(400, `未知动作类型：${actionType}`);
        }

        const stepRecord = {
          index: i,
          type: actionType,
          name: act.name || actionType,
          status: stepResult.ok ? 'ok' : 'error',
          summary: stepResult.summary || '',
          durationMs: Date.now() - stepStart
        };
        steps.push(stepRecord);
        ctx.prev = stepResult;
        ctx.steps.push(stepResult);
      } catch (err) {
        hasError = true;
        const errMsg = err?.message || String(err);
        const failResult = { ok: false, summary: errMsg, text: errMsg };
        steps.push({
          index: i,
          type: actionType,
          name: act.name || actionType,
          status: 'error',
          summary: errMsg,
          durationMs: Date.now() - stepStart
        });
        ctx.prev = failResult;
        ctx.steps.push(failResult);
        if (act.stopOnError !== false) {
          break;
        }
      }
    }

    const durationMs = Date.now() - startMs;
    const status = hasError ? 'error' : 'ok';
    const summary = steps.map(s => `[${s.type}:${s.status}] ${s.summary}`).join(' -> ') || '无动作执行';

    await pool.query(
      'UPDATE user_flows SET last_run_at = ?, run_count = run_count + 1, updated_at = ? WHERE id = ?',
      [now, now, flowRow.id]
    );
    await recordFlowRun({
      flowId: flowRow.id,
      userId: flowRow.user_id,
      triggerSource,
      status,
      summary,
      durationMs,
      now
    });

    return {
      ok: !hasError,
      status,
      summary,
      durationMs,
      steps
    };
  }

  async function handleIncomingMessage(userId, msgObj, { depth = 0, isAdmin = null } = {}) {
    if (depth > MAX_FLOW_DEPTH) return [];
    const pool = getPool();
    const [rows] = await pool.query(
      "SELECT * FROM user_flows WHERE user_id = ? AND is_enabled = 1 AND trigger_type = 'on_message'",
      [userId]
    );
    const results = [];
    for (const row of rows) {
      let cfg = {};
      try { cfg = JSON.parse(row.trigger_config_json || '{}'); } catch { cfg = {}; }
      if (!matchesMessageTrigger(cfg, msgObj)) continue;
      try {
        const res = await runFlow(row, {
          triggerSource: 'on_message',
          input: {
            messageId: msgObj.id,
            title: msgObj.title || '',
            body: msgObj.body || '',
            group: msgObj.group || '',
            level: msgObj.level || 'info',
            jumpUrl: msgObj.jumpUrl || '',
            extra: msgObj.extra || null
          },
          depth,
          bypassCooldown: false,
          isAdmin
        });
        results.push({ flowId: row.id, ...res });
      } catch (err) {
        console.error(`[CloudFlow] on_message 流 ${row.id} 执行异常:`, err?.message || err);
      }
    }
    return results;
  }

  async function tickCron(now = new Date()) {
    const pool = getPool();
    const minuteKey = `${now.getFullYear()}-${now.getMonth() + 1}-${now.getDate()} ${now.getHours()}:${now.getMinutes()}`;
    let rows = [];
    try {
      [rows] = await pool.query(
        "SELECT * FROM user_flows WHERE is_enabled = 1 AND trigger_type = 'cron'"
      );
    } catch (err) {
      console.error('[CloudFlow] 查询 Cron 流失败:', err?.message || err);
      return [];
    }

    const executed = [];
    for (const row of rows) {
      let cfg = {};
      try { cfg = JSON.parse(row.trigger_config_json || '{}'); } catch { cfg = {}; }
      const expr = String(cfg.cron || cfg.expression || '').trim();
      if (!expr || !matchesCron(expr, now)) continue;
      if (lastCronMinuteByFlow.get(row.id) === minuteKey) continue;
      lastCronMinuteByFlow.set(row.id, minuteKey);

      try {
        const res = await runFlow(row, {
          triggerSource: 'cron',
          input: {
            cron: expr,
            scheduledAt: now.toISOString(),
            title: row.name,
            body: row.description || `定时任务 ${expr} 触发`
          },
          depth: 0,
          bypassCooldown: false
        });
        executed.push({ flowId: row.id, ...res });
      } catch (err) {
        console.error(`[CloudFlow] Cron 流 ${row.id} 执行异常:`, err?.message || err);
      }
    }

    // 清理过期的分钟防重键
    if (lastCronMinuteByFlow.size > 5000) {
      for (const [k, v] of lastCronMinuteByFlow.entries()) {
        if (v !== minuteKey) lastCronMinuteByFlow.delete(k);
      }
    }

    return executed;
  }

  function startCronScheduler() {
    if (cronTimer) return;
    cronTimer = setInterval(() => {
      tickCron(new Date()).catch(err => {
        console.error('[CloudFlow] Cron 调度异常:', err?.message || err);
      });
    }, 30 * 1000);
    if (typeof cronTimer.unref === 'function') cronTimer.unref();
  }

  function stopCronScheduler() {
    if (cronTimer) {
      clearInterval(cronTimer);
      cronTimer = null;
    }
  }

  return {
    upsertFlow,
    listFlows,
    getFlowOwned,
    deleteFlow,
    listFlowRuns,
    runFlow,
    handleIncomingMessage,
    tickCron,
    startCronScheduler,
    stopCronScheduler
  };
}
