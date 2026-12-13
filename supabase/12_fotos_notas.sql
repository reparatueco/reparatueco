-- ReparaTuEco — Descripción opcional en cada foto de la orden (la ve el cliente)
-- Pegar completo en Supabase > SQL Editor > Run. Se puede correr más de una vez sin problema.
-- Solo AGREGA una columna nueva a ordenes; no cambia ni borra nada de lo que ya existe.

-- 1) Columna nueva: { "url de la foto": "texto que escribió el taller" }
alter table public.ordenes
  add column if not exists fotos_notas jsonb not null default '{}'::jsonb;

-- 2) La página del cliente (estado.html) recibe también las descripciones
create or replace function public.estado_orden(p_id text)
returns json language sql stable security definer set search_path = public as $$
  select case when o.id is null then null else json_build_object(
    'orden', json_build_object(
      'id', o.id, 'nombre', o.nombre, 'servicio', o.servicio, 'estado', o.estado, 'fecha', o.fecha,
      'fechas_estado', o.fechas_estado, 'fecha_entrega', o.fecha_entrega, 'marca', o.marca,
      'referencia', o.referencia, 'color_vehiculo', o.color_vehiculo, 'tecnico', o.tecnico,
      'fotos_proceso', o.fotos_proceso, 'fotos_ingreso', o.fotos_ingreso, 'fotos_notas', o.fotos_notas,
      'diagnostico', o.diagnostico, 'repuestos', o.repuestos, 'presupuesto', o.presupuesto),
    'abonos', coalesce((
      select json_agg(json_build_object('valor', c.valor, 'fecha', c.fecha) order by c.fecha)
        from public.caja c
       where c.tipo = 'abono_orden' and c.concepto ilike '%"orden_id":"' || o.id || '"%'), '[]'::json),
    'calificacion', (
      select json_build_object('estrellas', k.estrellas, 'comentario', k.comentario, 'creada', k.creada)
        from public.calificaciones k where k.orden_id = o.id)
  ) end
  from (select 1) x left join public.ordenes o on o.id = upper(trim(p_id))
$$;
grant execute on function public.estado_orden(text) to anon, authenticated;

-- Comprobación: debe salir "descripciones listas"
select 'descripciones listas' as resultado
  from information_schema.columns
 where table_schema = 'public' and table_name = 'ordenes' and column_name = 'fotos_notas';
