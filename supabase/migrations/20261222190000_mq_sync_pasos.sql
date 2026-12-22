-- Sincronización Planificador → Procesos en pasos chicos.
-- Antes, un guardado recalculaba todos los formatos y proyectos en una sola operación. Ahora el guardado solo anota
-- qué cambió en private.mq_sync_queue y las apps piden los pasos de a uno (public.mq_sync_step):
--   a_formato   calcula un formato y deja el resultado guardado en la cola
--   b_publicar  pasa juntos todos los formatos calculados a settings (un solo registro de historial y un solo aviso)
--   c_proyecto  actualiza un proyecto
-- Cada paso se reserva en la transacción anterior: si el servidor se corta, el intento ya quedó contado y a los
-- 3 intentos el paso se detiene en lugar de volver a cortarlo.

create table if not exists private.mq_sync_queue (
  kind text not null check (kind in ('a_formato', 'b_publicar', 'c_proyecto')),
  key text not null,                                  -- id del modelo, '*' o id del proyecto
  queued_at timestamptz not null default clock_timestamp(),
  token uuid, claimed_at timestamptz,
  tries int not null default 0,
  ready boolean not null default false,               -- formato ya calculado, falta publicarlo
  fkey text, base text, result jsonb,                 -- formato, huella de la versión usada y resultado
  error text,
  primary key (kind, key)
);
alter table private.mq_sync_queue enable row level security;
revoke all on private.mq_sync_queue from public, anon, authenticated;

-- Mismo resultado que antes, sin normalizar todo el equipo por cada asignación
create or replace function private.mq_person(plan jsonb, wid text, names text[])
returns text language plpgsql stable set search_path to '' as $$
declare w jsonb; nm text; c text; k text;
begin
  select x into w from jsonb_array_elements(plan->'workers') x where x->>'id' = wid limit 1;
  if w is null then return null; end if;
  nm := btrim(regexp_replace(w->>'name', '\s*\(.*\)\s*$', ''));
  foreach c in array coalesce(names, '{}') loop
    if split_part(c, ' · ', 1) = nm then return c; end if;
  end loop;
  k := private.mq_nk(nm);
  foreach c in array coalesce(names, '{}') loop
    if private.mq_nk(split_part(c, ' · ', 1)) = k then return c; end if;
  end loop;
  return nm;
end $$;

-- Anota lo que hay que recalcular. Sin plan anterior, o si cambió algo común a todos (equipo, cuadrillas…), va todo.
create or replace function private.mq_sync_enqueue(plan jsonb, prev jsonb, do_formats boolean)
returns void language plpgsql security definer set search_path to '' as $$
declare todo boolean; mods text[];
begin
  todo := prev is null or exists (select 1 from unnest(array['stdPos', 'crews', 'workers', 'timeStudy']) f where (plan->f) is distinct from (prev->f));
  select coalesce(array_agg(m->>'id'), '{}') into mods from jsonb_array_elements(plan->'models') m
   where todo or not exists (select 1 from jsonb_array_elements(prev->'models') o where o = m);
  if do_formats then
    insert into private.mq_sync_queue as q (kind, key)
    select kind, key from (
      select 'a_formato' as kind, m->>'id' as key from jsonb_array_elements(plan->'models') m where m->>'src' is not null and m->>'id' = any(mods)
      union select 'b_publicar', '*' from jsonb_array_elements(plan->'models') m where m->>'src' is not null and m->>'id' = any(mods)) z
    order by 1, 2
    on conflict (kind, key) do update set queued_at = clock_timestamp(), token = null, claimed_at = null, tries = 0,
      ready = false, fkey = null, base = null, result = null, error = null;
  end if;
  insert into private.mq_sync_queue as q (kind, key)
  select distinct 'c_proyecto', p->>'src' from jsonb_array_elements(plan->'projects') p
   where p->>'src' is not null and p->>'model' is not null
     and (p->>'model' = any(mods) or not exists (select 1 from jsonb_array_elements(prev->'projects') o where o = p))
  order by 2
  on conflict (kind, key) do update set queued_at = clock_timestamp(), token = null, claimed_at = null, tries = 0, error = null;
