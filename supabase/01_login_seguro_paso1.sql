-- PASO 1 (no rompe nada: la app vieja sigue funcionando)
-- Guarda una version cifrada (bcrypt) de cada PIN y crea la funcion de login en el servidor.

alter table public.usuarios
  add column if not exists pin_hash text,
  add column if not exists intentos_fallidos int not null default 0,
  add column if not exists bloqueado_hasta timestamptz;

update public.usuarios
   set pin_hash = extensions.crypt(pin, extensions.gen_salt('bf'))
 where pin is not null and pin <> '' and pin_hash is null;

-- Cada vez que se guarda un PIN nuevo, se cifra automaticamente.
create or replace function public.usuarios_cifrar_pin()
returns trigger language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.pin is not null and new.pin <> '' then
    new.pin_hash := extensions.crypt(new.pin, extensions.gen_salt('bf'));
    new.intentos_fallidos := 0;
    new.bloqueado_hasta := null;
  end if;
  return new;
end $$;

drop trigger if exists usuarios_cifrar_pin on public.usuarios;
create trigger usuarios_cifrar_pin
  before insert or update of pin on public.usuarios
  for each row execute function public.usuarios_cifrar_pin();

-- Login en el servidor: recibe nombre + PIN y devuelve solo id, nombre, rol (nunca el PIN).
-- Tras 5 intentos fallidos seguidos, ese nombre queda bloqueado 5 minutos.
create or replace function public.login_usuario(p_nombre text, p_pin text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare
  v_nombre text := lower(trim(coalesce(p_nombre, '')));
  v_user   public.usuarios%rowtype;
  v_hasta  timestamptz;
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

  return json_build_object('ok', true, 'usuario',
    json_build_object('id', v_user.id, 'nombre', v_user.nombre, 'rol', v_user.rol, 'activo', v_user.activo));
end $$;

revoke all on function public.login_usuario(text, text) from public;
grant execute on function public.login_usuario(text, text) to anon, authenticated;
