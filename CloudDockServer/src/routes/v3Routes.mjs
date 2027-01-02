import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { normalizeHexColor, normalizePermissionsList, safeDecodeURIComponent } from '../security.mjs';

export async function handleV3Routes(ctx) {
  const {
    req, res, pool, urlObj, pathname, base, currentUser,
    STORE_ZIPS_DIR, MAX_STORE_ZIP_BYTES, VALID_PACKAGE_KINDS, VALID_STORE_VISIBILITIES,
    serializeStorePackageRow,
    flowEngine, readJSONBody, sendJSON, recordAndBroadcastPush,
    streamZipToTempFile, resolveScopedInstallId, upsertAppRecord,
    upsertWidgetRecord, upsertScriptRecord
  } = ctx;

  // ========= CloudFlow 端云自动化引擎 CRUD 与执行（JWT 态）=========
  if (req.method === 'GET' && pathname === '/api/v1/flows') {
    const flows = await flowEngine.listFlows(currentUser.id, base);
    sendJSON(res, 200, { flows });
    return true;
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
    return true;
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
    return true;
  }

  if (req.method === 'GET' && pathname.startsWith('/api/v1/flows/') && pathname.endsWith('/runs')) {
    const flowId = safeDecodeURIComponent(pathname.slice('/api/v1/flows/'.length, -'/runs'.length));
    const limit = Number(urlObj.searchParams.get('limit') || 30);
    const runs = await flowEngine.listFlowRuns(flowId, currentUser.id, currentUser.role === 'admin', Math.min(limit || 30, 30));
    sendJSON(res, 200, { runs });
    return true;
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
    return true;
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
    return true;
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
    return true;
  }

  if (req.method === 'POST' && pathname === '/api/v1/store/packages') {
    const body = await readJSONBody(req, 4 * 1024 * 1024);
    const name = String(body.name || '').trim().slice(0, 80);
    if (!name) {
      sendJSON(res, 400, { error: '包名称 (name) 不能为空' });
      return true;
    }
    const packageKind = String(body.packageKind || body.package_kind || 'miniapp').trim().toLowerCase();
    if (!VALID_PACKAGE_KINDS.has(packageKind)) {
      sendJSON(res, 400, { error: `不支持的包类型：${packageKind}（允许 miniapp/web/sdui/plugin/widget）` });
      return true;
    }
    const visibility = String(body.visibility || 'circle').trim().toLowerCase();
    if (!VALID_STORE_VISIBILITIES.has(visibility)) {
      sendJSON(res, 400, { error: `不支持的可见范围：${visibility}（允许 private/circle/public）` });
      return true;
    }

    let manifestObj = body.manifest;
    if (typeof manifestObj === 'string') {
      try { manifestObj = JSON.parse(manifestObj); } catch {
        sendJSON(res, 400, { error: 'manifest JSON 字符串解析失败' });
        return true;
      }
    }
    if (!manifestObj || typeof manifestObj !== 'object' || Array.isArray(manifestObj)) {
      manifestObj = {};
    }
    const manifestJson = JSON.stringify(manifestObj);
    if (Buffer.byteLength(manifestJson, 'utf8') > 1024 * 1024) {
      sendJSON(res, 400, { error: 'manifest 超过 1MB 上限' });
      return true;
    }

    const id = String(body.id || '').trim().slice(0, 80) || `pkg_${crypto.randomBytes(8).toString('hex')}`;
    const [existingRows] = await pool.query('SELECT * FROM store_packages WHERE id = ? LIMIT 1', [id]);
    const existing = existingRows[0] || null;
    if (existing && existing.author_user_id !== currentUser.id && currentUser.role !== 'admin') {
      sendJSON(res, 403, { error: '仅包作者或管理员可更新此市场包' });
      return true;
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
        return true;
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
    return true;
  }

  if (req.method === 'POST' && pathname.startsWith('/api/v1/store/packages/') && pathname.endsWith('/install')) {
    const pkgId = safeDecodeURIComponent(pathname.slice('/api/v1/store/packages/'.length, -'/install'.length));
    const [rows] = await pool.query('SELECT * FROM store_packages WHERE id = ? LIMIT 1', [pkgId]);
    if (!rows.length) {
      sendJSON(res, 404, { error: '市场包不存在' });
      return true;
    }
    const pkgRow = rows[0];
    const isAdmin = currentUser.role === 'admin';
    if (!isAdmin && pkgRow.visibility === 'private' && pkgRow.author_user_id !== currentUser.id) {
      sendJSON(res, 403, { error: '无权安装该私有包' });
      return true;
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
    return true;
  }

  if (req.method === 'DELETE' && pathname.startsWith('/api/v1/store/packages/')) {
    const pkgId = safeDecodeURIComponent(pathname.slice('/api/v1/store/packages/'.length));
    const [rows] = await pool.query('SELECT * FROM store_packages WHERE id = ? LIMIT 1', [pkgId]);
    if (!rows.length) {
      sendJSON(res, 404, { error: '市场包不存在' });
      return true;
    }
    const row = rows[0];
    if (row.author_user_id !== currentUser.id && currentUser.role !== 'admin') {
      sendJSON(res, 403, { error: '仅包作者或管理员可删除此市场包' });
      return true;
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
    return true;
  }


  return false;
}