end $$;

-- Se conserva el nombre para quienes ya la llaman: ahora solo anota
create or replace function private.mq_plan_to_procesos(plan jsonb, do_formats boolean)
returns void language sql security definer set search_path to '' as $$ select private.mq_sync_enqueue(plan, null, do_formats) $$;

create or replace function private.mq_trg_plan()
returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if coalesce(current_setting('mq.sync', true), '') = '1' or new.id <> 'principal' then return null; end if;
  if (old.data->'models') is distinct from (new.data->'models') or (old.data->'stdPos') is distinct from (new.data->'stdPos')
     or (old.data->'crews') is distinct from (new.data->'crews') or (old.data->'workers') is distinct from (new.data->'workers')
     or (old.data->'projects') is distinct from (new.data->'projects') or (old.data->'timeStudy') is distinct from (new.data->'timeStudy') then
    perform private.mq_sync_enqueue(new.data, old.data, true);
  end if;
  return null;
end $$;

create or replace function private.mq_sync_names(sh jsonb)
returns text[] language sql stable security definer set search_path to '' as $$
  select array(select distinct v from (
      select jsonb_array_elements_text(sh->'team') v
      union select x->>'role' from public.projects pj, jsonb_array_elements(pj.data->'flow'->'nodes') x
       where pj.deleted_at is null and coalesce(x->>'role', '') not in ('', 'Sin asignar')) q)
$$;

-- Calcula un formato. Devuelve el formato completo, o null si no cambia.
create or replace function private.mq_sync_format(plan jsonb, m jsonb, fm jsonb, names text[])
returns jsonb language plpgsql stable security definer set search_path to '' as $$
declare k text := m->>'src'; cur jsonb := fm->k; std boolean; tset text[]; fset text[]; nf jsonb; ng jsonb; at jsonb := to_jsonb((extract(epoch from now()) * 1000)::bigint);
begin
  std := exists (select 1 from jsonb_array_elements(m->'tasks') t where coalesce(t->>'src', '') like 'listado-%');
  if k is null or (not std and cur is null) then return null; end if;
  if std then
    tset := array(select distinct private.mq_nk(t->>'name') from jsonb_array_elements(m->'tasks') t order by 1);
    fset := array(select distinct private.mq_nk(x->>'label') from jsonb_array_elements(coalesce(cur->'flow'->'nodes', '[]')) x
                  where x->>'type' = 'task' and private.mq_nk(x->>'label') not in ('planos y documentacion tecnica', 'provision de bases de hormigon proveedor externo', 'acopio de materiales') order by 1);
  end if;
  if std and (cur is null or tset is distinct from fset) then
    nf := private.mq_build_flow(plan, m, cur->'flow', jsonb_build_array(fm->'Planta Libre|Planta Libre con toilette'->'flow',
            fm->'Alta Montaña|Planta Libre reforzada'->'flow', fm->'Planta Libre|Planta Libre'->'flow'), plan->'crews'->0, names, '{}');
    if coalesce(nf->>'workflowTitle', '') = '' then nf := nf || jsonb_build_object('workflowTitle', (m->>'name') || ': secuencia del Planificador', 'description', ''); end if;
    nf := jsonb_set(nf, '{phaseInfo}', private.mq_phase_cycles(nf, 450, private.mq_fmods(k)));
    ng := private.mq_fresh_gantt(nf);
    return coalesce(cur, '{}') || jsonb_build_object('tipo', m->>'type', 'modelo', btrim(m->>'name'), 'flow', ng->'flow', 'gantt', ng->'gantt',
             'mods', coalesce(cur->'mods', '1'::jsonb), 'from', 'Planificador', 'auto', true, 'updatedAt', at);
  end if;
  nf := private.mq_apply_flow(plan, m, cur->'flow', plan->'crews'->0, names, true);
  nf := jsonb_set(nf, '{phaseInfo}', private.mq_phase_cycles(nf, 450, private.mq_fmods(k)));
  if nf is not distinct from cur->'flow' then return null; end if;
  return cur || jsonb_build_object('flow', nf, 'updatedAt', at);
end $$;

