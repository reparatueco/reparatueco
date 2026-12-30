-- ReparaTuEco — Limpieza de fotos más rápida (arregla "canceling statement due to statement timeout")
-- Pegar completo en Supabase > SQL Editor > Run. Se puede correr más de una vez sin problema.
-- Misma regla de siempre: SOLO fotos de bicis terminadas (entregadas o canceladas) hace más de p_dias días,
-- videos de bicis terminadas hace más de 7 días, nunca el inventario y nunca una orden.
-- NO borra ninguna foto. Solo quita de las órdenes viejas los enlaces a fotos que ya no existen.

-- 1) Lista de archivos que se pueden borrar (ahora se calcula de una sola pasada, en menos de 1 segundo)
create or replace function public.fotos_limpieza_lista(p_dias int default 60)
returns table(ruta text, orden_id text, motivo text, bytes bigint)
language plpgsql stable security definer set search_path = public, storage as $$
begin
  if public.app_rol() is distinct from 'admin' then
    raise exception 'Solo el administrador puede limpiar fotos';
  end if;
  if p_dias is null or p_dias < 30 then p_dias := 30; end if;
  return query
  with ref as (            -- cada archivo usado por órdenes: ¿alguna abierta? ¿cuándo cerró la más reciente?
    select split_part(regexp_replace(x, '^.*/fotos-bicicletas/', ''), '?', 1) nm,
           min(o.id) id,
           bool_or(o.estado is null or o.estado not in ('entregada', 'cancelada')) abierta,
           max(public.orden_fecha_cierre(o)) cierre
      from public.ordenes o,
           jsonb_array_elements_text(
             (case when jsonb_typeof(o.fotos_ingreso) = 'array' then o.fotos_ingreso else '[]'::jsonb end) ||
             (case when jsonb_typeof(o.fotos_proceso) = 'array' then o.fotos_proceso else '[]'::jsonb end)) x
     where x like '%/fotos-bicicletas/%'
     group by 1
  ), ord as (              -- carpetas de órdenes terminadas hace más de p_dias (para fotos sueltas)
    select o.id, (o.estado in ('entregada', 'cancelada')
                  and public.orden_fecha_cierre(o) < now() - make_interval(days => p_dias)) terminada_vieja
      from public.ordenes o
  ), arch as (             -- solo carpetas de órdenes (ORD-...): nunca inventario/ ni otras
    select s.name, (s.metadata->>'size')::bigint sz, s.created_at,
           (coalesce(s.metadata->>'mimetype', '') like 'video/%' or s.name ~* '/video_') es_video
      from storage.objects s
     where s.bucket_id = 'fotos-bicicletas' and s.name ~ '^ORD-[^/]+/'
  )
  select a.name, coalesce(r.id, split_part(a.name, '/', 1)),
         case when r.nm is null then 'suelta'
              when r.cierre < now() - make_interval(days => p_dias) then 'vieja'
              else 'video' end,
         a.sz
    from arch a
    left join ref r on r.nm = a.name
    left join ord od on od.id = split_part(a.name, '/', 1)
   where (r.nm is null and a.created_at < now() - interval '2 days' and od.terminada_vieja is true)
      or (r.nm is not null and not r.abierta and r.cierre < now() - make_interval(days => p_dias))
      or (r.nm is not null and not r.abierta and a.es_video and r.cierre < now() - interval '7 days')
   order by a.name;
end $$;
grant execute on function public.fotos_limpieza_lista(int) to anon, authenticated;

-- 2) Quitar de las órdenes los enlaces a archivos borrados. Ahora solo mira las órdenes de esas
--    carpetas (antes revisaba todas las órdenes y se demoraba). La orden queda igual, sin esas fotos.
create or replace function public.fotos_quitar_de_ordenes(p_rutas text[])
returns int language plpgsql security definer set search_path = public as $$
declare n int; v_ids text[];
begin
  if public.app_rol() is distinct from 'admin' then
    raise exception 'Solo el administrador puede limpiar fotos';
  end if;
  select array_agg(distinct split_part(r, '/', 1)) into v_ids from unnest(p_rutas) r;
  update public.ordenes o set
    fotos_ingreso = coalesce((select jsonb_agg(e order by i) from jsonb_array_elements(o.fotos_ingreso) with ordinality t(e, i)
       where not (split_part(regexp_replace(e #>> '{}', '^.*/fotos-bicicletas/', ''), '?', 1) = any(p_rutas))), '[]'::jsonb),
    fotos_proceso = coalesce((select jsonb_agg(e order by i) from jsonb_array_elements(o.fotos_proceso) with ordinality t(e, i)
       where not (split_part(regexp_replace(e #>> '{}', '^.*/fotos-bicicletas/', ''), '?', 1) = any(p_rutas))), '[]'::jsonb)
   where o.id = any(v_ids)
     and jsonb_typeof(o.fotos_ingreso) = 'array' and jsonb_typeof(o.fotos_proceso) = 'array'
     and exists (select 1 from jsonb_array_elements_text(o.fotos_ingreso || o.fotos_proceso) x
                  where split_part(regexp_replace(x, '^.*/fotos-bicicletas/', ''), '?', 1) = any(p_rutas));
  get diagnostics n = row_count;
  return n;
end $$;
grant execute on function public.fotos_quitar_de_ordenes(text[]) to anon, authenticated;

-- 3) Arreglo de una vez: el intento del 30-dic alcanzó a borrar archivos de bicis terminadas hace meses,
--    pero sus órdenes quedaron con el enlace. Se quitan SOLO enlaces a archivos que ya no existen,
--    SOLO en órdenes entregadas/canceladas hace más de 60 días.
with muertas as (
  select o.id, array_agg(split_part(regexp_replace(x, '^.*/fotos-bicicletas/', ''), '?', 1)) rutas
    from public.ordenes o,
         jsonb_array_elements_text(
           (case when jsonb_typeof(o.fotos_ingreso) = 'array' then o.fotos_ingreso else '[]'::jsonb end) ||
           (case when jsonb_typeof(o.fotos_proceso) = 'array' then o.fotos_proceso else '[]'::jsonb end)) x
   where x like '%/fotos-bicicletas/ORD-%'
     and o.estado in ('entregada', 'cancelada')
     and public.orden_fecha_cierre(o) < now() - interval '60 days'
     and not exists (select 1 from storage.objects s where s.bucket_id = 'fotos-bicicletas'
                      and s.name = split_part(regexp_replace(x, '^.*/fotos-bicicletas/', ''), '?', 1))
   group by o.id
)
update public.ordenes o set
  fotos_ingreso = coalesce((select jsonb_agg(e order by i) from jsonb_array_elements(o.fotos_ingreso) with ordinality t(e, i)
     where not (split_part(regexp_replace(e #>> '{}', '^.*/fotos-bicicletas/', ''), '?', 1) = any(m.rutas))), '[]'::jsonb),
  fotos_proceso = coalesce((select jsonb_agg(e order by i) from jsonb_array_elements(o.fotos_proceso) with ordinality t(e, i)
     where not (split_part(regexp_replace(e #>> '{}', '^.*/fotos-bicicletas/', ''), '?', 1) = any(m.rutas))), '[]'::jsonb)
  from muertas m
 where o.id = m.id
   and jsonb_typeof(o.fotos_ingreso) = 'array' and jsonb_typeof(o.fotos_proceso) = 'array';

-- Comprobación: debe salir "limpieza rápida lista"
select 'limpieza rápida lista' as resultado;
