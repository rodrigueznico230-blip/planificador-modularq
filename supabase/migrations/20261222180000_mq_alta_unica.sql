-- Alta única: Procesos es la fuente de los proyectos y el Planificador los recibe solo.
--  · Manda Procesos en: nombre, estado, cantidad de módulos, inicio, entrega y prioridad.
--  · Quedan en el Planificador: modelo de fabricación, cuadrillas, cliente y código.
--  · Un proyecto Activo o Pausado nuevo se agrega solo. Los finalizados, pausados y borrados quedan
--    registrados con su estado, pero el motor no los programa.
--  · El modelo se asigna por tipo|modelo solo si las tareas del proyecto coinciden (60 % o más) con las del modelo;
--    si no, queda sin modelo hasta que se elija en el Planificador. Así no se le aplican tareas ni tiempos ajenos.

-- Modelo que corresponde a un proyecto de Procesos ('' = hay que elegirlo)
create or replace function private.mq_pick_model(plan jsonb, d jsonb)
returns text language plpgsql stable set search_path to '' as $$
declare m jsonb; total int; hit int;
begin
  select x into m from jsonb_array_elements(coalesce(plan->'models', '[]')) x
   where x->>'src' = (d->>'tipo') || '|' || (d->>'modelo') limit 1;
  if m is null then return ''; end if;
  select count(*), count(*) filter (where exists (
           select 1 from jsonb_array_elements(coalesce(m->'tasks', '[]')) t where private.mq_nk(t->>'name') = private.mq_nk(n->>'label')))
    into total, hit
    from jsonb_array_elements(coalesce(d->'flow'->'nodes', '[]')) n
   where n->>'type' = 'task' and not (private.mq_nk(n->>'label') ~ '^(acopio|provision de bases|planos)');
  if total = 0 or hit::numeric / total < 0.6 then return ''; end if;
  return m->>'id';
end $$;

-- Lista de proyectos del plan, con los datos de Procesos aplicados
create or replace function private.mq_plan_projects(plan jsonb)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
declare out jsonb := '[]'; pp jsonb; p record; nid int; k text;
begin
  for pp in select x from jsonb_array_elements(coalesce(plan->'projects', '[]')) with ordinality q(x, o) order by o loop
    if coalesce(pp->>'src', '') <> '' then
      select j.id, j.data, j.deleted_at into p from public.projects j where j.id = pp->>'src';
      if not found or p.deleted_at is not null then
        pp := pp || '{"estado":"Borrado"}';
      else
        k := coalesce(p.data->>'tipo', '') || '|' || coalesce(p.data->>'modelo', '');
        -- el modelo elegido se conserva; solo se vuelve a buscar si en Procesos cambian el tipo o el modelo
        if pp ? 'modelKey' and pp->>'modelKey' <> k then pp := pp || jsonb_build_object('model', private.mq_pick_model(plan, p.data)); end if;
        pp := pp || private.mq_project_fields(p.data) || jsonb_build_object('modelKey', k);
        if coalesce(pp->>'code', '') = '' and (p.data->>'name') ~* '^MQ-' then pp := pp || jsonb_build_object('code', btrim(p.data->>'name')); end if;
      end if;
    end if;
    out := out || jsonb_build_array(pp);
  end loop;
  select coalesce(max(substring(x->>'id' from '^P(\d+)$')::int), 0) into nid from jsonb_array_elements(out) x;
  for p in
    select j.id, j.data from public.projects j
     where j.deleted_at is null and coalesce(j.data->>'status', 'Activo') in ('Activo', 'Pausado') and j.id !~ 'respaldo'
       and not exists (select 1 from jsonb_array_elements(out) x where x->>'src' = j.id)
     order by coalesce((j.data->>'createdAt')::numeric, 0), j.id
  loop
    nid := nid + 1;
    out := out || jsonb_build_array(
      jsonb_build_object('id', 'P' || nid, 'src', p.id, 'client', '', 'crews', '[]'::jsonb,
        'model', private.mq_pick_model(plan, p.data),
        'modelKey', coalesce(p.data->>'tipo', '') || '|' || coalesce(p.data->>'modelo', ''))
      || private.mq_project_fields(p.data)
      || case when (p.data->>'name') ~* '^MQ-' then jsonb_build_object('code', btrim(p.data->>'name')) else '{}'::jsonb end);
  end loop;
  return out;
end $$;

-- Campos que siempre salen de Procesos
create or replace function private.mq_project_fields(d jsonb)
returns jsonb language sql immutable set search_path to '' as $$
  select jsonb_build_object(
    'name', btrim(coalesce(d->>'name', '')),
    'estado', coalesce(nullif(d->>'status', ''), 'Activo'),
    'qty', greatest(1, round(coalesce(nullif(d->>'modulos', '')::numeric, 1)))::int,
    'release', coalesce(d->>'start', ''),
    'due', coalesce(d->>'end', ''),
    'prio', case d->>'priority' when 'alta' then 1 when 'baja' then 3 else 2 end)
$$;

