-- =====================================================================
-- CALIFICACIONES DEL SERVICIO (pegar una sola vez en SQL Editor)
-- El cliente califica de 1 a 5 estrellas desde el enlace de su orden
-- cuando la orden ya está ENTREGADA. Solo el administrador las ve.
-- Se puede pegar antes o después de unir el cambio de la app.
-- =====================================================================

-- 1) Tabla: una calificación por orden
create table if not exists public.calificaciones (
  orden_id   text primary key references public.ordenes(id) on delete cascade,
  estrellas  smallint not null check (estrellas between 1 and 5),
  comentario text check (comentario is null or length(comentario) <= 500),
  tecnico    text,
  cliente    text,
  creada     timestamptz not null default now(),
  revisada   boolean not null default false   -- el admin la marca cuando ya atendió una queja
);
create index if not exists calificaciones_creada_idx on public.calificaciones (creada desc);

-- Nadie la lee ni la escribe directo por internet, salvo el administrador con su llave
alter table public.calificaciones enable row level security;
revoke all on public.calificaciones from anon, authenticated;
grant select, update on public.calificaciones to anon, authenticated;
drop policy if exists "admin ve" on public.calificaciones;
drop policy if exists "admin marca" on public.calificaciones;
create policy "admin ve" on public.calificaciones
  for select to anon, authenticated using ((select public.app_rol()) = 'admin');
create policy "admin marca" on public.calificaciones
  for update to anon, authenticated using ((select public.app_rol()) = 'admin') with check ((select public.app_rol()) = 'admin');

-- 2) El cliente califica (sin llave). Reglas:
--    - la orden tiene que existir y estar ENTREGADA (hace máximo 60 días)
--    - una sola calificación por orden; puede corregirla en los primeros 30 minutos
create or replace function public.calificar_orden(p_id text, p_estrellas int, p_comentario text default null)
returns json language plpgsql security definer set search_path = public as $$
declare
  v_o   public.ordenes%rowtype;
  v_txt text := nullif(left(trim(coalesce(p_comentario, '')), 500), '');
  v_prev public.calificaciones%rowtype;
begin
  if p_estrellas is null or p_estrellas < 1 or p_estrellas > 5 then
    return json_build_object('ok', false, 'error', 'estrellas');
  end if;
  select * into v_o from public.ordenes where id = upper(trim(p_id));
  if not found or v_o.estado <> 'entregada' then
    return json_build_object('ok', false, 'error', 'no_entregada');
  end if;
  if coalesce(v_o.fecha_entrega, now()) < now() - interval '60 days' then
    return json_build_object('ok', false, 'error', 'vencida');
  end if;

  select * into v_prev from public.calificaciones where orden_id = v_o.id;
  if found then
    if v_prev.creada < now() - interval '30 minutes' then
      return json_build_object('ok', false, 'error', 'ya_calificada');
    end if;
    update public.calificaciones set estrellas = p_estrellas, comentario = v_txt where orden_id = v_o.id;
  else
    insert into public.calificaciones (orden_id, estrellas, comentario, tecnico, cliente)
    values (v_o.id, p_estrellas, v_txt, v_o.tecnico, v_o.nombre);
  end if;
  return json_build_object('ok', true);
end $$;
revoke all on function public.calificar_orden(text, int, text) from public;
grant execute on function public.calificar_orden(text, int, text) to anon, authenticated;

-- 3) La página del cliente ahora también trae su calificación (para mostrar "¡Gracias!")
create or replace function public.estado_orden(p_id text)
returns json language sql stable security definer set search_path = public as $$
  select case when o.id is null then null else json_build_object(
    'orden', json_build_object(
      'id', o.id, 'nombre', o.nombre, 'servicio', o.servicio, 'estado', o.estado, 'fecha', o.fecha,
      'fechas_estado', o.fechas_estado, 'fecha_entrega', o.fecha_entrega, 'marca', o.marca,
      'referencia', o.referencia, 'color_vehiculo', o.color_vehiculo, 'tecnico', o.tecnico,
      'fotos_proceso', o.fotos_proceso, 'fotos_ingreso', o.fotos_ingreso, 'diagnostico', o.diagnostico,
      'repuestos', o.repuestos, 'presupuesto', o.presupuesto),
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

-- Listo. Para comprobar: select * from calificaciones order by creada desc;
