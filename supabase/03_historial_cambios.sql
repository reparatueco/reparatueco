-- HISTORIAL DE CAMBIOS Y BORRADOS (ReparaTuEco)
-- Guarda una copia de todo lo que se cambie o se borre en caja, ventas,
-- ordenes e inventario. No cambia nada de lo que se ve en la app.

create table if not exists public.historial_cambios (
  id          bigint generated always as identity primary key,
  fecha       timestamptz not null default now(),
  tabla       text not null,
  accion      text not null,            -- BORRADO / CAMBIO / NUEVO
  registro_id text,
  antes       jsonb,                    -- como estaba
  despues     jsonb,                    -- como quedó
  origen      text                      -- desde qué conexión llegó
);

create index if not exists historial_cambios_tabla_id on public.historial_cambios (tabla, registro_id);
create index if not exists historial_cambios_fecha on public.historial_cambios (fecha desc);

-- Nadie desde la app puede leer, cambiar ni borrar el historial.
alter table public.historial_cambios enable row level security;
revoke all on public.historial_cambios from anon, authenticated;

create or replace function public.guardar_historial()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_antes   jsonb;
  v_despues jsonb;
  v_id      text;
  v_origen  text;
  k         text;
begin
  begin
    v_origen := coalesce(current_setting('request.headers', true)::json->>'x-forwarded-for', '')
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
    -- En cambios se guardan solo los campos que cambiaron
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

  -- Si algo falla al guardar el historial, la app sigue funcionando igual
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

revoke all on function public.guardar_historial() from public, anon, authenticated;

-- Caja y ventas: se guarda todo (nuevo, cambio y borrado)
drop trigger if exists historial_caja on public.caja;
create trigger historial_caja after insert or update or delete on public.caja
  for each row execute function public.guardar_historial();

drop trigger if exists historial_ventas on public.ventas;
create trigger historial_ventas after insert or update or delete on public.ventas
  for each row execute function public.guardar_historial();

-- Órdenes e inventario: cambios y borrados
drop trigger if exists historial_ordenes on public.ordenes;
create trigger historial_ordenes after update or delete on public.ordenes
  for each row execute function public.guardar_historial();

drop trigger if exists historial_inventario on public.inventario;
create trigger historial_inventario after update or delete on public.inventario
  for each row execute function public.guardar_historial();

select 'Historial activado ✅' as resultado;
