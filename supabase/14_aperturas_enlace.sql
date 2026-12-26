-- ReparaTuEco — ¿El cliente abrió el enlace de su orden? Cuántas veces y cuándo fue la última
-- Pegar completo en Supabase > SQL Editor > Run. Se puede correr más de una vez sin problema.
-- Crea una tabla nueva; no toca órdenes, caja, ventas ni inventario.

-- 1) Una fila por orden. Las órdenes que ya existían quedan con "contando_desde" = hoy,
--    porque lo que se abrió antes no se puede saber.
do $$
begin
  if to_regclass('public.enlace_aperturas') is null then
    create table public.enlace_aperturas (
      orden_id       text primary key references public.ordenes(id) on delete cascade,
      veces          integer not null default 0,
      primera        timestamptz,
      ultima         timestamptz,
      contando_desde timestamptz
    );
    insert into public.enlace_aperturas (orden_id, contando_desde)
      select id, now() from public.ordenes;
  end if;
end $$;

-- Nadie la lee ni la cambia directo por internet: solo por las dos funciones de abajo
alter table public.enlace_aperturas enable row level security;
revoke all on public.enlace_aperturas from anon, authenticated;

-- 2) La página del cliente avisa que se abrió (no devuelve nada)
create or replace function public.registrar_apertura(p_id text)
returns void language sql security definer set search_path = public as $$
  insert into public.enlace_aperturas as e (orden_id, veces, primera, ultima)
  select o.id, 1, now(), now() from public.ordenes o where o.id = upper(trim(p_id))
  on conflict (orden_id) do update
    set veces = e.veces + 1, primera = coalesce(e.primera, now()), ultima = now()
$$;

-- 3) La app pregunta cuántas veces (solo con la llave de alguien del taller; sin llave devuelve null)
create or replace function public.aperturas_orden(p_id text)
returns json language sql stable security definer set search_path = public as $$
  select case when public.app_rol() is null then null else coalesce(
    (select json_build_object('veces', e.veces, 'primera', e.primera, 'ultima', e.ultima, 'contando_desde', e.contando_desde)
       from public.enlace_aperturas e where e.orden_id = upper(trim(p_id))),
    json_build_object('veces', 0)) end
$$;

revoke all on function public.registrar_apertura(text), public.aperturas_orden(text) from public;
grant execute on function public.registrar_apertura(text), public.aperturas_orden(text) to anon, authenticated;

-- Comprobación: debe salir "contador listo"
select 'contador listo' as resultado, count(*) as ordenes from public.enlace_aperturas;
