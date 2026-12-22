-- Fase C2 · Garita estándar (M17) sin divisiones, sanitaria, jaula de aire ni muebles, y modelo nuevo de refugio solar (M18).
-- Guarda antes un respaldo nuevo (si ya hay uno con ese nombre, falla y no cambia nada). Los formatos y proyectos
-- quedan anotados en la cola de sincronización y se actualizan de a un paso.
do $do$
declare hoy text := to_char(now() at time zone 'America/Argentina/Buenos_Aires', 'YYYY-MM-DD'); plan jsonb; m17 jsonb; m18 jsonb; tasks jsonb; k text := 'Otros módulos|Módulo Garita de Seguridad';
  rm text[] := array['T146','T149','T154','T155','T266','T156','T157', 'T205','T206','T207','T208','T209','T210','T211', 'T221','T222', 'T212'];
begin
  select data into plan from public.planner_plans where id = 'principal' for update;
  if exists (select 1 from jsonb_array_elements(plan->'models') m where m->>'base' = 'M17') then return; end if; -- ya aplicado
  select x into m17 from jsonb_array_elements(plan->'models') x where x->>'id' = 'M17' and x->>'src' = k;
  if m17 is null then raise exception 'No está el modelo M17 · Garita'; end if;
  if exists (select 1 from jsonb_array_elements(plan->'models') x where x->>'id' = 'M18') then raise exception 'El código M18 ya está en uso'; end if;

  insert into public.planner_plans (id, name, data) values ('respaldo-antes-garitas-' || hoy, 'Respaldo antes de la fase C2', plan);
  insert into public.planner_plans (id, name, data)
    select 'respaldo-procesos-antes-garitas-' || hoy, 'Respaldo de Procesos antes de la fase C2 (formatos y proyectos)',
      jsonb_build_object('shared', (select data from public.settings where key = 'shared'),
        'projects', (select jsonb_object_agg(id, data) from public.projects where deleted_at is null and data->>'status' in ('Activo', 'Pausado')));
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
  -- anota todos los formatos y proyectos; se procesan después, de a un paso (public.mq_sync_step)
  perform private.mq_plan_to_procesos((select data from public.planner_plans where id = 'principal'), true);
  perform set_config('mq.sync', '', true);
end $do$;
