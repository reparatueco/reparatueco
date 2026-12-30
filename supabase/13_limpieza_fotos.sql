-- ReparaTuEco — Limpieza y achicado de fotos (para caber en el plan gratis de Supabase)
-- Pegar completo en Supabase > SQL Editor > Run. Se puede correr más de una vez sin problema.
-- Solo AGREGA funciones y una tabla pequeña de ajustes. NO borra ninguna orden, ni fotos, ni datos.
-- Fotos de órdenes pendientes, en proceso o listas NUNCA entran en la lista de borrar.
-- Solo se miran las carpetas de órdenes (ORD-...): las fotos del inventario (inventario/) no se tocan.
-- Las funciones solo responden al Administrador (con su llave de sesión).

-- 1) Tabla de ajustes del taller (aquí se anota cuándo fue la última limpieza)
create table if not exists public.ajustes (
  clave text primary key,
  valor jsonb,
  cambiado timestamptz not null default now()
);
alter table public.ajustes enable row level security;   -- sin reglas: solo se usa por las funciones
revoke all on public.ajustes from anon, authenticated;

-- 2) Fecha en que una orden se cerró (entregada o cancelada)
create or replace function public.orden_fecha_cierre(o public.ordenes)
returns timestamptz language sql stable set search_path = public as $$
  select coalesce(o.fecha_entrega,
                  nullif(o.fechas_estado->>o.estado, '')::timestamptz,
                  o.fecha, o.created_at)
$$;

-- 3) Qué archivos se pueden borrar. NUNCA devuelve órdenes, solo archivos de fotos/videos:
--    'vieja'  = foto o video de orden entregada/cancelada hace más de p_dias días
--    'video'  = video de orden entregada/cancelada hace más de 7 días
--    'suelta' = archivo que ya no aparece dentro de su orden (subida fallida), en la carpeta de una
--               orden TERMINADA (entregada o cancelada) hace más de p_dias días
create or replace function public.fotos_limpieza_lista(p_dias int default 60)
returns table(ruta text, orden_id text, motivo text, bytes bigint)
language plpgsql stable security definer set search_path = public, storage as $$
begin
  if public.app_rol() is distinct from 'admin' then
    raise exception 'Solo el administrador puede limpiar fotos';
  end if;
  if p_dias is null or p_dias < 30 then p_dias := 30; end if;
  return query
  with refs as (
    select o.id, o.estado, public.orden_fecha_cierre(o) cierre,
           split_part(regexp_replace(x, '^.*/fotos-bicicletas/', ''), '?', 1) nm
      from public.ordenes o,
           jsonb_array_elements_text(
             (case when jsonb_typeof(o.fotos_ingreso) = 'array' then o.fotos_ingreso else '[]'::jsonb end) ||
             (case when jsonb_typeof(o.fotos_proceso) = 'array' then o.fotos_proceso else '[]'::jsonb end)) x
     where x like '%/fotos-bicicletas/%'
  ), arch as (
    select s.name, (s.metadata->>'size')::bigint sz, coalesce(s.metadata->>'mimetype', '') mt, s.created_at
      from storage.objects s where s.bucket_id = 'fotos-bicicletas'
       and s.name ~ '^ORD-[^/]+/'   -- solo carpetas de órdenes: nunca inventario/ ni otras
  )
  select distinct on (a.name) a.name, r.id,
         case when r.id is null then 'suelta'
              when r.cierre < now() - make_interval(days => p_dias) then 'vieja'
              else 'video' end,
         a.sz
    from arch a left join refs r on r.nm = a.name
   where ((r.id is null and a.created_at < now() - interval '2 days'
            -- suelta: solo si su carpeta es de una orden TERMINADA (entregada o cancelada) hace más de p_dias
            and exists (select 1 from public.ordenes o2
                         where o2.id = split_part(a.name, '/', 1)
                           and o2.estado in ('entregada', 'cancelada')
                           and public.orden_fecha_cierre(o2) < now() - make_interval(days => p_dias)))
       or (r.estado in ('entregada', 'cancelada') and r.cierre < now() - make_interval(days => p_dias))
       or (r.estado in ('entregada', 'cancelada') and r.cierre < now() - interval '7 days'
           and (a.mt like 'video/%' or a.name ~* '/video_')))
     -- seguridad: nunca un archivo que también usa una orden abierta o cerrada hace poco
     and not exists (select 1 from refs r2 where r2.nm = a.name
                      and (r2.estado not in ('entregada', 'cancelada')
                           or (r2.cierre >= now() - make_interval(days => p_dias)
                               and not (a.mt like 'video/%' or a.name ~* '/video_'))))
   order by a.name;
end $$;
grant execute on function public.fotos_limpieza_lista(int) to anon, authenticated;

