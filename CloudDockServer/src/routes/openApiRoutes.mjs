import crypto from 'node:crypto';
import { normalizeEntryURL } from '../security.mjs';

export async function handleOpenApiRoutes(ctx) {
  const {
    req, res, pool, pathname, base,
    openApiLimiter, ssoVerifyLimiter, flowEngine,
    getServerCode,
    enforceRateLimit, readJSONWithRaw, authenticateOpenEncrypted,
    createMessageRecord, recordAndBroadcastPush, upsertAppRecord,
    upsertWidgetRecord, syncAttachedWidgetsAndFlows, consumeSsoTicket, sendJSON
  } = ctx;

  // ========= 开放平台加密接口（AES-256-GCM + MySQL 固定 server_code + Nonce 防重放 + 限流）=========

  // 开放接口 1：通用消息提醒推送（类 Bark + 交互按钮 + 异步触发 CloudFlow on_message）
  if (req.method === 'POST' && pathname === '/api/v1/open/notify') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return true;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return true;
    }

    const content = String(body.body || body.content || body.message || '').trim();
    if (!content) {
      sendJSON(res, 400, { error: '消息正文内容 (body) 不能为空' });
      return true;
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
    return true;
  }

  // 开放接口 2：应用远程推送（支持 web/miniapp/sdui + 原子携带 widget/widgets 与 flow/flows！）
  if (req.method === 'POST' && pathname === '/api/v1/open/app/push') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return true;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return true;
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
    return true;
  }

  // 开放接口 2.5：零前端原生微应用（SDUI）快捷推送 / 毫秒热更新
  if (req.method === 'POST' && pathname === '/api/v1/open/sdui/push') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return true;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return true;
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
    return true;
  }

  // 开放接口 2.8：CloudFlow 自动化流推送（单条或批量 { flows: [...] }）
  if (req.method === 'POST' && pathname === '/api/v1/open/flow/push') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return true;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return true;
    }

    const isAdmin = ownerUser.role === 'admin';
    const items = Array.isArray(body.flows) ? body.flows : [body];
    if (items.length === 0) {
      sendJSON(res, 400, { error: '请提供至少一条自动化流定义' });
      return true;
    }
    if (items.length > 10) {
      sendJSON(res, 400, { error: '单次最多批量推送 10 条自动化流' });
      return true;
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
    return true;
  }

  // 开放接口 3：应用远程下架
  if (req.method === 'POST' && pathname === '/api/v1/open/app/remove') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return true;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return true;
    }

    const targetId = String(body.id || body.appId || '').trim();
    const targetUrl = normalizeEntryURL(body.url || body.entry || '');
    let rows = [];
    if (targetId) {
      [rows] = await pool.query('SELECT * FROM apps WHERE id = ? LIMIT 1', [targetId]);
    } else if (targetUrl) {
      [rows] = await pool.query('SELECT * FROM apps WHERE owner_user_id = ? AND entry_url = ? LIMIT 1', [ownerUser.id, targetUrl]);
    }
    if (!rows.length) { sendJSON(res, 404, { error: '未找到要下架的应用' }); return true; }
    const row = rows[0];
    if (ownerUser.role !== 'admin' && (row.scope === 'global' || row.owner_user_id !== ownerUser.id)) {
      sendJSON(res, 403, { error: '无权移除此应用' });
      return true;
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
    return true;
  }

  // 开放接口 4：独立自定义小组件推送 / 批量推送 / 增量 payload 刷新
  if (req.method === 'POST' && pathname === '/api/v1/open/widget/push') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return true;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return true;
    }

    const isAdmin = ownerUser.role === 'admin';
    const items = Array.isArray(body.widgets) ? body.widgets : [body];
    if (items.length === 0) {
      sendJSON(res, 400, { error: '请提供至少一个小组件定义' });
      return true;
    }
    if (items.length > 20) {
      sendJSON(res, 400, { error: '单次最多批量推送 20 个小组件' });
      return true;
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
    return true;
  }

  // 开放接口 5：独立自定义小组件远程移除（支持 POST 与 DELETE）
  if ((req.method === 'POST' || req.method === 'DELETE') && pathname === '/api/v1/open/widget/remove') {
    if (!enforceRateLimit(openApiLimiter, req, res, 'open')) return true;
    const { body, rawBuf } = await readJSONWithRaw(req);
    let ownerUser;
    try {
      ownerUser = await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
    } catch (err) {
      sendJSON(res, err.statusCode || 401, { error: err.message });
      return true;
    }

    const widgetId = String(body.id || urlObj.searchParams.get('id') || '').trim();
    if (!widgetId) {
      sendJSON(res, 400, { error: '缺少要移除的小组件 id' });
      return true;
    }
    const [rows] = await pool.query('SELECT * FROM user_widgets WHERE id = ? LIMIT 1', [widgetId]);
    if (!rows.length) {
      sendJSON(res, 404, { error: '小组件不存在' });
      return true;
    }
    const row = rows[0];
    if (ownerUser.role !== 'admin' && (row.scope === 'global' || row.user_id !== ownerUser.id)) {
      sendJSON(res, 403, { error: '无权移除此小组件' });
      return true;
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
    return true;
  }

  // ========= 自有平台免密直达协议 CloudDock SSO v1：服务端核验并消费 Ticket =========
  if (req.method === 'POST' && pathname === '/api/v1/sso/verify') {
    if (!enforceRateLimit(ssoVerifyLimiter, req, res, 'sso_verify')) return true;
    const { body, rawBuf } = await readJSONWithRaw(req);

    // 支持携带 X-CloudDock-Auth 加密头 OR 服务端固定 serverCode 校验头
    const openAuthHeader = String(req.headers['x-clouddock-auth'] || '').trim();
    const serverCodeHeader = String(req.headers['x-clouddock-server-code'] || req.headers['x-server-code'] || '').trim();

    if (openAuthHeader) {
      try {
        await authenticateOpenEncrypted(req, body, { method: req.method, pathname, rawBuf });
      } catch (err) {
        sendJSON(res, err.statusCode || 401, { valid: false, error: err.message });
        return true;
      }
    } else if (serverCodeHeader) {
      const { code: serverCode } = await getServerCode();
      const a = Buffer.from(serverCodeHeader, 'utf8');
      const b = Buffer.from(String(serverCode), 'utf8');
      if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) {
        sendJSON(res, 401, { valid: false, error: '服务端固定 Code 校验失败' });
        return true;
      }
    } else {
      sendJSON(res, 401, { valid: false, error: '缺少鉴权头：请提供 X-CloudDock-Auth 或 X-CloudDock-Server-Code' });
      return true;
    }

    const ticket = String(body.ticket || '').trim();
    if (!ticket) {
      sendJSON(res, 400, { valid: false, error: '缺少 ticket 参数' });
      return true;
    }
    const consumed = consumeSsoTicket(ticket);
    if (!consumed) {
      sendJSON(res, 401, { valid: false, error: 'Ticket 无效、已过期或已被消费' });
      return true;
    }
    sendJSON(res, 200, {
      valid: true,
      user: consumed.user,
      appId: consumed.appId
    });
    return true;
  }


  return false;
}