-- Actualiza un proyecto. false = otra persona lo está guardando en este momento.
create or replace function private.mq_sync_project(plan jsonb, m jsonb, pr jsonb, sh jsonb, names text[])
returns boolean language plpgsql security definer set search_path to '' as $$
declare p record; crew jsonb; done_ids text[]; nf jsonb;
begin
  if m is null then return true; end if;
  select x into crew from jsonb_array_elements(plan->'crews') x where x->>'id' = pr->'crews'->>0 limit 1;
  crew := coalesce(crew, plan->'crews'->0);
  select pj.id, pj.data into p from public.projects pj where pj.id = pr->>'src' for update skip locked;
  if not found then return not exists (select 1 from public.projects pj where pj.id = pr->>'src'); end if;
  for p in select pj.id, pj.data from public.projects pj where pj.id = pr->>'src' and pj.deleted_at is null and pj.data->>'status' = 'Activo' loop
    select array(select g.node_id from public.progress g where g.project_id = p.id and g.done
                 union select x->>'id' from jsonb_array_elements(p.data->'flow'->'nodes') x where (x->>'done')::boolean) into done_ids;
    nf := private.mq_apply_proj(plan, m, p.data->'flow', crew, names, done_ids, private.mq_proj_factor(p.data, sh->'formats'));
    nf := jsonb_set(nf, '{phaseInfo}', private.mq_phase_cycles(nf, 450, private.mq_fmods((p.data->>'tipo') || '|' || (p.data->>'modelo'))));
    if nf is distinct from p.data->'flow' then
      update public.projects set data = jsonb_set(data, '{flow}', nf) where id = p.id;
    end if;
  end loop;
  return true;
end $$;

-- Hace el paso reservado con ese token. false = hay que esperar (una fila está ocupada).
create or replace function private.mq_sync_run(j private.mq_sync_queue)
returns boolean language plpgsql security definer set search_path to '' as $$
declare plan jsonb; sh jsonb; m jsonb; pr jsonb; r jsonb; ks text[];
begin
  if j.kind = 'b_publicar' then
    select s.data into sh from public.settings s where s.key = 'shared' for update skip locked;
    if not found then return not exists (select 1 from public.settings s where s.key = 'shared'); end if;
    -- si alguien editó un formato después del cálculo, ese se vuelve a calcular; dos modelos con el mismo formato van de a uno
    select array_agg(key), jsonb_object_agg(fkey, result) filter (where result is not null) into ks, r from (
      select distinct on (fkey) key, fkey, result from private.mq_sync_queue
       where kind = 'a_formato' and ready and base is not distinct from md5((sh->'formats'->fkey)::text) order by fkey, key) z;
    if r is not null then
      update public.settings set data = jsonb_set(data, '{formats}', coalesce(data->'formats', '{}') || r) where key = 'shared';
    end if;
    delete from private.mq_sync_queue where kind = 'a_formato' and key = any(ks);
    update private.mq_sync_queue set ready = false, result = null, base = null, token = null, claimed_at = null, tries = 0 where kind = 'a_formato' and ready;
    if found then return false; end if;
    delete from private.mq_sync_queue where kind = j.kind and key = j.key;
    return true;
  end if;

  select data into plan from public.planner_plans where id = 'principal';
  select s.data into sh from public.settings s where s.key = 'shared';
  if j.kind = 'a_formato' then
    select x into m from jsonb_array_elements(plan->'models') x where x->>'id' = j.key limit 1;
    if m->>'src' is null or sh is null then
      delete from private.mq_sync_queue where kind = j.kind and key = j.key; return true;
    end if;
    r := private.mq_sync_format(plan - 'models' - 'projects', m, coalesce(sh->'formats', '{}'), private.mq_sync_names(sh));
    update private.mq_sync_queue set ready = true, token = null, claimed_at = null, error = null,
      fkey = m->>'src', base = md5((sh->'formats'->(m->>'src'))::text), result = r where kind = j.kind and key = j.key;
    return true;
  end if;

  select x into pr from jsonb_array_elements(plan->'projects') x where x->>'src' = j.key limit 1;
  select x into m from jsonb_array_elements(plan->'models') x where x->>'id' = pr->>'model' limit 1;
  if not private.mq_sync_project(plan - 'models' - 'projects', m, pr, sh, private.mq_sync_names(sh)) then return false; end if;
  delete from private.mq_sync_queue where kind = j.kind and key = j.key;
  return true;