-- 4) Después de borrar los archivos: quitar sus enlaces de las órdenes (la orden queda igual)
create or replace function public.fotos_quitar_de_ordenes(p_rutas text[])
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if public.app_rol() is distinct from 'admin' then
    raise exception 'Solo el administrador puede limpiar fotos';
  end if;
  with afectadas as (
    select distinct o.id from public.ordenes o,
           jsonb_array_elements_text(
             (case when jsonb_typeof(o.fotos_ingreso) = 'array' then o.fotos_ingreso else '[]'::jsonb end) ||
             (case when jsonb_typeof(o.fotos_proceso) = 'array' then o.fotos_proceso else '[]'::jsonb end)) x
     where split_part(regexp_replace(x, '^.*/fotos-bicicletas/', ''), '?', 1) = any(p_rutas)
  )
  update public.ordenes o set
    fotos_ingreso = coalesce((select jsonb_agg(e) from jsonb_array_elements(o.fotos_ingreso) e
       where not (split_part(regexp_replace(e #>> '{}', '^.*/fotos-bicicletas/', ''), '?', 1) = any(p_rutas))), '[]'::jsonb),
    fotos_proceso = coalesce((select jsonb_agg(e) from jsonb_array_elements(o.fotos_proceso) e
       where not (split_part(regexp_replace(e #>> '{}', '^.*/fotos-bicicletas/', ''), '?', 1) = any(p_rutas))), '[]'::jsonb)
   from afectadas a
   where o.id = a.id
     and jsonb_typeof(o.fotos_ingreso) = 'array' and jsonb_typeof(o.fotos_proceso) = 'array';
  get diagnostics n = row_count;
  return n;
end $$;
grant execute on function public.fotos_quitar_de_ordenes(text[]) to anon, authenticated;

-- 5) Anotar / consultar la última limpieza (para la limpieza automática de cada mes)
create or replace function public.limpieza_anotar()
returns void language plpgsql security definer set search_path = public as $$
begin
  if public.app_rol() is distinct from 'admin' then raise exception 'Solo el administrador'; end if;
  insert into public.ajustes(clave, valor, cambiado) values ('ultima_limpieza_fotos', to_jsonb(now()), now())
  on conflict (clave) do update set valor = excluded.valor, cambiado = now();
end $$;
grant execute on function public.limpieza_anotar() to anon, authenticated;

-- 6) Fotos pesadas que se pueden achicar, y cuánto espacio se está usando
create or replace function public.fotos_espacio()
returns json language plpgsql stable security definer set search_path = public, storage as $$
begin
  if public.app_rol() is distinct from 'admin' then raise exception 'Solo el administrador'; end if;
  return (select json_build_object(
      'bytes', coalesce(sum((metadata->>'size')::bigint), 0),
      'archivos', count(*),
      'pesadas', count(*) filter (where (metadata->>'size')::bigint > 400000 and name ~ '^ORD-[^/]+/'
                                    and coalesce(metadata->>'mimetype', '') like 'image/%'
                                    and coalesce(metadata->>'mimetype', '') not in ('image/heic', 'image/heif')),
      'ultima_limpieza', (select cambiado from public.ajustes where clave = 'ultima_limpieza_fotos'))
    from storage.objects where bucket_id = 'fotos-bicicletas');
end $$;
grant execute on function public.fotos_espacio() to anon, authenticated;

drop function if exists public.fotos_para_achicar(bigint, int);
create or replace function public.fotos_para_achicar(p_min_bytes bigint default 400000, p_limite int default 200,
                                                     p_saltar text[] default '{}')
returns table(ruta text, bytes bigint)
language plpgsql stable security definer set search_path = public, storage as $$
begin
  if public.app_rol() is distinct from 'admin' then raise exception 'Solo el administrador'; end if;
  return query
  select s.name, (s.metadata->>'size')::bigint
    from storage.objects s
   where s.bucket_id = 'fotos-bicicletas'
     and s.name ~ '^ORD-[^/]+/'   -- solo fotos de órdenes: las del inventario no se tocan
     and coalesce(s.metadata->>'mimetype', '') like 'image/%'
     and coalesce(s.metadata->>'mimetype', '') not in ('image/heic', 'image/heif')
     and (s.metadata->>'size')::bigint > p_min_bytes
     and not (s.name = any(coalesce(p_saltar, '{}')))
   order by s.created_at desc
   limit p_limite;
end $$;
grant execute on function public.fotos_para_achicar(bigint, int, text[]) to anon, authenticated;

-- Comprobación: debe salir "limpieza lista"
select 'limpieza lista' as resultado
 where exists (select 1 from pg_proc where proname = 'fotos_limpieza_lista');
