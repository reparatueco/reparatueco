-- =====================================================================
-- SEGURIDAD — DESHACER EL PASO 2 (solo si algo sale mal)
-- Vuelve a dejar las tablas abiertas como estaban antes. La app sigue funcionando.
-- =====================================================================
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

do $$
declare t text;
begin
  foreach t in array array['ordenes','caja','ventas','inventario','clientes','cotizaciones','fotos','usuarios','repuestos_pedidos'] loop
    continue when to_regclass('public.'||t) is null;
    execute format('create policy "abierto (deshacer)" on public.%I for all to anon, authenticated using (true) with check (true)', t);
  end loop;
end $$;
create policy "abierto (deshacer)" on public.inventario_movimientos for select to anon, authenticated using (true);

drop trigger if exists caja_proteger on public.caja;

drop policy if exists "solo admin borra fotos" on storage.objects;
drop policy if exists public_delete on storage.objects;
create policy public_delete on storage.objects for delete to public using (bucket_id = 'fotos-bicicletas');

create or replace function public.seguridad_activa()
returns boolean language sql stable as $$ select false $$;

select 'Deshecho: todo abierto como antes' as listo;
