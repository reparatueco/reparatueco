-- ReparaTuEco — Guardar la fecha de cada paso de la orden
-- Pegar completo en Supabase > SQL Editor > Run. Se puede correr más de una vez sin problema.
-- Agrega a "ordenes" la columna fechas_estado, por ejemplo:
--   {"pendiente":"2026-12-05T14:00Z","en_proceso":"...","pendiente_admin":"...","listo":"...","avisado":"...","entregada":"..."}
-- La base de datos la llena sola cada vez que cambia el estado; la app no tiene que hacer nada para guardarla.

alter table public.ordenes add column if not exists fechas_estado jsonb not null default '{}'::jsonb;

create or replace function public.ordenes_fechas_estado()
returns trigger
language plpgsql
as $$
begin
  if tg_op = 'INSERT' then
    new.fechas_estado := coalesce(new.fechas_estado, '{}'::jsonb)
      || jsonb_build_object(coalesce(new.estado, 'pendiente'), coalesce(new.fecha, now()));
    return new;
  end if;
  -- Cambio de estado: se guarda la hora del nuevo paso (si la orden vuelve a un paso, se actualiza)
  if new.estado is distinct from old.estado and new.estado is not null then
    new.fechas_estado := coalesce(new.fechas_estado, '{}'::jsonb) || jsonb_build_object(new.estado, now());
  end if;
  -- Aviso al cliente: cuando "falta avisar" pasa de sí a no, se guarda la hora del aviso
  if coalesce(old.aviso_admin_listo, false) = true and coalesce(new.aviso_admin_listo, false) = false
     and coalesce(new.estado, '') <> 'entregada' then
    new.fechas_estado := coalesce(new.fechas_estado, '{}'::jsonb) || jsonb_build_object('avisado', now());
  end if;
  return new;
end;
$$;

drop trigger if exists ordenes_fechas_estado on public.ordenes;
create trigger ordenes_fechas_estado before insert or update on public.ordenes
  for each row execute function public.ordenes_fechas_estado();

-- Llenar lo que ya se sabe de las órdenes existentes (sin tocar nada más)
alter table public.ordenes disable trigger historial_ordenes;
update public.ordenes o set fechas_estado =
  jsonb_strip_nulls(jsonb_build_object('pendiente', o.fecha, 'entregada', o.fecha_entrega))
  || coalesce((
       select jsonb_object_agg(h.despues->>'estado', h.fecha order by h.fecha)
       from public.historial_cambios h
       where h.tabla = 'ordenes' and h.registro_id = o.id and h.despues ? 'estado'
     ), '{}'::jsonb)
  || o.fechas_estado
where o.fechas_estado = '{}'::jsonb;
alter table public.ordenes enable trigger historial_ordenes;

select 'Fechas por paso activadas ✅' as resultado,
       (select count(*) from public.ordenes where fechas_estado <> '{}'::jsonb) as ordenes_con_fechas;
