-- Carga diaria: el tiempo de una tarea es su DURACIÓN con N personas (planilla de cronometraje).
--  · Cada una de las N personas ocupa la duración completa (antes se dividía otra vez entre ellas).
--  · N = personas de la planilla (cmax, solo tareas «listado-*»); en el resto, las personas asignadas.
--    Primero van los asignados; si faltan, se completa con quien tenga la especialidad y más horas libres.
--  · Una tarea avanza como máximo una jornada por día.
--  · Las tareas sin medir salen en «sin_tiempo» (antes se daban por hechas sin aviso).
--  · Factor de actividad por defecto 1: Fa ya está incluido en el tiempo estándar.
-- Se aplica como parche sobre la función vigente; si algún fragmento no aparece una sola vez, no cambia nada.
do $do$
declare s text; a text; b text;
begin
  s := pg_get_functiondef('public.mq_plan_carga(date,integer)'::regprocedure);
  create temp table _rep (i serial, a text, b text) on commit drop;
  insert into _rep(a,b) values
  ('n int; wsel text; mode text;', 'n int; sel text[]; mode text;'),
  ('(cal->>''activity'')::numeric, 0.85)', '(cal->>''activity'')::numeric, 1)'),
  ('people text[], skill text, sub boolean, interior boolean, done_day date)', 'people text[], skill text, sub boolean, interior boolean, done_day date, need int, medir boolean)'),
  ('truncate _w, _t, _a, _c, _m, _q;', 'create temp table if not exists _p (dia date, key text, mins numeric) on commit drop;
  create temp table if not exists _z (dia date, key text primary key) on commit drop;
  truncate _w, _t, _a, _c, _m, _q, _p, _z;'),
  ('despacho|proveedor''),
      null
    from rowsx, lk', 'despacho|proveedor''),
      null,
      greatest(1, coalesce(
        (select nullif(t3->>''cmax'', '''')::int from jsonb_array_elements(pr.model->''tasks'') t3 where t3->>''src'' like ''listado-%'' and private.mq_nk(t3->>''name'') = private.mq_nk(x->>''label'') limit 1),
        (select count(*)::int from (select x->>''role'' as v union all select jsonb_array_elements_text(coalesce(x->''crew'', ''[]''))) q3 where coalesce(q3.v, '''') not in ('''', ''Sin asignar'')))),
      x->>''type'' = ''task'' and not ((x->>''label'') ~* ''^acopio|^provisi.n de bases|^planos|^secado'')
    from rowsx, lk'),
  ('if t.rem <= 0.05 then update', 'if t.rem <= 0.05 then
            if t.medir and t.total <= 0 then insert into _z values (d, t.key) on conflict do nothing; end if;
            update'),
  ('          n := coalesce(array_length(t.people, 1), 0);
          if n > 0 then
            select min(c.cap) into xv from _c c where c.wid = any(t.people);
            xv := least(coalesce(xv, 0), t.rem / n);
            if xv <= 0.05 then insert into _q values (d, t.key, ''Sin horas disponibles del operario asignado'') on conflict do nothing; continue; end if;
            update _c set cap = cap - xv where wid = any(t.people);
            insert into _a select d, t.key, unnest(t.people), xv;
            amt := xv * n;
          else
            select c.wid, c.cap into wsel, xv from _c c join _w w on w.id = c.wid
             where c.cap > 0.05 and ((t.skill is not null and t.skill <> '''' and t.skill = any(w.skills)) or ((t.skill is null or t.skill = '''') and not w.sub))
             order by c.cap desc limit 1;
            if wsel is null then insert into _q values (d, t.key, ''Sin operarios libres con la habilidad requerida'') on conflict do nothing; continue; end if;
            xv := least(xv, t.rem);
            update _c set cap = cap - xv where wid = wsel;
            insert into _a values (d, t.key, wsel, xv);
            amt := xv; wsel := null;
          end if;', '          sel := array(select distinct unnest(t.people));
          n := coalesce(array_length(sel, 1), 0);
          if n > 0 and coalesce((select min(c.cap) from _c c where c.wid = any(sel)), 0) <= 0.05 then
            insert into _q values (d, t.key, ''Sin horas disponibles del operario asignado'') on conflict do nothing; continue;
          end if;
          -- una tarea no puede avanzar más de una jornada por día, aunque roten los operarios
          xv := coalesce((cal->''hours''->>extract(dow from d)::int)::numeric, 0) * 60 * act - coalesce((select sum(p4.mins) from _p p4 where p4.key = t.key and p4.dia = d), 0);
          if xv <= 0.05 then continue; end if;
          if n < t.need then
            sel := sel || array(select c.wid from _c c join _w w on w.id = c.wid
              where c.cap > 0.05 and not (c.wid = any(sel)) and ((t.skill is not null and t.skill <> '''' and t.skill = any(w.skills)) or ((t.skill is null or t.skill = '''') and w.sub = t.sub))
              order by c.cap desc, c.wid limit t.need - n);
            if coalesce(array_length(sel, 1), 0) < t.need then
              insert into _q values (d, t.key, case when t.need > 1 then ''Faltan operarios libres: necesita '' || t.need else ''Sin operarios libres con la habilidad requerida'' end) on conflict do nothing; continue;
            end if;
          end if;
          select least(min(c.cap), t.rem, xv) into xv from _c c where c.wid = any(sel);
          update _c set cap = cap - xv where wid = any(sel);
          insert into _a select d, t.key, unnest(sel), xv;
          insert into _p values (d, t.key, xv);
          amt := xv;'),
  ('''min'', s.mins, ''total''', '''min'', tt.dia_min, ''min_hombre'', s.mins, ''personas'', jsonb_array_length(s.ops), ''total'''),
  ('jsonb_agg(jsonb_build_object(''id'', a.wid, ''nombre'', w.name, ''min'', round(a.mins, 1))) as ops
                           from _a a join _w w on w.id = a.wid where a.dia = d group by a.key) s', 'jsonb_agg(jsonb_build_object(''id'', a.wid, ''nombre'', w.name, ''min'', round(a.mins, 1)) order by a.mins desc, w.name) as ops
                           from (select key, wid, sum(mins) as mins from _a where dia = d group by key, wid) a join _w w on w.id = a.wid group by a.key) s'),
  ('(select round(_t.total - coalesce(sum(a2.mins), 0), 1) from _a a2 where a2.key = _t.key and a2.dia <= d) as rem_after from _t)', '(select round(_t.total - coalesce(sum(p2.mins), 0), 1) from _p p2 where p2.key = _t.key and p2.dia <= d) as rem_after,
                        (select round(sum(p3.mins), 1) from _p p3 where p3.key = _t.key and p3.dia = d) as dia_min from _t)'),
  ('from _q q join _t tt on tt.key = q.key where q.dia = d)
', 'from _q q join _t tt on tt.key = q.key where q.dia = d),
        ''sin_tiempo'', (select coalesce(jsonb_agg(jsonb_build_object(''proyecto'', tt.pname, ''pid'', tt.pid, ''lote'', tt.lot, ''lotes'', tt.nlots, ''nid'', tt.nid, ''tarea'', tt.label, ''etapa'', tt.phase, ''prio'', tt.prio) order by tt.prio, tt.pid, tt.lot, tt.rowi), ''[]'')
                    from _z z join _t tt on tt.key = z.key where z.dia = d)
'),
  ('''pendientes'', (select count(*) from _t where done_day is null));', '''pendientes'', (select count(*) from _t where done_day is null),
    ''sin_tiempo'', (select count(*) from _t where medir and total <= 0));');
  for a, b in select r.a, r.b from _rep r order by i loop
    if (length(s) - length(replace(s, a, ''))) <> length(a) then raise exception 'reemplazo no único o ausente: %', left(a, 80); end if;
    s := replace(s, a, b);
  end loop;
  execute s;
end $do$;
