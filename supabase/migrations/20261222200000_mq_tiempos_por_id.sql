-- Fase C2 · Tiempos por ID de tarea y modelos de garita.
--  1. Cada tarea del flujo de Procesos guarda en «tid» el ID de la planilla (T37…). El cruce es por ese ID y,
--     si la tarea todavía no lo tiene, por nombre. Los modelos personalizados siguen cruzando por nombre.
--  2. Los proyectos reciben también la espera de la planilla, y una tarea del estándar sin medir queda en 0
--     (nunca con un tiempo genérico). Las tareas ya realizadas conservan su registro.
--  3. Un modelo con «base» hereda HH y espera de otro: el refugio de Barrick usa los tiempos de la Garita.
--  4. Garita estándar (M17) sin divisiones, sanitaria, jaula de aire ni muebles; modelo nuevo de refugio solar.
--  5. MQ-GE-GS_01 toma la secuencia de la Garita estándar en lugar de los tiempos genéricos.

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

-- Datos: respaldo, modelos de garita y los dos proyectos
do $do$
declare plan jsonb; m17 jsonb; m18 jsonb; tasks jsonb; fm jsonb; k text := 'Otros módulos|Módulo Garita de Seguridad';
  rm text[] := array['T146','T149','T154','T155','T266','T156','T157', 'T205','T206','T207','T208','T209','T210','T211', 'T221','T222', 'T212'];
