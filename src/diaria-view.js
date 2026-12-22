/* ---------- Carga diaria: qué entra realmente cada día ----------
   Mismo cálculo que ModulArq Procesos (función mq_plan_carga en la base): horas efectivas de cada operario
   (calendario × factor de actividad × disponibilidad), prioridad y entrega de cada proyecto, tareas pendientes
   en orden de proceso. Lo que no entra pasa al día siguiente. */
const CD = { span: 5, di: 0, view: 'proy', data: null, busy: false, err: '', at: 0, fold: {}, t: null };
const cdHm = min => { const m = Math.round(+min || 0); if (m < 60) return `${m} min`; const h = Math.floor(m / 60), r = m % 60; return r ? `${h} h ${r} min` : `${h} h`; };
const cdDay = iso => fDay.format(new Date(iso + 'T12:00:00Z'));
const cdStage = s => String(s || '').replace(/^Fase \d+ · /, '');
const CD_PRIO = { 1: ['Alta', 'bg-bad-soft text-bad'], 2: ['Media', 'bg-warn-soft text-warn'], 3: ['Baja', 'bg-surface-2 text-ink-3'] };
function cdBar(used, cap) {
  const p = cap > 0 ? Math.min(1, used / cap) : 0;
  return `<span class="block h-1.5 rounded-full bg-surface-2 overflow-hidden" aria-hidden="true"><span class="block h-full rounded-full ${p >= 0.98 ? 'bg-bad' : p >= 0.8 ? 'bg-warn' : 'bg-ok'}" style="width:${(p * 100).toFixed(1)}%"></span></span>`;
}
async function cdLoad() {
  if (!window.PlanCloudRPC) { CD.err = ''; CD.data = null; if (route() === 'diaria') render(); return; }
  CD.busy = true; if (route() === 'diaria') render();
  const { data, error } = await window.PlanCloudRPC('mq_plan_carga', { p_dias: CD.span });
  CD.busy = false; CD.at = Date.now();
  if (error) CD.err = error.message; else { CD.err = ''; CD.data = data; }
  if (route() === 'diaria') render();
}
function cdRefresh(delay = 700) { clearTimeout(CD.t); CD.t = setTimeout(cdLoad, delay); }
window.PlanCargaRefresh = () => { if (route() === 'diaria') cdRefresh(900); else CD.at = 0; };
document.addEventListener('click', e => {
  const b = e.target.closest('[data-cd]'); if (!b) return;
  const k = b.dataset.cd, v = b.dataset.v;
  if (k === 'span') { CD.span = +v; CD.di = 0; cdLoad(); return; }
  if (k === 'day') CD.di = +v;
  else if (k === 'view') CD.view = v;
  else if (k === 'fold') CD.fold[v] = !CD.fold[v];
  else if (k === 'reload') { cdLoad(); return; }
  render();
});
views.diaria = () => {
  const head = pageHead('Carga diaria', 'Qué tareas entran realmente cada día en todos los proyectos según las horas efectivas de cada operario (jornada × factor de actividad × disponibilidad), la prioridad y la fecha de entrega. Lo que no entra pasa al día siguiente.',
    `<div class="inline-flex rounded-md border border-line bg-surface-2 p-0.5" role="group" aria-label="Horizonte">${[[1, 'Hoy'], [5, 'Semana'], [10, '2 semanas']].map(([v, l]) => `<button data-cd="span" data-v="${v}" aria-pressed="${CD.span === v}" class="rounded px-3 py-1 text-sm font-medium transition-colors ${CD.span === v ? 'bg-surface text-ink shadow-sm' : 'text-ink-2 hover:text-ink'}">${l}</button>`).join('')}</div>`
    + `<button data-cd="reload" class="inline-flex items-center gap-1.5 rounded-md border border-line bg-surface px-3 py-1.5 text-sm font-medium hover:bg-surface-2 transition-colors" ${CD.busy ? 'disabled' : ''}><svg viewBox="0 0 20 20" class="w-4 h-4 ${CD.busy ? 'animate-spin' : ''}" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M16 10a6 6 0 1 1-1.8-4.3M16 3.5V7h-3.5" stroke-linecap="round" stroke-linejoin="round"/></svg>Recalcular</button>`);
  if (!window.PlanCloudRPC) return head + card(`<div class="p-8 text-center text-sm text-ink-2">La carga diaria se calcula en la nube con los proyectos activos de ModulArq Procesos. <b>Ingresá</b> con tu cuenta para verla.</div>`);
  if (!CD.at && !CD.busy) { queueMicrotask(cdLoad); }
  if (CD.err) return head + `<div role="alert" class="rounded-md border border-bad/40 bg-bad-soft px-4 py-3 text-sm text-bad">No se pudo calcular la carga: ${esc(CD.err)}</div>`;
  if (!CD.data) return head + card('<div class="h-40 animate-pulse"></div>');
  const days = CD.data.dias || [];
  if (!days.length) return head + card('<div class="p-8 text-center text-sm text-ink-2">No hay días hábiles en el horizonte elegido.</div>');
  const di = Math.min(CD.di, days.length - 1), day = days[di];
  const stat = d => { const ops = (d.operarios || []).filter(o => !o.sub); const cap = ops.reduce((a, o) => a + o.cap, 0), used = ops.reduce((a, o) => a + o.usado, 0); return { cap, used, n: (d.tareas || []).length, wait: (d.esperan || []).length, done: (d.tareas || []).filter(t => t.completa).length }; };
  const S0 = stat(day);
  const strip = `<div class="flex gap-2 overflow-x-auto pb-1 mb-4" role="tablist" aria-label="Días">${days.map((d, i) => { const s = stat(d), on = i === di, u = s.cap ? s.used / s.cap : 0; return `<button role="tab" aria-selected="${on}" data-cd="day" data-v="${i}" class="flex-none w-36 text-left rounded-lg border px-3 py-2 transition-colors ${on ? 'border-accent bg-accent-soft' : 'border-line bg-surface hover:bg-surface-2'}"><div class="text-sm font-semibold capitalize ${on ? 'text-accent' : ''}">${i === 0 && CD.span > 1 ? 'Hoy · ' : ''}${esc(cdDay(d.fecha))}</div><div class="text-xs text-ink-3 mt-0.5">${s.n} tareas · ${s.wait ? `<span class="text-warn">${s.wait} esperan</span>` : 'sin espera'}</div><div class="mt-1.5 flex items-center gap-2"><span class="flex-1">${cdBar(s.used, s.cap)}</span><span class="text-xs num text-ink-2">${pct(u)}</span></div></button>`; }).join('')}</div>`;
  // agrupación por proyecto
  const groups = new Map();
  (day.tareas || []).forEach(t => { if (!groups.has(t.pid)) groups.set(t.pid, { pid: t.pid, name: t.proyecto, prio: t.prio, tareas: [], esperan: [], sinT: [], min: 0 }); const g = groups.get(t.pid); g.tareas.push(t); g.min += t.min_hombre ?? t.min; });
  (day.esperan || []).forEach(t => { if (!groups.has(t.pid)) groups.set(t.pid, { pid: t.pid, name: t.proyecto, prio: 2, tareas: [], esperan: [], sinT: [], min: 0 }); groups.get(t.pid).esperan.push(t); });
  const sinT = day.sin_tiempo || [];
  sinT.forEach(t => { if (!groups.has(t.pid)) groups.set(t.pid, { pid: t.pid, name: t.proyecto, prio: t.prio || 2, tareas: [], esperan: [], sinT: [], min: 0 }); groups.get(t.pid).sinT.push(t); });
  const G = [...groups.values()].sort((a, b) => a.prio - b.prio || b.min - a.min);
  const kpi = (l, v, s) => `<div class="rounded-lg border border-line bg-surface px-4 py-3 shadow-sm"><div class="text-xs font-medium text-ink-3 uppercase tracking-wide">${l}</div><div class="text-xl font-semibold num mt-0.5">${v}</div><div class="text-xs text-ink-3">${s}</div></div>`;
  const kpis = `<div class="grid grid-cols-2 lg:grid-cols-4 gap-3 mb-4">${kpi('Tareas que entran', S0.n, `${S0.done} se terminan en el día`)}${kpi('No entran', S0.wait, 'pasan al día siguiente')}${kpi('Carga de planta', pct(S0.cap ? S0.used / S0.cap : 0), `${cdHm(S0.used)} de ${cdHm(S0.cap)}`)}${kpi('Proyectos con trabajo', G.filter(g => g.tareas.length).length, `de ${G.length} con tareas listas`)}</div>`;
  const tabs = `<div class="inline-flex rounded-md border border-line bg-surface-2 p-0.5 mb-4" role="group" aria-label="Agrupar">${[['proy', 'Por proyecto'], ['op', 'Por operario']].map(([v, l]) => `<button data-cd="view" data-v="${v}" aria-pressed="${CD.view === v}" class="rounded px-3 py-1 text-sm font-medium transition-colors ${CD.view === v ? 'bg-surface text-ink shadow-sm' : 'text-ink-2 hover:text-ink'}">${l}</button>`).join('')}</div>`;
  const aviso = sinT.length ? `<div role="status" class="mb-4 flex items-start gap-2 rounded-lg border border-warn/40 bg-warn-soft px-4 py-3 text-sm text-ink"><svg viewBox="0 0 20 20" class="w-4 h-4 mt-0.5 flex-none text-warn" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><path d="M10 3l7.5 13.5h-15z" stroke-linejoin="round"/><path d="M10 8.5v3.5M10 14.2v.1" stroke-linecap="round"/></svg><span><b>${sinT.length} ${sinT.length === 1 ? 'tarea sin tiempo medido' : 'tareas sin tiempo medido'}</b> este día: no ${sinT.length === 1 ? 'suma' : 'suman'} horas, así que la carga real es mayor que la calculada.</span></div>` : '';
  const lot = t => (t.lotes > 1 ? `Lote ${t.lote}` : '');
  const chip = (cls, txt) => `<span class="flex-none rounded px-1.5 text-[11px] font-semibold ${cls}">${txt}</span>`;
  let body;
  if (CD.view === 'proy') {
    body = G.length ? `<div class="space-y-3">${G.map(g => {
      const folded = !!CD.fold[g.pid]; const P = CD_PRIO[g.prio] || CD_PRIO[2];
      const rows = folded ? '' : g.tareas.map(t => `<div class="grid grid-cols-[minmax(0,1fr)_auto] md:grid-cols-[minmax(0,1fr)_minmax(0,18rem)_6rem] items-center gap-x-3 px-4 py-2 border-t border-line-2 text-sm"><div class="min-w-0"><div class="flex items-center gap-1.5"><span class="truncate" title="${esc(t.tarea)}">${esc(t.tarea)}</span>${t.completa ? chip('bg-ok-soft text-ok', 'termina') : chip('bg-accent-soft text-accent', 'avanza · quedan ' + cdHm(t.resta))}${t.sub ? chip('bg-signal-soft text-signal', 'subcontrato') : ''}</div><div class="text-xs text-ink-3 truncate">${esc([lot(t), cdStage(t.etapa)].filter(Boolean).join(' · '))}<span class="md:hidden"> · ${esc((t.operarios || []).map(o => o.nombre).join(', '))}</span></div></div><div class="hidden md:flex flex-wrap gap-1 min-w-0">${(t.operarios || []).map(o => `<span class="rounded-full bg-surface-2 border border-line px-2 py-0.5 text-xs">${esc(o.nombre)} · ${cdHm(o.min)}</span>`).join('')}</div><span class="text-right text-xs num text-ink-2">${cdHm(t.min)}${t.personas > 1 ? `<span class="block text-ink-3">${t.personas} personas</span>` : ''}</span></div>`).join('')
        + g.esperan.map(t => `<div class="flex items-center gap-2 px-4 py-1.5 border-t border-line-2 text-sm bg-warn-soft/40"><svg viewBox="0 0 20 20" class="w-3.5 h-3.5 flex-none text-warn" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="10" cy="10" r="7"/><path d="M10 6.5V10l2.5 1.5" stroke-linecap="round"/></svg><span class="truncate text-ink-2" title="${esc(t.tarea)}">${esc(t.tarea)}</span><span class="hidden sm:inline text-xs text-ink-3 truncate">${esc([t.lote > 1 ? 'Lote ' + t.lote : '', cdStage(t.etapa)].filter(Boolean).join(' · '))}</span><span class="ml-auto flex-none text-xs text-warn">${esc(t.motivo)}</span></div>`).join('')
        + g.sinT.map(t => `<div class="flex items-center gap-2 px-4 py-1.5 border-t border-line-2 text-sm"><span class="truncate text-ink-2" title="${esc(t.tarea)}">${esc(t.tarea)}</span><span class="hidden sm:inline text-xs text-ink-3 truncate">${esc([lot(t), cdStage(t.etapa)].filter(Boolean).join(' · '))}</span><span class="ml-auto flex-none text-xs text-ink-3">sin tiempo medido</span></div>`).join('');
      return card(`<button data-cd="fold" data-v="${esc(g.pid)}" aria-expanded="${!folded}" class="w-full flex items-center gap-2 px-4 py-2.5 text-left"><svg viewBox="0 0 20 20" class="w-3.5 h-3.5 text-ink-3 transition-transform ${folded ? '' : 'rotate-90'}" fill="none" stroke="currentColor" stroke-width="2"><path d="M7.5 5l5 5-5 5" stroke-linecap="round" stroke-linejoin="round"/></svg><span class="font-semibold truncate">${esc(g.name)}</span>${chip(P[1], P[0])}<span class="ml-auto flex-none text-xs text-ink-3"><span class="hidden sm:inline">${g.tareas.length} tareas · </span><span class="num">${cdHm(g.min)}</span><span class="hidden sm:inline"> hombre${g.sinT.length ? ` · ${g.sinT.length} sin tiempo` : ''}</span>${g.esperan.length ? `<span class="text-warn"> · ${g.esperan.length} esperan</span>` : ''}</span></button>${rows}`, 'overflow-hidden');
    }).join('')}</div>` : card('<div class="p-8 text-center text-sm text-ink-2">No hay tareas listas para este día.</div>');
  } else {
    const ops = (day.operarios || []).map(o => ({ ...o, tareas: (day.tareas || []).filter(t => (t.operarios || []).some(x => x.id === o.id)).map(t => ({ ...t, mio: ((t.operarios || []).find(x => x.id === o.id) || {}).min || 0 })) })).filter(o => !o.sub || o.tareas.length);
    body = `<div class="grid gap-3 md:grid-cols-2">${ops.map(o => card(`<div class="px-4 py-2.5"><div class="flex items-center gap-2"><span class="font-semibold truncate">${esc(o.nombre)}</span>${o.sub ? chip('bg-signal-soft text-signal', 'subcontrato') : ''}<span class="ml-auto text-xs num text-ink-2">${cdHm(o.usado)} / ${cdHm(o.cap)}</span></div><div class="mt-1.5">${cdBar(o.usado, o.cap)}</div></div>${o.tareas.length ? o.tareas.map(t => `<div class="flex items-center gap-2 px-4 py-1.5 border-t border-line-2 text-sm"><div class="min-w-0 flex-1"><div class="truncate" title="${esc(t.tarea)}">${esc(t.tarea)}</div><div class="text-xs text-ink-3 truncate">${esc([t.proyecto, lot(t), cdStage(t.etapa)].filter(Boolean).join(' · '))}</div></div><span class="flex-none text-xs num text-ink-2">${cdHm(t.mio)}</span></div>`).join('') : `<div class="px-4 py-3 border-t border-line-2 text-sm text-ink-3">Sin tareas: ${cdHm(o.cap - o.usado)} libres.</div>`}`, 'overflow-hidden')).join('')}</div>`;
  }
  const foot = `<p class="mt-4 text-xs text-ink-3">Calculado ${new Date(CD.data.generado).toLocaleTimeString('es-AR', { hour: '2-digit', minute: '2-digit' })} · ${CD.data.pendientes} tareas pendientes en total. El tiempo de cada tarea es su duración con las personas indicadas; cada una ocupa ese tiempo completo. Las tareas sin operario asignado toman horas libres de quien tenga la especialidad; los trabajos interiores de subcontratistas no se superponen con los de planta en el mismo módulo. Se actualiza sola al cambiar el plan o el avance en Procesos.</p>`;
  return head + strip + kpis + aviso + tabs + body + foot;
};
