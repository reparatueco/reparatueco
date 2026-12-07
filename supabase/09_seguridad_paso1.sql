-- =====================================================================
-- SEGURIDAD — PASO 1 de 2  (se puede pegar en cualquier momento)
-- Prepara la "llave por persona". NO cambia nada de lo que la app hace hoy:
-- la app vieja sigue funcionando igual; la nueva empieza a usar la llave.
-- =====================================================================

-- 1) Tabla de sesiones: guarda la llave (cifrada) de cada persona que entra
create table if not exists public.sesiones (
  token_hash text primary key,
  usuario_id uuid not null references public.usuarios(id) on delete cascade,
  nombre     text not null,
  rol        text not null,
  creada     timestamptz not null default now(),
  expira     timestamptz not null
);
alter table public.sesiones enable row level security;   -- sin reglas: nadie la lee por internet
revoke all on public.sesiones from anon, authenticated;

-- 2) ¿Quién está haciendo esta petición? (lee la llave que manda la app)
create or replace function public.app_sesion_hash()
returns text language sql stable set search_path = public, extensions as $$
  select encode(extensions.digest(
           coalesce(nullif(current_setting('request.headers', true), '')::json->>'x-sesion', ''),
           'sha256'), 'hex')
$$;

create or replace function public.app_rol()
returns text language sql stable security definer set search_path = public, extensions as $$
  select s.rol from public.sesiones s
    join public.usuarios u on u.id = s.usuario_id and u.activo is true
   where s.token_hash = public.app_sesion_hash() and s.expira > now()
   limit 1
$$;

create or replace function public.app_usuario()
returns text language sql stable security definer set search_path = public, extensions as $$
  select s.nombre from public.sesiones s
    join public.usuarios u on u.id = s.usuario_id and u.activo is true
   where s.token_hash = public.app_sesion_hash() and s.expira > now()
   limit 1
$$;

-- 3) Entrar: igual que antes, pero ahora además entrega una llave que dura 14 horas
create or replace function public.login_usuario(p_nombre text, p_pin text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare
  v_nombre text := lower(trim(coalesce(p_nombre, '')));
  v_user   public.usuarios%rowtype;
  v_hasta  timestamptz;
  v_token  text;
  v_expira timestamptz := now() + interval '14 hours';
begin
  if not exists (select 1 from public.usuarios where lower(trim(nombre)) = v_nombre and activo is true) then
    return json_build_object('ok', false, 'error', 'no_existe');
  end if;

  select max(bloqueado_hasta) into v_hasta
    from public.usuarios where lower(trim(nombre)) = v_nombre and activo is true;
  if v_hasta is not null and v_hasta > now() then
    return json_build_object('ok', false, 'error', 'bloqueado',
                             'minutos', ceil(extract(epoch from (v_hasta - now())) / 60));
  end if;

  select * into v_user from public.usuarios
   where lower(trim(nombre)) = v_nombre and activo is true
     and pin_hash is not null and pin_hash = extensions.crypt(coalesce(p_pin, ''), pin_hash)
   order by created_at limit 1;

  if not found then
    update public.usuarios
       set intentos_fallidos = intentos_fallidos + 1,
           bloqueado_hasta = case when intentos_fallidos + 1 >= 5 then now() + interval '5 minutes' else bloqueado_hasta end
     where lower(trim(nombre)) = v_nombre and activo is true;
    update public.usuarios set intentos_fallidos = 0
     where lower(trim(nombre)) = v_nombre and intentos_fallidos >= 5;
    return json_build_object('ok', false, 'error', 'pin');
  end if;

  update public.usuarios set intentos_fallidos = 0, bloqueado_hasta = null
   where lower(trim(nombre)) = v_nombre;

  -- Llave nueva (solo se guarda cifrada) y limpieza de llaves vencidas
  delete from public.sesiones where expira < now() - interval '1 day';
  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  insert into public.sesiones (token_hash, usuario_id, nombre, rol, expira)
  values (encode(extensions.digest(v_token, 'sha256'), 'hex'), v_user.id, v_user.nombre, v_user.rol, v_expira);

  return json_build_object('ok', true,
    'usuario', json_build_object('id', v_user.id, 'nombre', v_user.nombre, 'rol', v_user.rol, 'activo', v_user.activo),
    'token', v_token, 'expira', v_expira);
end $$;

-- Interruptor: en el paso 1 vale "no"; el paso 2 lo cambia a "sí"
create or replace function public.seguridad_activa()
returns boolean language sql stable as $$ select false $$;

-- 4) Salir: borra la llave
create or replace function public.cerrar_sesion()
returns void language sql security definer set search_path = public, extensions as $$
  delete from public.sesiones where token_hash = public.app_sesion_hash()
$$;

-- 5) ¿Mi llave sigue sirviendo?
create or replace function public.sesion_activa()
returns json language sql stable security definer set search_path = public, extensions as $$
  select json_build_object('ok', public.app_rol() is not null, 'rol', public.app_rol(), 'nombre', public.app_usuario())
