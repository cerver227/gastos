-- =====================================================================
--  App Gastos — base de datos en Supabase
--  Cómo usarlo: Supabase > SQL Editor > New query > pegar TODO esto > Run.
--  Se puede volver a correr sin romper nada.
-- =====================================================================

-- ---------- Tablas ----------

-- Quién puede entrar a la app (y quién es administrador)
create table if not exists public.autorizados (
  email     text primary key,
  nombre    text,
  es_admin  boolean not null default false,
  creado    timestamptz not null default now()
);

-- Datos básicos de cada persona que ya entró (para que el admin vea nombres)
create table if not exists public.perfiles (
  id      uuid primary key references auth.users on delete cascade,
  email   text,
  nombre  text,
  creado  timestamptz not null default now()
);

-- Los gastos. Cada fila tiene dueño (user_id).
create table if not exists public.gastos (
  id           text primary key,
  user_id      uuid not null default auth.uid() references auth.users on delete cascade,
  monto        numeric(14,2) not null check (monto > 0),
  descripcion  text not null default '',
  medio        text,
  categoria    text,
  fecha        date not null,
  cuotas       int not null default 1,
  nota         text not null default '',
  borrado      boolean not null default false,   -- se marca en vez de borrar, para sincronizar entre celulares
  creado       timestamptz not null default now(),
  actualizado  timestamptz not null default now()
);
create index if not exists gastos_user_act on public.gastos (user_id, actualizado);
create index if not exists gastos_fecha    on public.gastos (fecha);

-- Ajustes de cada persona (medios de pago, categorías, moneda)
create table if not exists public.ajustes (
  user_id      uuid primary key default auth.uid() references auth.users on delete cascade,
  datos        jsonb not null default '{}',
  actualizado  timestamptz not null default now()
);

-- ---------- Funciones de ayuda ----------

create or replace function public.es_autorizado() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.autorizados a
                 where lower(a.email) = lower(auth.jwt() ->> 'email'));
$$;

create or replace function public.es_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.autorizados a
                 where lower(a.email) = lower(auth.jwt() ->> 'email') and a.es_admin);
$$;

-- La hora de "actualizado" la pone siempre el servidor
create or replace function public.marcar_actualizado() returns trigger
language plpgsql as $$
begin
  new.actualizado := now();
  return new;
end $$;

drop trigger if exists gastos_actualizado on public.gastos;
create trigger gastos_actualizado before insert or update on public.gastos
  for each row execute function public.marcar_actualizado();

drop trigger if exists ajustes_actualizado on public.ajustes;
create trigger ajustes_actualizado before insert or update on public.ajustes
  for each row execute function public.marcar_actualizado();

-- Cuando alguien entra por primera vez: si no está en la lista, se le niega la cuenta.
create or replace function public.al_crear_usuario() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.autorizados where lower(email) = lower(new.email)) then
    raise exception 'EMAIL_NO_AUTORIZADO';
  end if;
  insert into public.perfiles (id, email, nombre)
  values (new.id, new.email,
          coalesce(new.raw_user_meta_data ->> 'full_name', new.raw_user_meta_data ->> 'name', new.email))
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists al_crear_usuario on auth.users;
create trigger al_crear_usuario after insert on auth.users
  for each row execute function public.al_crear_usuario();

-- ---------- Seguridad: quién ve y toca qué ----------

alter table public.autorizados enable row level security;
alter table public.perfiles    enable row level security;
alter table public.gastos      enable row level security;
alter table public.ajustes     enable row level security;

-- Nadie sin cuenta (anon) puede tocar nada
revoke all on public.autorizados, public.perfiles, public.gastos, public.ajustes from anon;
grant select, insert, update on public.gastos, public.ajustes to authenticated;
grant select on public.perfiles to authenticated;
grant select, insert, update, delete on public.autorizados to authenticated;

-- gastos: cada uno ve y edita los suyos. La regla para ver (gastos_ver) está al final,
-- porque usa la columna "tipo".
drop policy if exists gastos_crear    on public.gastos;
drop policy if exists gastos_editar   on public.gastos;
create policy gastos_crear on public.gastos for insert to authenticated
  with check (user_id = auth.uid() and public.es_autorizado());
create policy gastos_editar on public.gastos for update to authenticated
  using (user_id = auth.uid() and public.es_autorizado())
  with check (user_id = auth.uid() and public.es_autorizado());

-- ajustes: igual que gastos
drop policy if exists ajustes_ver    on public.ajustes;
drop policy if exists ajustes_crear  on public.ajustes;
drop policy if exists ajustes_editar on public.ajustes;
create policy ajustes_ver on public.ajustes for select to authenticated
  using ((user_id = auth.uid() and public.es_autorizado()) or public.es_admin());
create policy ajustes_crear on public.ajustes for insert to authenticated
  with check (user_id = auth.uid() and public.es_autorizado());
create policy ajustes_editar on public.ajustes for update to authenticated
  using (user_id = auth.uid() and public.es_autorizado())
  with check (user_id = auth.uid() and public.es_autorizado());

-- perfiles: cada uno ve el suyo; el admin ve todos
drop policy if exists perfiles_ver on public.perfiles;
create policy perfiles_ver on public.perfiles for select to authenticated
  using (id = auth.uid() or public.es_admin());

-- autorizados: solo el admin ve y administra la lista
drop policy if exists autorizados_admin on public.autorizados;
create policy autorizados_admin on public.autorizados for all to authenticated
  using (public.es_admin()) with check (public.es_admin());

-- =====================================================================
--  ÚLTIMO PASO: poné tu email (el de Google con el que vas a entrar)
--  y corré esta línea. Te deja como administrador.
-- =====================================================================
-- insert into public.autorizados (email, nombre, es_admin)
-- values ('TU_EMAIL@gmail.com', 'Franco', true)
-- on conflict (email) do update set es_admin = true;

-- ---------- Mantener el proyecto activo ----------
-- Una tarea de GitHub (.github/workflows/mantener-activo.yml) llama a esta función
-- cada 3 días para que Supabase no pause el proyecto por inactividad (plan gratis).
create or replace function public.ping() returns text
language sql stable as $$ select 'ok'::text $$;
grant execute on function public.ping() to anon, authenticated;

-- ---------- Reintegros e ingresos ----------
-- 'gasto' (lo que pagaste), 'reintegro' (plata que te devolvieron; resta del gasto)
-- o 'ingreso' (plata que entró; no cambia el gasto).
alter table public.gastos add column if not exists tipo text not null default 'gasto';
alter table public.gastos drop constraint if exists gastos_tipo_check;
alter table public.gastos add constraint gastos_tipo_check check (tipo in ('gasto','reintegro','ingreso'));

-- Cada uno ve todo lo suyo; el admin ve gastos y reintegros de todos (solo lectura),
-- pero NO los ingresos ajenos: esos solo se ven entrando a Supabase.
drop policy if exists gastos_ver on public.gastos;
create policy gastos_ver on public.gastos for select to authenticated
  using ((user_id = auth.uid() and public.es_autorizado())
         or (public.es_admin() and tipo <> 'ingreso'));