-- Procesos → Planificador: al crear, editar, finalizar, pausar, borrar o recuperar un proyecto
create or replace function private.mq_trg_projects()
returns trigger language plpgsql security definer set search_path to '' as $$
declare plan jsonb; np jsonb; prev text := coalesce(current_setting('mq.sync', true), '');
begin
  if prev = '1' then return null; end if;
  begin
    select data into plan from public.planner_plans where id = 'principal';
    if plan is null or private.mq_plan_projects(plan) is not distinct from plan->'projects' then return null; end if;
    select data into plan from public.planner_plans where id = 'principal' for update;
    np := private.mq_plan_projects(plan);
    perform set_config('mq.sync', '1', true);
    update public.planner_plans set data = jsonb_set(data, '{projects}', np) where id = 'principal';
    perform set_config('mq.sync', prev, true);
  exception when others then
    -- guardar el proyecto nunca debe fallar por el Planificador; el próximo cambio vuelve a sincronizar todo
    perform set_config('mq.sync', prev, true);
    raise warning 'mq_trg_projects: % (%)', sqlerrm, sqlstate;
  end;
  return null;
end $$;

drop trigger if exists zz_mq_plan_ins on public.projects;
create trigger zz_mq_plan_ins after insert or delete on public.projects for each row execute function private.mq_trg_projects();
drop trigger if exists zz_mq_plan_upd on public.projects;
create trigger zz_mq_plan_upd after update on public.projects for each row
  when ((old.deleted_at is null) is distinct from (new.deleted_at is null)
     or old.data->'name' is distinct from new.data->'name' or old.data->'status' is distinct from new.data->'status'
     or old.data->'modulos' is distinct from new.data->'modulos' or old.data->'priority' is distinct from new.data->'priority'
     or old.data->'start' is distinct from new.data->'start' or old.data->'end' is distinct from new.data->'end'
     or old.data->'tipo' is distinct from new.data->'tipo' or old.data->'modelo' is distinct from new.data->'modelo')
  execute function private.mq_trg_projects();

-- Guardados del Planificador: una copia vieja abierta en otra pantalla no puede pisar los datos de Procesos
create or replace function private.mq_trg_plan_projects()
returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if new.id = 'principal' and (new.data->'projects') is distinct from (old.data->'projects') then
    new.data := jsonb_set(new.data, '{projects}', private.mq_plan_projects(new.data));
  end if;
  return new;
end $$;
drop trigger if exists planner_plans_projects on public.planner_plans;
create trigger planner_plans_projects before update on public.planner_plans for each row execute function private.mq_trg_plan_projects();

-- Módulos que representan los tiempos del flujo de un proyecto (mismo criterio que el alta en Procesos).
-- Antes, sin lotes, siempre era 1: la sincronización borraba la multiplicación por cantidad de módulos.
create or replace function private.mq_proj_factor(d jsonb, formats jsonb)
returns numeric language sql immutable set search_path to '' as $$
  with v as (
    select greatest(1, coalesce(nullif(d->>'modulos', '')::numeric, 1)) as m, d->'flow'->'lots' as l,
      nullif(formats->((d->>'tipo') || '|' || (d->>'modelo'))->>'mods', '')::numeric as ref)
  select case
    when coalesce((l->>'on')::boolean, false) and m >= 2
      then greatest(1, coalesce(nullif((l->>'ref')::numeric, 0), nullif((l->'sizes'->>0)::numeric, 0), nullif((l->>'size')::numeric, 0), 1)) / greatest(1, coalesce(ref, 1))
    when ref >= 1 then m / ref
    else 1 end from v
$$;

do $do$
declare s text; a text; b text;
begin
  s := pg_get_functiondef('private.mq_plan_to_procesos(jsonb,boolean)'::regprocedure);
  a := 'case when coalesce((p.data->''flow''->''lots''->>''on'')::boolean, false) then greatest(1, coalesce((p.data->''flow''->''lots''->>''size'')::numeric, 1)) else 1 end';
  b := 'private.mq_proj_factor(p.data, sh->''formats'')';
  if position(b in s) > 0 then return; end if;
  if (length(s) - length(replace(s, a, ''))) <> length(a) then raise exception 'mq_plan_to_procesos: no se encontró el factor de módulos'; end if;
  execute replace(s, a, b);
end $do$;

revoke all on function private.mq_pick_model(jsonb, jsonb), private.mq_plan_projects(jsonb), private.mq_project_fields(jsonb),
  private.mq_proj_factor(jsonb, jsonb), private.mq_trg_projects(), private.mq_trg_plan_projects() from public;

-- Primera sincronización, con respaldo. El nombre anterior del Planificador pasa a «cliente» si estaba vacío.
do $do$
begin
  insert into public.planner_plans (id, name, data)
    select 'respaldo-antes-b-2026-12-22', 'Respaldo antes de la fase B', data from public.planner_plans where id = 'principal'
    on conflict (id) do nothing;
  perform set_config('mq.sync', '1', true);
  update public.planner_plans pl set data = jsonb_set(pl.data, '{projects}', (
    select coalesce(jsonb_agg(case when coalesce(x->>'client', '') = '' and coalesce(x->>'src', '') <> '' and j.id is not null and j.deleted_at is null
             and private.mq_nk(x->>'name') <> private.mq_nk(j.data->>'name') then x || jsonb_build_object('client', x->>'name') else x end order by o), '[]')
      from jsonb_array_elements(pl.data->'projects') with ordinality q(x, o) left join public.projects j on j.id = x->>'src'))
   where pl.id = 'principal';
  update public.planner_plans set data = jsonb_set(data, '{projects}', private.mq_plan_projects(data)) where id = 'principal';
  perform set_config('mq.sync', '', true);
end $do$;
