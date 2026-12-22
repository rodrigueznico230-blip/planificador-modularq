-- Fase C2 · Tiempos por ID de tarea y modelos de garita.
--  1. Cada tarea del flujo de Procesos guarda en «tid» el ID de la planilla (T37…). El cruce es por ese ID y,
--     si la tarea todavía no lo tiene, por nombre. Los modelos personalizados siguen cruzando por nombre.
--  2. Los proyectos reciben también la espera de la planilla, y una tarea del estándar sin medir queda en 0
--     (nunca con un tiempo genérico). Las tareas ya realizadas conservan su registro.
--  3. Un modelo con «base» hereda HH y espera de otro: el refugio de Barrick usa los tiempos de la Garita.
-- Los datos (modelos de garita y proyectos) van en las dos migraciones siguientes.

create or replace function private.mq_is_std(t jsonb)
returns boolean language sql immutable set search_path to '' as $$ select coalesce(t->>'src', '') like 'listado-%' $$;

-- Etapa de Procesos que corresponde a cada estación (solo para desempatar nombres repetidos del estándar)
create or replace function private.mq_st_phase(st text)
returns text language sql immutable set search_path to '' as $$
  select case st when 'E4' then 'aberturas puertas' when 'E6' then 'divisiones interiores' end
$$;

-- Tarea del modelo que corresponde a una tarea del flujo
create or replace function private.mq_find_task(m jsonb, n jsonb)
returns jsonb language plpgsql immutable set search_path to '' as $$
declare r jsonb; k text;
begin
  if m is null or n is null then return null; end if;
  if coalesce(n->>'tid', '') <> '' then
    select x into r from jsonb_array_elements(m->'tasks') x where x->>'id' = n->>'tid' and private.mq_is_std(x) limit 1;
    if r is not null then return r; end if;
  end if;
  -- primero el nombre idéntico, que casi no cuesta; normalizar todos los nombres solo si no aparece
  select x into r from jsonb_array_elements(m->'tasks') with ordinality q(x, o) where x->>'name' = n->>'label'
   order by (private.mq_is_std(x) and private.mq_st_phase(x->>'station') = private.mq_phname(n->>'phase')) desc nulls last, o limit 1;
  if r is not null then return r; end if;
  k := private.mq_nk(n->>'label');
  select x into r from jsonb_array_elements(m->'tasks') with ordinality q(x, o) where private.mq_nk(x->>'name') = k
   order by (private.mq_is_std(x) and private.mq_st_phase(x->>'station') = private.mq_phname(n->>'phase')) desc nulls last, o limit 1;
  return r;
end $$;

-- Tarea del flujo que corresponde a una tarea del modelo
create or replace function private.mq_find_node(nodes jsonb, t jsonb)
returns jsonb language plpgsql immutable set search_path to '' as $$
declare r jsonb; k text; std boolean := private.mq_is_std(t);
begin
  if std then
    select x into r from jsonb_array_elements(nodes) x where x->>'tid' = t->>'id' and x->>'type' in ('task', 'decision') limit 1;
    if r is not null then return r; end if;
  end if;
  select x into r from jsonb_array_elements(nodes) with ordinality q(x, o)
   where x->>'type' in ('task', 'decision') and x->>'label' = t->>'name' and (not std or coalesce(x->>'tid', '') = '')
   order by (std and private.mq_st_phase(t->>'station') = private.mq_phname(x->>'phase')) desc nulls last, o limit 1;
  if r is not null then return r; end if;
  k := private.mq_nk(t->>'name');
  select x into r from jsonb_array_elements(nodes) with ordinality q(x, o)
   where x->>'type' in ('task', 'decision') and private.mq_nk(x->>'label') = k and (not std or coalesce(x->>'tid', '') = '')
   order by (std and private.mq_st_phase(t->>'station') = private.mq_phname(x->>'phase')) desc nulls last, o limit 1;
  return r;
end $$;

create or replace function private.mq_set_tid(n jsonb, t jsonb)
returns jsonb language sql immutable set search_path to '' as $$
  select case when t is null then n when private.mq_is_std(t) then n || jsonb_build_object('tid', t->>'id') else n - 'tid' end
$$;

