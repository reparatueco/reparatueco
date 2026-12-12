-- =====================================================================
-- SEGURIDAD — PASO 2 de 2  (solo DESPUÉS de publicar la app nueva y de que
-- todos hayan recargado y entrado con su PIN)
-- Cierra la puerta: sin llave no se ve ni se cambia nada.
-- Si algo sale mal: pegar 09_seguridad_deshacer.sql y todo vuelve a como estaba.
-- =====================================================================

-- 1) Quitar todas las reglas viejas "abierto para todos" de las tablas de la app
do $$
declare r record;
begin
  for r in select tablename, policyname from pg_policies
            where schemaname = 'public'
              and tablename in ('ordenes','caja','ventas','inventario','inventario_movimientos',
                                'clientes','cotizaciones','usuarios','fotos','repuestos_pedidos')
  loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

-- 2) Reglas nuevas
--    "con llave" = cualquiera que entró con su nombre y PIN (admin, recepción o técnico)
--    Borrar = solo el administrador
do $$
declare t text;
begin
  foreach t in array array['ordenes','caja','ventas','inventario','clientes','cotizaciones','fotos','repuestos_pedidos'] loop
    continue when to_regclass('public.'||t) is null;
    execute format('alter table public.%I enable row level security', t);
    execute format('create policy "con llave ve" on public.%I for select to anon, authenticated using ((select public.app_rol()) is not null)', t);
    execute format('create policy "con llave crea" on public.%I for insert to anon, authenticated with check ((select public.app_rol()) is not null)', t);
    execute format('create policy "con llave cambia" on public.%I for update to anon, authenticated using ((select public.app_rol()) is not null) with check ((select public.app_rol()) is not null)', t);
    execute format('create policy "solo admin borra" on public.%I for delete to anon, authenticated using ((select public.app_rol()) = ''admin'')', t);
  end loop;
end $$;

create policy "con llave ve" on public.inventario_movimientos
  for select to anon, authenticated using ((select public.app_rol()) is not null);

-- Usuarios: todos con llave ven nombres y roles; solo el administrador crea/cambia/borra
create policy "con llave ve" on public.usuarios
  for select to anon, authenticated using ((select public.app_rol()) is not null);
create policy "solo admin crea" on public.usuarios
  for insert to anon, authenticated with check ((select public.app_rol()) = 'admin');
create policy "solo admin cambia" on public.usuarios
  for update to anon, authenticated using ((select public.app_rol()) = 'admin') with check ((select public.app_rol()) = 'admin');
create policy "solo admin borra" on public.usuarios
  for delete to anon, authenticated using ((select public.app_rol()) = 'admin');

-- 3) Caja: solo el administrador puede cambiar el VALOR, el TIPO o la FECHA de un movimiento
create or replace function public.caja_proteger()
returns trigger language plpgsql as $$
begin
  if coalesce(public.app_rol(), 'admin') <> 'admin'
     and (new.valor is distinct from old.valor or new.tipo is distinct from old.tipo
          or new.fecha is distinct from old.fecha or new.metodo_pago is distinct from old.metodo_pago) then
    raise exception 'Solo el administrador puede cambiar el valor de un movimiento de caja';
  end if;
  return new;
end $$;
drop trigger if exists caja_proteger on public.caja;
create trigger caja_proteger before update on public.caja
  for each row execute function public.caja_proteger();

-- 4) Fotos: solo el administrador (con llave) puede BORRAR fotos del bucket.
--    Subir y ver fotos sigue igual.
drop policy if exists public_delete on storage.objects;
drop policy if exists "solo admin borra fotos" on storage.objects;
create policy "solo admin borra fotos" on storage.objects
  for delete to anon, authenticated
  using (bucket_id = 'fotos-bicicletas' and (select public.app_rol()) = 'admin');

-- 5) Nadie puede vaciar tablas enteras por internet
revoke truncate on all tables in schema public from anon, authenticated;

-- 6) Encender el interruptor (inventario exige llave)
create or replace function public.seguridad_activa()
returns boolean language sql stable as $$ select true $$;

-- Listo. Revisión: debe salir 0 (aquí no hay llave, así que no se ve ninguna orden)
select count(*) as ordenes_visibles_sin_llave from public.ordenes
 where (select public.app_rol()) is not null;
