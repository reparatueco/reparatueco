-- PASO 2 (solo despues de publicar la app nueva y probar que se puede entrar)
-- Borra los PIN en texto plano y prohibe leer las columnas secretas con la clave publica.

-- El trigger ahora tambien borra el PIN en texto plano despues de cifrarlo.
create or replace function public.usuarios_cifrar_pin()
returns trigger language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.pin is not null and new.pin <> '' then
    new.pin_hash := extensions.crypt(new.pin, extensions.gen_salt('bf'));
    new.intentos_fallidos := 0;
    new.bloqueado_hasta := null;
  end if;
  new.pin := null;
  return new;
end $$;

alter table public.usuarios alter column pin drop not null;
update public.usuarios set pin = null where pin is not null;

-- La clave publica (anon) solo puede leer columnas no secretas.
revoke select, insert, update on public.usuarios from anon, authenticated;
grant select (id, nombre, rol, activo, created_at) on public.usuarios to anon, authenticated;
grant insert (nombre, pin, rol, activo) on public.usuarios to anon, authenticated;
grant update (nombre, pin, rol, activo) on public.usuarios to anon, authenticated;