revoke all on function private.mq_is_std(jsonb), private.mq_st_phase(text), private.mq_find_task(jsonb, jsonb),
  private.mq_find_node(jsonb, jsonb), private.mq_set_tid(jsonb, jsonb) from public;
-- la carga diaria corre con los permisos de quien la consulta
grant execute on function private.mq_is_std(jsonb), private.mq_st_phase(text), private.mq_find_task(jsonb, jsonb) to authenticated;

-- Mismo resultado que antes, sin normalizar todo el equipo por cada asignación (era buena parte del costo de sincronizar)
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

-- Parches sobre las funciones vigentes: si un fragmento no aparece exactamente una vez, no se cambia nada.
do $do$
declare r record; s text; f text := '';
begin
  create temp table _rep (i serial, fn text, a text, b text) on commit drop;
  insert into _rep(fn, a, b) values
  ('private.mq_apply_flow(jsonb,jsonb,jsonb,jsonb,text[],boolean)',
   'select x into t from jsonb_array_elements(m->''tasks'') x where private.mq_nk(x->>''name'') = private.mq_nk(n->>''label'') limit 1;',
   't := private.mq_find_task(m, n); n := private.mq_set_tid(n, t);'),
  ('private.mq_apply_flow_pend(jsonb,jsonb,jsonb,jsonb,text[],text[])',
   'select x into t from jsonb_array_elements(m->''tasks'') x where private.mq_nk(x->>''name'') = private.mq_nk(n->>''label'') limit 1;',
   't := private.mq_find_task(m, n);'),
  ('private.mq_apply_proj(jsonb,jsonb,jsonb,jsonb,text[],text[],numeric)',
   'select x into t from jsonb_array_elements(m->''tasks'') x where private.mq_nk(x->>''name'') = private.mq_nk(n->>''label'') limit 1;',
   't := private.mq_find_task(m, n); n := private.mq_set_tid(n, t);'),
  ('private.mq_apply_proj(jsonb,jsonb,jsonb,jsonb,text[],text[],numeric)',
   'if not ((n->>''id'') = any(coalesce(done_ids, ''{}''))) then',
   'if not ((n->>''id'') = any(coalesce(done_ids, ''{}''))) then
          -- estándar: sin medición queda en 0, y la espera sale de la planilla
          if private.mq_is_std(t) then
            n := n || jsonb_build_object(''minutes'', round(coalesce(tm, 0) * coalesce(factor, 1), 1)::float8,
                                         ''delay'', round(coalesce(nullif(t->>''wait'', '''')::numeric, 0) * 60 * coalesce(factor, 1), 1)::float8);
          end if;'),
  ('private.mq_build_flow(jsonb,jsonb,jsonb,jsonb,jsonb,text[],text[])',
   'select x into base from jsonb_array_elements(allold) x where private.mq_nk(x->>''label'')=private.mq_nk(t->>''name'') and private.mq_phname(x->>''phase'')=private.mq_nk(stmap->>s) and not ((x->>''id'') = any(used)) limit 1;',
   'if private.mq_is_std(t) then
      select x into base from jsonb_array_elements(allold) x where x->>''tid'' = t->>''id'' and x->>''type'' = ''task'' and not ((x->>''id'') = any(used)) limit 1;
    end if;
    if base is null then
      select x into base from jsonb_array_elements(allold) x where private.mq_nk(x->>''label'')=private.mq_nk(t->>''name'') and private.mq_phname(x->>''phase'')=private.mq_nk(stmap->>s) and not ((x->>''id'') = any(used)) limit 1;
    end if;'),
  ('private.mq_build_flow(jsonb,jsonb,jsonb,jsonb,jsonb,text[],text[])',
   'if not (nid = any(coalesce(done_ids,''{}''))) then',
   'n := private.mq_set_tid(n - ''tid'', t);
    if not (nid = any(coalesce(done_ids,''{}''))) then'),
  ('private.mq_procesos_to_plan(jsonb,jsonb)',
   'select x into n from jsonb_array_elements(new_fm->k->''flow''->''nodes'') x where x->>''type'' in (''task'',''decision'') and private.mq_nk(x->>''label'') = private.mq_nk(t->>''name'') limit 1;',
   'n := private.mq_find_node(new_fm->k->''flow''->''nodes'', t);'),
  ('private.mq_pick_model(jsonb,jsonb)',
   'exists (
           select 1 from jsonb_array_elements(coalesce(m->''tasks'', ''[]'')) t where private.mq_nk(t->>''name'') = private.mq_nk(n->>''label''))',
   'private.mq_find_task(m, n) is not null'),
  -- los pausados también reciben los tiempos, para que al activarlos estén al día; sus etapas no se recalculan
  ('private.mq_plan_to_procesos(jsonb,boolean)', 'and pj.data->>''status'' = ''Activo'' loop', 'and pj.data->>''status'' in (''Activo'', ''Pausado'') loop'),
  ('private.mq_plan_to_procesos(jsonb,boolean)',
   'nf := jsonb_set(nf, ''{phaseInfo}'', private.mq_phase_cycles(nf, 450, private.mq_fmods((p.data->>''tipo'') || ''|'' || (p.data->>''modelo''))));',
   'if p.data->>''status'' = ''Activo'' then nf := jsonb_set(nf, ''{phaseInfo}'', private.mq_phase_cycles(nf, 450, private.mq_fmods((p.data->>''tipo'') || ''|'' || (p.data->>''modelo'')))); end if;'),
  ('public.mq_plan_carga(date,integer)',
   'rowsx as (
      select x, o,', 'rowsx as materialized (
      select x, o, private.mq_find_task(pr.model, x) as mt,'),
  ('public.mq_plan_carga(date,integer)',
   '(select t2->>''skill'' from jsonb_array_elements(pr.model->''tasks'') t2 where private.mq_nk(t2->>''name'') = private.mq_nk(x->>''label'') limit 1)',
   'mt->>''skill'''),
  ('public.mq_plan_carga(date,integer)',
   '(select nullif(t3->>''cmax'', '''')::int from jsonb_array_elements(pr.model->''tasks'') t3 where t3->>''src'' like ''listado-%'' and private.mq_nk(t3->>''name'') = private.mq_nk(x->>''label'') limit 1)',
   'case when private.mq_is_std(mt) then nullif(mt->>''cmax'', '''')::int end');
  for r in select * from _rep order by fn, i loop
    if r.fn <> f then
      if f <> '' then execute s; end if;
      f := r.fn; s := pg_get_functiondef(f::regprocedure);
    end if;
    if position(r.b in s) > 0 and position(r.a in replace(s, r.b, '')) = 0 then continue; end if; -- ya aplicado
    if length(s) - length(replace(s, r.a, '')) <> length(r.a) then raise exception '% · fragmento ausente o repetido: %', r.fn, left(r.a, 80); end if;
    s := replace(s, r.a, r.b);
  end loop;
  execute s;
  drop table _rep;
end $do$;

-- Modelos con «base»: HH y espera de las tareas del estándar salen siempre del modelo base
create or replace function private.mq_inherit(models jsonb)
returns jsonb language sql immutable set search_path to '' as $$
  select coalesce(jsonb_agg(case when b.x is null then m.x else jsonb_set(m.x, '{tasks}', (
      select coalesce(jsonb_agg(case when private.mq_is_std(t.x) and bt.x is not null
               then t.x || jsonb_build_object('hh', bt.x->'hh', 'wait', bt.x->'wait') else t.x end order by t.o), '[]')
        from jsonb_array_elements(m.x->'tasks') with ordinality t(x, o)
        left join lateral (select y as x from jsonb_array_elements(b.x->'tasks') y where y->>'id' = t.x->>'id' and private.mq_is_std(y) limit 1) bt on true)) end
    order by m.o), '[]')
  from jsonb_array_elements(models) with ordinality m(x, o)
  left join lateral (select y as x from jsonb_array_elements(models) y where y->>'id' = m.x->>'base' and y->>'id' <> m.x->>'id' limit 1) b on true
$$;
create or replace function private.mq_trg_inherit()
returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if new.id = 'principal' and (new.data->'models') is distinct from (old.data->'models') then
    new.data := jsonb_set(new.data, '{models}', private.mq_inherit(new.data->'models'));
  end if;
  return new;
end $$;
revoke all on function private.mq_inherit(jsonb), private.mq_trg_inherit() from public;
drop trigger if exists planner_plans_inherit on public.planner_plans;
create trigger planner_plans_inherit before update on public.planner_plans for each row execute function private.mq_trg_inherit();
