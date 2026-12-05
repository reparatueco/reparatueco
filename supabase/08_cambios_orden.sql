-- 08 · Rastro de correcciones en las órdenes
-- Guarda en cada orden la lista de correcciones de servicio y precio hechas
-- después de avanzar (quién, cuándo, antes y después). Se ve en la ventana
-- de la orden, en "Editar". Pegar en Supabase › SQL Editor › Run.
alter table public.ordenes
  add column if not exists cambios jsonb not null default '[]'::jsonb;

-- Verificación: debe devolver una fila con "cambios"
select column_name, data_type from information_schema.columns
where table_schema = 'public' and table_name = 'ordenes' and column_name = 'cambios';
