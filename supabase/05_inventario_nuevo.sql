-- ReparaTuEco — Inventario nuevo (ficha con foto, conteo y registro de movimientos)
-- Pegar completo en Supabase > SQL Editor > Run. Se puede correr más de una vez sin problema.
-- No borra ningún producto ni cambia precios ni cantidades.

-- 1) Campos nuevos de la ficha de producto
alter table public.inventario
  add column if not exists foto_url      text,
  add column if not exists marca         text,
  add column if not exists compatible    text,          -- "sirve para" (modelos)
  add column if not exists proveedor     text,
  add column if not exists ubicacion     text,          -- ej: Estante 2, caja B
  add column if not exists stock_minimo  integer not null default 0,
  add column if not exists es_servicio   boolean not null default false, -- no lleva stock
  add column if not exists activo        boolean not null default true,  -- false = archivado
  add column if not exists contado_at    timestamptz,   -- última vez que se contó
  add column if not exists contado_por   text;

-- Un mismo código de barras no puede quedar en dos productos
create unique index if not exists inventario_codigo_unico
  on public.inventario (codigo_barras) where coalesce(codigo_barras, '') <> '';

-- 2) Ordenar lo que ya hay (solo la primera vez; lo que ya tenga categoría nueva no se toca):
--    los servicios y cobros que estaban como "REPUESTO" pasan a Servicios (sin stock)
--    y los repuestos se reparten en categorías según su nombre.
update public.inventario
   set es_servicio = true, categoria = 'Servicios'
 where es_servicio = false and categoria in ('REPUESTO', 'Repuestos', 'SERVICIO')
   and nombre ~* '^(ABONO|AJUSTE|ARREGLO|BAJADA|CAMBIO|CARGADA|CONVERSION|DESBLOQUEAR|DESPINCHE|INSTALACION|LAVADA|MANO DE OBRA|MANTENIMIENTO|POLINCHADA|RECTIFICACION|REPARACION|REVISION|SOLDADURA|TAPIZADO|VERIFICACION|PINTURA|PEDIDOS|PAGO)';
update public.inventario set categoria = case
    when nombre ~* 'FRENO|^BANDA|PASTILLA|CALIPER'                                   then 'Frenos'
    when nombre ~* '^(LLANTA|NEUMATICO|VALVULA|LIQUIDO ANTIPINCHAZO|TORNILLO DESPINCHE)' then 'Llantas y neumáticos'
    when nombre ~* 'BATERIA|^CELDA|^CARGADOR|BMS'                                    then 'Baterías y cargadores'
    when nombre ~* '^(CONTROLADORA|ACELERADOR|PANTALLA)'                             then 'Controladoras y aceleradores'
    when nombre ~* 'MOTOR|^RODAMIENTO|^RETENEDOR'                                    then 'Motor y rodamientos'
    when nombre ~* '^(BOMBILLO|DIRECCIONAL|FLASHER|LUZ|SOCKET)'                      then 'Luces y direccionales'
    when nombre ~* '^(FUSIBLE|PORTAFUSIBLE|PITO|MULTIPITO|BOTON|SWITCH|MANDO|ALARMA|BORNERA|ADAPTADOR 3|CONVERTIDOR|TACO ELECTRICO)' then 'Eléctrico y fusibles'
    when nombre ~* 'AMORTIGUADOR|^CUNA|TENEDOR'                                      then 'Suspensión y dirección'
    when nombre ~* '^TORNILLO'                                                       then 'Tornillería y consumibles'
    else 'Carrocería y accesorios' end
 where es_servicio = false and (categoria is null or categoria in ('REPUESTO', 'Repuestos', 'SERVICIO', ''));

-- 3) Registro de movimientos (cada entrada, venta, ajuste y conteo queda anotado)
create table if not exists public.inventario_movimientos (
  id              bigserial primary key,
  producto_id     uuid references public.inventario(id) on delete set null,
  producto_nombre text,
  tipo            text not null,      -- conteo, entrada, venta, anulacion, ajuste, orden
  cantidad        integer not null,   -- + entra, - sale
  stock_antes     integer,
  stock_despues   integer,
  costo_unit      numeric,
  proveedor       text,
  motivo          text,
  referencia      text,               -- id de la venta u orden
  usuario         text,
  fecha           timestamptz not null default now()
);
create index if not exists inventario_mov_producto on public.inventario_movimientos (producto_id, fecha desc);
create index if not exists inventario_mov_fecha on public.inventario_movimientos (fecha desc);

-- La app puede LEER el registro, pero solo puede escribir en él a través de mover_stock
alter table public.inventario_movimientos enable row level security;
drop policy if exists "leer movimientos" on public.inventario_movimientos;
create policy "leer movimientos" on public.inventario_movimientos for select to anon, authenticated using (true);
revoke insert, update, delete on public.inventario_movimientos from anon, authenticated;

-- 4) mover_stock: cambia el stock y lo anota en un solo paso (dos personas a la vez no se pisan)
--    p_fijar = true  -> el stock queda EXACTAMENTE en p_cantidad (conteo o ajuste)
--    p_fijar = false -> suma o resta p_cantidad (entrada, venta, anulación)
create or replace function public.mover_stock(
  p_producto   uuid,
  p_cantidad   integer,
  p_tipo       text,
  p_usuario    text    default null,
  p_motivo     text    default null,
  p_referencia text    default null,
  p_costo      numeric default null,
  p_proveedor  text    default null,
  p_fijar      boolean default false
) returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_antes integer; v_despues integer; v_nombre text; v_serv boolean;
begin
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
    (p_producto, v_nombre, p_tipo, v_despues - v_antes, v_antes, v_despues, p_costo, nullif(p_proveedor, ''), nullif(p_motivo, ''), p_referencia, p_usuario);

  return v_despues;
end;
$$;
revoke all on function public.mover_stock(uuid, integer, text, text, text, text, numeric, text, boolean) from public;
grant execute on function public.mover_stock(uuid, integer, text, text, text, text, numeric, text, boolean) to anon, authenticated;

-- Para revisar que quedó bien:
-- select es_servicio, categoria, count(*) from inventario group by 1, 2 order by 1, 2;
