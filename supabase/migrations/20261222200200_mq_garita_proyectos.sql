-- Fase C2 · Último paso, con la cola de sincronización ya vacía.
-- MQ-GE-GS_01 toma la secuencia de la Garita estándar en lugar de los tiempos genéricos.
do $do$
declare fm jsonb; k text := 'Otros módulos|Módulo Garita de Seguridad';
begin
  -- los formatos ya tienen que estar publicados: la cola se procesa de a un paso, nunca dentro de esta migración
  if exists (select 1 from private.mq_sync_queue) then raise exception 'Todavía hay pasos de sincronización pendientes'; end if;

  -- MQ-GE-GS_01 (sin avance): secuencia y cronograma de la Garita estándar, como un proyecto recién creado
  select data->'formats'->k into fm from public.settings where key = 'shared';
  update public.projects p set data = jsonb_set(jsonb_set(p.data, '{flow}', fm->'flow'), '{meta,gantt}', fm->'gantt')
   where p.deleted_at is null and p.data->>'name' = 'MQ-GE-GS_01' and p.data->>'status' = 'Activo'
     and not exists (select 1 from public.progress g where g.project_id = p.id)
     and not exists (select 1 from jsonb_array_elements(p.data->'flow'->'nodes') x where (x->>'done')::boolean);
  if not found and not exists (select 1 from public.projects p where p.deleted_at is null and p.data->>'name' = 'MQ-GE-GS_01'
      and p.data->'flow'->'nodes'->1->>'id' = fm->'flow'->'nodes'->1->>'id') then raise exception 'MQ-GE-GS_01 no está o ya tiene avance: revisar antes de reemplazar su secuencia'; end if;
  perform set_config('mq.sync', '', true);
end $do$;
