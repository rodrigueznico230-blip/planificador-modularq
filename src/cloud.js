/* ==========================================================================
   Sincronización con Supabase (proyecto ModulArq)
   - Inicio de sesión con las mismas cuentas de ModulArq (correo o usuario)
   - Un plan compartido por planta: tabla public.planner_plans, fila PLAN_ID
   - Administradores editan y guardan; operarios ven en modo lectura
   - Control de concurrencia optimista por columna version + Realtime
   ========================================================================== */
(function () {
  'use strict';
  const CFG = window.PLAN_CONFIG;
  const API = window.PlanApp;
  if (!CFG || !CFG.supabaseUrl || !window.supabase || !API) return;
  if (window.__planCloudStarted) return; window.__planCloudStarted = true;

  const $ = s => document.querySelector(s);
  const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const sb = window.supabase.createClient(CFG.supabaseUrl, CFG.supabaseKey, {
    auth: { persistSession: true, autoRefreshToken: true, storageKey: 'planificador-modularq-auth' }
  });
  const PLAN_ID = CFG.planId || 'principal';
  const CACHE = 'planificador-modularq-nube';
  const readCache = () => { try { return JSON.parse(localStorage.getItem(CACHE) || 'null'); } catch (e) { return null; } };
  const writeCache = (version, data) => { try { localStorage.setItem(CACHE, JSON.stringify({ version, data })); } catch (e) { /* sin espacio */ } };
  const dropCache = () => { try { localStorage.removeItem(CACHE); } catch (e) { /* nada */ } };

  const st = {
    session: null, profile: null, version: null, dirty: false, saving: false,
    timer: null, retry: null, lastSaved: null, channel: null, conflict: false, ownWrite: 0,
    sync: { on: false, again: false, left: 0, stuck: 0, fails: 0, timer: null }
  };
  const isAdmin = () => st.profile && st.profile.role === 'admin';
  const isMember = () => st.profile && ['admin', 'operario'].includes(st.profile.role);

  /* ---------------- UI: cuenta y estado ---------------- */
  const acct = $('#acct');
  acct.classList.remove('hidden');
  function renderAccount() {
    if (!st.session) {
      acct.innerHTML = `<button id="btnLogin" class="inline-flex items-center gap-1.5 rounded-md bg-accent px-3 py-1.5 text-sm font-medium text-accent-ink hover:bg-accent-hover transition-colors">Ingresar</button>`;
      $('#btnLogin').onclick = openLogin;
      return;
    }
    const name = (st.profile && (st.profile.full_name || st.profile.email)) || st.session.user.email;
    const role = st.profile ? ({ admin: 'Administrador', operario: 'Operario', pendiente: 'Pendiente de aprobación', bloqueado: 'Bloqueado' }[st.profile.role] || st.profile.role) : '';
    acct.innerHTML = `<div class="flex items-center gap-2"><div class="hidden xl:block text-right leading-tight"><div class="text-sm font-medium truncate max-w-48">${esc(name)}</div><div class="text-xs text-ink-3">${esc(role)}</div></div><button id="btnLogout" class="rounded-md border border-line px-3 py-1.5 text-sm font-medium hover:bg-surface-2 transition-colors" title="Cerrar sesión de ${esc(name)}">Salir</button></div>`;
    $('#btnLogout').onclick = logout;
  }
  function setStatus(kind, text) {
    const el = $('#saved'); if (!el) return;
    const icons = {
      ok: '<svg viewBox="0 0 20 20" class="w-4 h-4 text-ok" fill="none" stroke="currentColor" stroke-width="2"><path d="M4.5 10.5l3.5 3.5 7.5-8" stroke-linecap="round" stroke-linejoin="round"/></svg>',
      busy: '<svg viewBox="0 0 20 20" class="w-4 h-4 text-ink-3 animate-spin" fill="none" stroke="currentColor" stroke-width="2"><path d="M10 3a7 7 0 1 1-7 7" stroke-linecap="round"/></svg>',
      warn: '<svg viewBox="0 0 20 20" class="w-4 h-4 text-warn" fill="none" stroke="currentColor" stroke-width="2"><path d="M10 5.5v5.5M10 14.2v.1" stroke-linecap="round"/></svg>',
      bad: '<svg viewBox="0 0 20 20" class="w-4 h-4 text-bad" fill="none" stroke="currentColor" stroke-width="2"><path d="M10 5.5v5.5M10 14.2v.1" stroke-linecap="round"/></svg>',
      read: '<svg viewBox="0 0 20 20" class="w-4 h-4 text-ink-3" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M2.5 10s2.7-5 7.5-5 7.5 5 7.5 5-2.7 5-7.5 5-7.5-5-7.5-5z"/><circle cx="10" cy="10" r="2.2"/></svg>'
    };
    el.innerHTML = `${icons[kind]}<span>${esc(text)}</span>`;
  }
  API.setStatusRenderer(() => {
    if (!st.session) return false; // estado local por defecto
    if (!isMember()) { setStatus('warn', 'Cuenta sin acceso al plan'); return true; }
    if (!isAdmin()) { setStatus('read', 'Solo lectura (operario)'); return true; }
    if (st.conflict) setStatus('bad', 'Conflicto: otra persona guardó cambios');
    else if (st.saving) setStatus('busy', 'Guardando en la nube…');
    else if (st.dirty) setStatus(st.retry ? 'warn' : 'busy', st.retry ? 'Sin conexión: se reintentará' : 'Cambios por guardar…');
    else if (st.sync.left) setStatus('busy', `Guardado. Actualizando Procesos: ${st.sync.left === 1 ? 'falta 1 paso' : `faltan ${st.sync.left} pasos`}`);
    else if (st.sync.stuck) setStatus('warn', 'Guardado, con cambios sin pasar a Procesos');
    else setStatus('ok', st.lastSaved ? `Guardado en la nube a las ${st.lastSaved.toLocaleTimeString('es-AR', { hour: '2-digit', minute: '2-digit' })}` : 'Sincronizado con la nube');
    return true;
  });

  /* ---------------- Inicio de sesión ---------------- */
  const dlg = $('#dlgLogin');
  function openLogin() { $('#loginMsg').textContent = ''; dlg.showModal(); setTimeout(() => $('#loginUser').focus(), 30); }
  dlg.addEventListener('click', e => { if (e.target.closest('[data-close]') || e.target === dlg) dlg.close(); });
  $('#formLogin').addEventListener('submit', async e => {
    e.preventDefault();
    const btn = $('#loginSubmit'); const msg = $('#loginMsg');
    let user = $('#loginUser').value.trim(); const pass = $('#loginPass').value;
    if (!user || !pass) { msg.textContent = 'Completá el correo o usuario y la contraseña.'; return; }
    if (!user.includes('@') && CFG.usernameDomain) user = `${user}@${CFG.usernameDomain}`;
    btn.disabled = true; btn.textContent = 'Ingresando…'; msg.textContent = '';
    const { error } = await sb.auth.signInWithPassword({ email: user, password: pass });
    btn.disabled = false; btn.textContent = 'Ingresar';
    if (error) {
      msg.textContent = /invalid/i.test(error.message) ? 'El usuario o la contraseña no coinciden. Usá los mismos datos que en ModulArq.' : 'No se pudo ingresar: ' + error.message;
      return;
    }
    $('#loginPass').value = '';
    dlg.close();
  });
  async function logout() {
    await flush();
    await sb.auth.signOut();
    dropCache(); document.body.classList.remove('cloud');
  }

  /* ---------------- Carga y guardado ---------------- */
  async function loadProfile() {
    const uid = st.session.user.id;
    const { data, error } = await sb.from('profiles').select('role, full_name, email').eq('id', uid).maybeSingle();
    st.profile = error ? null : data;
  }
  async function loadPlan(silent) {
    // Primero se consulta solo la versión: si coincide con la copia local no se descarga el plan completo.
    const cached = readCache();
    const head = await sb.from('planner_plans').select('version').eq('id', PLAN_ID).maybeSingle();
    if (head.error) { API.toast('No se pudo leer el plan de la nube: ' + head.error.message); return; }
    if (head.data && cached && cached.version === head.data.version) {
      st.version = cached.version; st.dirty = false; st.conflict = false;
      if (!API.fromCloudCache()) API.replaceState(cached.data, { keepUi: true });
      document.body.classList.add('cloud'); API.refreshStatus(); return;
    }
    const { data, error } = head.data ? await sb.from('planner_plans').select('data, version').eq('id', PLAN_ID).maybeSingle() : { data: null, error: null };
    if (error) { API.toast('No se pudo leer el plan de la nube: ' + error.message); return; }
    document.body.classList.add('cloud');
    if (data) {
      st.version = data.version; st.dirty = false; st.conflict = false;
      writeCache(data.version, data.data);
      API.replaceState(data.data, { keepUi: true });
      if (!silent) API.toast('Plan cargado desde la nube.');
    } else if (isAdmin()) {
      const plan = API.exportState();
      const { data: ins, error: e2 } = await sb.from('planner_plans').insert({ id: PLAN_ID, name: plan.planName || '', data: plan }).select('version').single();
      if (e2) { API.toast('No se pudo crear el plan en la nube: ' + e2.message); return; }
      st.version = ins.version; st.lastSaved = new Date(); writeCache(ins.version, plan);
      API.toast('Se creó el plan compartido en la nube con los datos actuales.');
    }
    API.refreshStatus();
  }
  function schedule() {
    if (!st.session || !isAdmin() || st.version == null || st.conflict) return;
    st.dirty = true; API.refreshStatus();
    clearTimeout(st.timer); st.timer = setTimeout(save, 1200);
  }
  async function save(force) {
    if (!st.dirty || st.saving) return;
    st.saving = true; API.refreshStatus();
    const plan = API.exportState();
    let q = sb.from('planner_plans').update({ data: plan, name: plan.planName || '' }).eq('id', PLAN_ID);
    if (!force) q = q.eq('version', st.version);
    st.ownWrite = Date.now();
    const { data, error } = await q.select('version');
    st.saving = false;
    if (error) {
      st.retry = setTimeout(() => { st.retry = null; save(); }, 10000);
      API.refreshStatus(); return;
    }
    if (!data || !data.length) { st.conflict = true; showConflict(); API.refreshStatus(); return; }
    st.version = data[0].version; st.dirty = false; st.conflict = false; st.lastSaved = new Date();
    writeCache(st.version, plan);
    API.refreshStatus();
    drainSync();
    // al reemplazar la versión de la nube, la base repone los datos que mandan desde Procesos: se vuelve a leer
    if (force === true) { dropCache(); await loadPlan(true); }
  }
  /* Los cambios del plan llegan a Procesos de a un paso (mq_sync_step), para no exigir de más a la base.
     Si se cierra la pestaña, sigue la próxima vez que alguien abra cualquiera de las dos apps. */
  const wait = ms => new Promise(ok => setTimeout(ok, ms));
  async function drainSync() {
    const q = st.sync;
    if (!st.session || !isMember()) return;
    if (q.on) { q.again = true; return; }
    q.on = true; clearTimeout(q.timer);
    const uid = st.session.user.id; let token = null, idle = 0;
    try {
      while (st.session && st.session.user.id === uid) {
        const { data, error } = await sb.rpc('mq_sync_step', token ? { p_token: token } : {});
        if (error) {
          q.left = 0;
          // la base todavía no tiene la función: sincroniza sola al guardar
          if (error.code === 'PGRST202' || error.code === '42501') break;
          // corte o demora: se espera cada vez más y no se insiste sin fin
          if (++q.fails <= 4) q.timer = setTimeout(drainSync, 15000 * q.fails);
          else q.stuck = Math.max(1, q.stuck);
          break;
        }
        q.fails = 0; token = data.token || null; q.left = data.pendientes || 0;
        if (q.stuck !== (data.detenidos || 0)) { q.stuck = data.detenidos || 0; if (q.stuck) showStuck(); }
        API.refreshStatus();
        if (!q.left) break;
        idle = token ? 0 : idle + 1;
        if (idle > 20) { q.left = 0; q.timer = setTimeout(drainSync, 60000); break; }
        await wait(token ? 200 : 1500);
      }
    } finally {
      q.on = false; API.refreshStatus();
      if (q.again) { q.again = false; drainSync(); }
    }
  }
  function showStuck() {
    if (isAdmin()) API.notice(`<b>El plan está guardado, pero una parte no pasó a Procesos.</b> <button data-cloud="resync" class="font-semibold underline underline-offset-2">Reintentar</button>`);
  }
  async function flush() { clearTimeout(st.timer); if (st.dirty && !st.conflict) await save(); }
  function showConflict() {
    API.notice(`<b>Otra persona guardó el plan mientras editabas.</b> Elegí qué conservar: <button data-cloud="reload" class="font-semibold underline underline-offset-2">Usar la versión de la nube</button> (se pierden tus últimos cambios) o <button data-cloud="force" class="font-semibold underline underline-offset-2">Guardar la mía</button> (reemplaza la de la nube).`);
  }
  document.addEventListener('click', async e => {
    const b = e.target.closest('[data-cloud]'); if (!b) return;
    API.notice('');
    if (b.dataset.cloud === 'resync') { st.sync.fails = 0; st.sync.stuck = 0; await sb.rpc('mq_sync_retry'); drainSync(); }
    if (b.dataset.cloud === 'reload') { st.dirty = false; st.conflict = false; await loadPlan(); }
    if (b.dataset.cloud === 'force') { st.conflict = false; await save(true); }
  });
  window.addEventListener('beforeunload', e => { if (st.dirty && isAdmin()) { e.preventDefault(); e.returnValue = ''; } });

  /* ---------------- Tiempo real ---------------- */
  function subscribe() {
    if (st.channel) sb.removeChannel(st.channel);
    st.channel = sb.channel('planner-' + PLAN_ID)
      .on('postgres_changes', { event: 'UPDATE', schema: 'public', table: 'planner_plans', filter: `id=eq.${PLAN_ID}` }, payload => {
        if (window.PlanCargaRefresh) window.PlanCargaRefresh();
        const v = payload.new && payload.new.version;
        if (!v || v <= st.version) return;
        if (Date.now() - st.ownWrite < 3000 && st.saving) return;
        if (st.dirty) { st.conflict = true; showConflict(); API.refreshStatus(); return; }
        st.version = v; writeCache(v, payload.new.data); API.replaceState(payload.new.data, { keepUi: true });
        API.toast('Otra persona actualizó el plan: ya ves la última versión.');
      })
      // avance y asignaciones de ModulArq Procesos: recalcula la carga diaria
      .on('postgres_changes', { event: '*', schema: 'public', table: 'progress' }, () => { if (window.PlanCargaRefresh) window.PlanCargaRefresh(); })
      .on('postgres_changes', { event: '*', schema: 'public', table: 'projects' }, () => { if (window.PlanCargaRefresh) window.PlanCargaRefresh(); })
      .subscribe();
  }

  /* ---------------- Ciclo de sesión ---------------- */
  async function onSession(session) {
    if (session && st.session && st.session.user.id === session.user.id && st.version != null) { st.session = session; return; }
    st.session = session;
    if (!session) {
      st.profile = null; st.version = null; st.dirty = false; st.conflict = false; window.PlanCloudRPC = null;
      clearTimeout(st.sync.timer); Object.assign(st.sync, { again: false, left: 0, stuck: 0, fails: 0 });
      if (st.channel) { sb.removeChannel(st.channel); st.channel = null; }
      if (API.fromCloudCache() || document.body.classList.contains('cloud')) { dropCache(); location.reload(); return; }
      API.setReadOnly(false); renderAccount(); API.refreshStatus(); return;
    }
    await loadProfile();
    renderAccount();
    if (!isMember()) {
      API.setReadOnly(true);
      API.notice('Tu cuenta todavía no tiene acceso al plan. Pedile a un administrador de ModulArq que te asigne el rol de operario o administrador.');
      API.refreshStatus(); return;
    }
    API.notice('');
    window.PlanCloudRPC = (fn, args) => sb.rpc(fn, args); // carga diaria (mq_plan_carga)
    API.setReadOnly(!isAdmin());
    await loadPlan(true);
    subscribe();
    drainSync();
  }
  API.onChange(schedule);
  sb.auth.onAuthStateChange((evt, session) => {
    if (evt === 'SIGNED_IN' || evt === 'SIGNED_OUT' || evt === 'INITIAL_SESSION') setTimeout(() => onSession(session), 0);
  });
  renderAccount();
})();