begin
  select data into plan from public.planner_plans where id = 'principal' for update;
  if exists (select 1 from jsonb_array_elements(plan->'models') m where m->>'base' = 'M17') then return; end if; -- ya aplicado
  select x into m17 from jsonb_array_elements(plan->'models') x where x->>'id' = 'M17' and x->>'src' = k;
  if m17 is null then raise exception 'No está el modelo M17 · Garita'; end if;
  if exists (select 1 from jsonb_array_elements(plan->'models') x where x->>'id' = 'M18') then raise exception 'El código M18 ya está en uso'; end if;

  insert into public.planner_plans (id, name, data) values ('respaldo-antes-c2-2026-12-22', 'Respaldo antes de la fase C2', plan) on conflict (id) do nothing;
  insert into public.planner_plans (id, name, data)
    select 'respaldo-procesos-c2-2026-12-22', 'Respaldo de Procesos antes de la fase C2 (formatos y proyectos)',
      jsonb_build_object('shared', (select data from public.settings where key = 'shared'),
        'projects', (select jsonb_object_agg(id, data) from public.projects where deleted_at is null and data->>'status' in ('Activo', 'Pausado')))
    on conflict (id) do nothing;
  perform set_config('mq.sync', '1', true);

  -- M17: se quitan 17 tareas y se reconectan las que dependían de ellas
  select jsonb_agg(case x->>'id'
      when 'T177' then x || '{"preds":["T143","T176"]}' when 'T218' then x || '{"preds":["T248"]}'
      when 'T223' then x || '{"preds":["T220"]}' when 'T249' then x || '{"preds":["T248","T225"]}' else x end order by o)
    into tasks from jsonb_array_elements(m17->'tasks') with ordinality q(x, o) where not (x->>'id' = any(rm));
  if exists (select 1 from jsonb_array_elements(tasks) x, jsonb_array_elements_text(x->'preds') p where p = any(rm)) then
    raise exception 'M17: quedaron precedencias a tareas quitadas';
  end if;
  m17 := jsonb_set(m17, '{tasks}', tasks);

  -- M18: la garita estándar con el sistema solar (las tareas solares todavía no tienen medición)
  select jsonb_agg(case x->>'id'
      when 'T218' then x || '{"id":"SOL1","src":"solar-1","name":"Acopio de materiales (kit solar, conductores, canalizaciones, cajas, interruptores)","pos":["@W5"]}'
      when 'T219' then x || '{"preds":["SOL1"]}'
      when 'T223' then x || '{"preds":["T220","SOL3"]}'
      when 'T225' then x || '{"id":"SOL4","src":"solar-4","name":"Prueba eléctrica y de carga del sistema solar","hh":null,"pos":["@W11"]}'
      when 'T249' then x || '{"preds":["T248","SOL4"]}' else x end order by o)
    into tasks from (
      select x, o::numeric from jsonb_array_elements(m17->'tasks') with ordinality q(x, o)
      union all select v.x, (select q2.o + v.d from jsonb_array_elements(m17->'tasks') with ordinality q2(y, o) where y->>'id' = 'T220')
        from (values ('{"id":"SOL2","src":"solar-2","name":"Montaje de soporte y panel solar de 450 Wp en techo","station":"E9","skill":"Montaje","hh":null,"wait":0,"cmin":1,"cmax":1,"pos":["@W4"],"preds":["SOL1"]}'::jsonb, 0.1),
                     ('{"id":"SOL3","src":"solar-3","name":"Instalación de batería de litio 24 V 100 Ah (2,56 kWh) y regulador de carga","station":"E9","skill":"Soldadura","hh":null,"wait":0,"cmin":1,"cmax":1,"pos":["@W2"],"preds":["SOL2"]}'::jsonb, 0.2)) v(x, d)) q;
  m18 := jsonb_build_object('id', 'M18', 'src', 'Personalizado|Garita refugio antitormenta', 'name', 'Garita refugio antitormenta', 'type', 'Personalizado', 'base', 'M17', 'tasks', tasks);

  plan := jsonb_set(plan, '{models}', (select jsonb_agg(case when x->>'id' = 'M17' then m17 else x end order by o) from jsonb_array_elements(plan->'models') with ordinality q(x, o)) || jsonb_build_array(m18));
  plan := jsonb_set(plan, '{projects}', (select coalesce(jsonb_agg(case
      when x->>'modelKey' = k and x->>'name' = 'MQ-GE-GS_01' then x || '{"model":"M17"}'
      when x->>'modelKey' = m18->>'src' and x->>'name' = 'MQ-BA-RAT_01' then x || '{"model":"M18"}' else x end order by o), '[]')
      from jsonb_array_elements(plan->'projects') with ordinality q(x, o)));
  -- «Armado de puerta» (T120): la planilla indica 2 personas y los modelos tenían 1. Los personalizados no se tocan.
  plan := jsonb_set(plan, '{models}', (select jsonb_agg(case when split_part(coalesce(m->>'src', ''), '|', 1) = 'Personalizado' and not m ? 'base' then m
    else jsonb_set(m, '{tasks}', (select jsonb_agg(case when t->>'id' = 'T120' and t->>'src' like 'listado-%' and (t->>'cmax')::numeric = 1 then t || '{"cmax":2}' else t end order by i)
      from jsonb_array_elements(m->'tasks') with ordinality u(t, i))) end order by o) from jsonb_array_elements(plan->'models') with ordinality q(m, o)));
  update public.planner_plans set data = plan where id = 'principal' returning data into plan;

  -- la planilla renombró esta tarea después de crear el proyecto de Barrick
  update public.projects p set data = jsonb_set(p.data, '{flow,nodes}', (select jsonb_agg(case
      when private.mq_nk(x->>'label') = 'soldado de bisagras p puerta' then x || '{"tid":"T138"}' else x end order by o)
      from jsonb_array_elements(p.data->'flow'->'nodes') with ordinality q(x, o)))
   where p.deleted_at is null and p.data->>'name' = 'MQ-BA-RAT_01' and p.data->>'status' = 'Pausado';

  perform private.mq_plan_to_procesos(plan, true);

  -- MQ-GE-GS_01 (sin avance): secuencia y cronograma de la Garita estándar, como un proyecto recién creado
  select data->'formats'->k into fm from public.settings where key = 'shared';
  update public.projects p set data = jsonb_set(jsonb_set(p.data, '{flow}', fm->'flow'), '{meta,gantt}', fm->'gantt')
   where p.deleted_at is null and p.data->>'name' = 'MQ-GE-GS_01' and p.data->>'status' = 'Activo'
     and not exists (select 1 from public.progress g where g.project_id = p.id)
     and not exists (select 1 from jsonb_array_elements(p.data->'flow'->'nodes') x where (x->>'done')::boolean);
  if not found then raise exception 'MQ-GE-GS_01 no está o ya tiene avance: revisar antes de reemplazar su secuencia'; end if;
  perform set_config('mq.sync', '', true);
end $do$;