end $$;

-- Un paso: hace el reservado con p_token (si hay) y reserva el siguiente. Devuelve su token y cuánto falta.
create or replace function private.mq_sync_next(p_token uuid)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare j private.mq_sync_queue; prev text := coalesce(current_setting('mq.sync', true), ''); nx uuid; ok boolean; wait boolean := false; msg text;
begin
  if not exists (select 1 from private.mq_sync_queue) then return jsonb_build_object('pendientes', 0, 'detenidos', 0); end if;
  if not pg_try_advisory_xact_lock(hashtext('mq_sync')) then
    return jsonb_build_object('pendientes', (select count(*) from private.mq_sync_queue where not ready and tries <= 3), 'detenidos', 0, 'esperar', true);
  end if;
  if p_token is not null then
    select * into j from private.mq_sync_queue where token = p_token for update;
    if found then
      begin
        perform set_config('mq.sync', '1', true);
        ok := private.mq_sync_run(j);
        if not ok then -- ocupado: no cuenta como intento
          update private.mq_sync_queue set token = null, claimed_at = null, tries = greatest(tries - 1, 0) where kind = j.kind and key = j.key;
          wait := true;
        end if;
      exception when others then
        get stacked diagnostics msg = message_text;
        update private.mq_sync_queue set token = null, claimed_at = null, error = left(msg, 400) where kind = j.kind and key = j.key;
        raise warning 'mq_sync % %: %', j.kind, j.key, msg;
      end;
      perform set_config('mq.sync', prev, true);
    end if;
  end if;
  -- siguiente: formatos, después publicar, después proyectos. Un paso reservado por otra pestaña se retoma al minuto.
  select * into j from private.mq_sync_queue where not ready and tries < 3 order by kind, queued_at, key limit 1 for update;
  if found and exists (select 1 from private.mq_sync_queue where token is not null and claimed_at > clock_timestamp() - interval '1 minute' and tries <= 3) then
    wait := true;
  elsif found then
    nx := gen_random_uuid();
    update private.mq_sync_queue set token = nx, claimed_at = clock_timestamp(), tries = tries + 1 where kind = j.kind and key = j.key;
  end if;
  return (select jsonb_build_object('token', nx, 'esperar', wait,
      'pendientes', count(*) filter (where not ready and (tries < 3 or token is not null and claimed_at > clock_timestamp() - interval '1 minute')),
      'detenidos', count(*) filter (where not ready and tries >= 3 and (token is null or claimed_at <= clock_timestamp() - interval '1 minute')))
    from private.mq_sync_queue);
end $$;

create or replace function public.mq_sync_step(p_token uuid default null)
returns jsonb language plpgsql security definer set search_path to '' as $$
begin
  if not private.is_member() then raise exception 'Sin permiso' using errcode = '42501'; end if;
  return private.mq_sync_next(p_token);
end $$;

-- Vuelve a intentar lo que quedó detenido (solo administradores)
create or replace function public.mq_sync_retry()
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not private.is_admin() then raise exception 'Sin permiso' using errcode = '42501'; end if;
  update private.mq_sync_queue set tries = 0, token = null, claimed_at = null, error = null where not ready and tries >= 3;
end $$;

revoke all on function private.mq_sync_enqueue(jsonb, jsonb, boolean), private.mq_plan_to_procesos(jsonb, boolean), private.mq_sync_names(jsonb),
  private.mq_sync_format(jsonb, jsonb, jsonb, text[]), private.mq_sync_project(jsonb, jsonb, jsonb, jsonb, text[]),
  private.mq_sync_run(private.mq_sync_queue), private.mq_sync_next(uuid), private.mq_trg_plan() from public, anon, authenticated;
revoke all on function public.mq_sync_step(uuid), public.mq_sync_retry() from public, anon;
grant execute on function public.mq_sync_step(uuid), public.mq_sync_retry() to authenticated;