$$;

-- 6) Página del cliente (estado.html): solo lo que necesita ver de UNA orden, sin llave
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
       where c.tipo = 'abono_orden' and c.concepto ilike '%"orden_id":"' || o.id || '"%'), '[]'::json)
  ) end
  from (select 1) x left join public.ordenes o on o.id = upper(trim(p_id))
$$;

-- 7) Movimientos de inventario: solo con llave (cuando el paso 2 esté puesto)
create or replace function public.mover_stock(p_producto uuid, p_cantidad integer, p_tipo text, p_usuario text DEFAULT NULL::text, p_motivo text DEFAULT NULL::text, p_referencia text DEFAULT NULL::text, p_costo numeric DEFAULT NULL::numeric, p_proveedor text DEFAULT NULL::text, p_fijar boolean DEFAULT false)
returns integer language plpgsql security definer set search_path = public as $$
declare
  v_antes integer; v_despues integer; v_nombre text; v_serv boolean;
begin
  if public.seguridad_activa() and public.app_rol() is null then
    raise exception 'Tu sesión terminó. Vuelve a entrar con tu PIN.';
  end if;
  select coalesce(stock, 0), nombre, es_servicio into v_antes, v_nombre, v_serv
    from inventario where id = p_producto for update;
  if not found then raise exception 'El producto no existe'; end if;
  if v_serv and p_tipo in ('venta', 'anulacion', 'orden') then
    return v_antes; -- los servicios no llevan stock
  end if;
  if p_fijar then v_despues := greatest(0, p_cantidad);
  else v_despues := greatest(0, v_antes + p_cantidad); end if;

  update inventario set
    stock       = v_despues,
    contado_at  = case when p_tipo = 'conteo' then now() else contado_at end,
    contado_por = case when p_tipo = 'conteo' then p_usuario else contado_por end,
    precio_costo = case when p_tipo = 'entrada' and coalesce(p_costo, 0) > 0 then p_costo else precio_costo end,
    proveedor    = case when p_tipo = 'entrada' and coalesce(p_proveedor, '') <> '' then p_proveedor else proveedor end
  where id = p_producto;

  insert into inventario_movimientos
    (producto_id, producto_nombre, tipo, cantidad, stock_antes, stock_despues, costo_unit, proveedor, motivo, referencia, usuario)
  values
    (p_producto, v_nombre, p_tipo, v_despues - v_antes, v_antes, v_despues, p_costo, nullif(p_proveedor, ''), nullif(p_motivo, ''), p_referencia, coalesce(public.app_usuario(), p_usuario));

  return v_despues;
end;
$$;

-- 8) El historial de cambios ahora anota QUIÉN hizo el cambio
create or replace function public.guardar_historial()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_antes   jsonb;
  v_despues jsonb;
  v_id      text;
  v_origen  text;
  k         text;
begin
  begin
    v_origen := coalesce('👤 ' || public.app_usuario() || ' · ', '')
             || coalesce(current_setting('request.headers', true)::json->>'x-forwarded-for', '')
             || ' ' || coalesce(current_setting('request.headers', true)::json->>'user-agent', '');
  exception when others then v_origen := null;
  end;

  if tg_op = 'DELETE' then
    v_antes := to_jsonb(old);
    v_id := v_antes->>'id';
  elsif tg_op = 'INSERT' then
    v_despues := to_jsonb(new);
    v_id := v_despues->>'id';
  else
    v_antes := '{}'::jsonb; v_despues := '{}'::jsonb;
    for k in select jsonb_object_keys(to_jsonb(new)) loop
      if (to_jsonb(old)->k) is distinct from (to_jsonb(new)->k) then
        v_antes   := v_antes   || jsonb_build_object(k, to_jsonb(old)->k);
        v_despues := v_despues || jsonb_build_object(k, to_jsonb(new)->k);
      end if;
    end loop;
    if v_antes = '{}'::jsonb then return new; end if;
    v_id := to_jsonb(new)->>'id';
  end if;

  begin
    insert into public.historial_cambios (tabla, accion, registro_id, antes, despues, origen)
    values (tg_table_name,
            case tg_op when 'DELETE' then 'BORRADO' when 'INSERT' then 'NUEVO' else 'CAMBIO' end,
            v_id, v_antes, v_despues, nullif(trim(v_origen), ''));
  exception when others then
    raise warning 'historial no guardado: %', sqlerrm;
  end;

  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

-- 9) Permisos de las funciones
grant execute on function public.app_rol(), public.app_usuario(), public.app_sesion_hash(),
                          public.seguridad_activa() to anon, authenticated;
grant execute on function public.login_usuario(text, text), public.cerrar_sesion(), public.sesion_activa(),
                          public.estado_orden(text) to anon, authenticated;

-- Listo. Para revisar: debe salir "ok": false (porque aquí no hay llave)
select public.sesion_activa();
