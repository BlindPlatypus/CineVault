-- CineVault: Datenbank einrichten
-- Einmal komplett in Supabase > SQL Editor einfügen und auf "Run" tippen.
-- Darf auch mehrfach ausgeführt werden.

-- ---------- Tabellen ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users on delete cascade,
  email text,
  name text,
  color text default '#f2c14e',
  img text default '',
  role text not null default 'sammler' check (role in ('admin','sammler','beobachter')),
  coll uuid not null,                -- wessen Sammlung: Sammler = eigene id, Beobachter = id des Sammlers
  created_at timestamptz default now(),
  last_seen timestamptz
);

create table if not exists public.invites (
  email text primary key,
  name text,
  role text not null default 'sammler' check (role in ('sammler','beobachter')),
  coll uuid,                         -- bei Beobachtern: Sammlung, die sie sehen
  invited_by uuid references public.profiles on delete set null,
  created_at timestamptz default now()
);

create table if not exists public.films (
  gid bigint generated always as identity primary key,
  owner uuid not null references public.profiles on delete cascade,
  fid int not null,
  data jsonb not null,
  updated_at timestamptz default now(),
  unique (owner, fid)
);
create index if not exists films_owner_upd on public.films (owner, updated_at);

create table if not exists public.requests (
  id bigint generated always as identity primary key,
  film bigint not null references public.films (gid) on delete cascade,
  from_user uuid not null references public.profiles on delete cascade,
  to_user uuid not null references public.profiles on delete cascade,
  status text not null default 'open' check (status in ('open','yes','no')),
  reason text default '',
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

create table if not exists public.activity (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles on delete cascade default auth.uid(),
  kind text not null,
  n int not null default 1,
  at timestamptz default now()
);
create index if not exists activity_user_at on public.activity (user_id, at);

create table if not exists public.config (
  k text primary key,
  v text
);

-- ---------- Hilfsfunktionen ----------
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as
$$ select role from profiles where id = auth.uid() $$;

create or replace function public.my_coll() returns uuid
language sql stable security definer set search_path = public as
$$ select coll from profiles where id = auth.uid() $$;

create or replace function public.touch() returns trigger
language plpgsql as $$ begin new.updated_at = now(); return new; end $$;

drop trigger if exists films_touch on public.films;
create trigger films_touch before update on public.films for each row execute function public.touch();
drop trigger if exists requests_touch on public.requests;
create trigger requests_touch before update on public.requests for each row execute function public.touch();

-- Neue Anmeldung: der allererste Nutzer wird Admin, alle anderen brauchen eine Einladung (7 Tage gültig).
create or replace function public.create_profile(uid uuid, mail text) returns void
language plpgsql security definer set search_path = public as $$
declare inv invites; cnt int;
begin
  if exists (select 1 from profiles where id = uid) then return; end if;
  select count(*) into cnt from profiles;
  if cnt = 0 then
    insert into profiles (id, email, name, role, coll)
    values (uid, mail, initcap(split_part(mail, '@', 1)), 'admin', uid);
    return;
  end if;
  select * into inv from invites
   where lower(email) = lower(mail) and created_at > now() - interval '7 days';
  if not found then
    raise exception 'CV_NOT_INVITED';
  end if;
  insert into profiles (id, email, name, color, role, coll)
  values (uid, mail,
          coalesce(nullif(inv.name, ''), initcap(split_part(mail, '@', 1))),
          (array['#4b8ef0','#3cc9a0','#b46cff','#ff9a3c','#ff6b6b'])[1 + floor(random() * 5)::int],
          inv.role,
          case when inv.role = 'beobachter' then coalesce(inv.coll, inv.invited_by) else uid end);
  delete from invites where email = inv.email;
end $$;
revoke execute on function public.create_profile(uuid, text) from public, anon, authenticated;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.create_profile(new.id, new.email);
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Für Konten, die schon vor dem Skript angelegt wurden: die App holt das Profil damit nach.
create or replace function public.claim_profile() returns void
language plpgsql security definer set search_path = public as $$
declare mail text;
begin
  select email into mail from auth.users where id = auth.uid();
  if mail is null then raise exception 'CV_NO_USER'; end if;
  perform public.create_profile(auth.uid(), mail);
end $$;
revoke execute on function public.claim_profile() from public, anon;
grant execute on function public.claim_profile() to authenticated;

-- ---------- Sicherheitsregeln (Row Level Security) ----------
alter table public.profiles enable row level security;
alter table public.invites  enable row level security;
alter table public.films    enable row level security;
alter table public.requests enable row level security;
alter table public.activity enable row level security;
alter table public.config   enable row level security;

-- Profile: alle Mitglieder sehen sich, jeder ändert nur Name, Farbe, Bild und "zuletzt aktiv" bei sich selbst.
drop policy if exists p_sel on public.profiles;
create policy p_sel on public.profiles for select to authenticated using (true);
drop policy if exists p_upd on public.profiles;
create policy p_upd on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());
revoke update on public.profiles from authenticated, anon;
grant update (name, color, img, last_seen) on public.profiles to authenticated;

-- Einladungen: nur der Admin.
drop policy if exists i_all on public.invites;
create policy i_all on public.invites for all to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');

-- Filme: alle Mitglieder sehen alle Regale. Sammler legen nur in ihrem eigenen Regal an oder löschen dort.
-- Ändern dürfen der Sammler und seine Beobachter (für "gesehen").
drop policy if exists f_sel on public.films;
create policy f_sel on public.films for select to authenticated using (true);
drop policy if exists f_ins on public.films;
create policy f_ins on public.films for insert to authenticated
  with check (owner = auth.uid() and public.my_role() in ('admin','sammler'));
drop policy if exists f_del on public.films;
create policy f_del on public.films for delete to authenticated
  using (owner = auth.uid() and public.my_role() in ('admin','sammler'));
drop policy if exists f_upd on public.films;
create policy f_upd on public.films for update to authenticated
  using (owner = public.my_coll()) with check (owner = public.my_coll());

-- Leihanfragen: sehen nur Absender und Empfänger.
drop policy if exists r_sel on public.requests;
create policy r_sel on public.requests for select to authenticated
  using (from_user = auth.uid() or to_user = auth.uid());
drop policy if exists r_ins on public.requests;
create policy r_ins on public.requests for insert to authenticated
  with check (from_user = auth.uid() and public.my_role() in ('admin','sammler'));
drop policy if exists r_upd on public.requests;
create policy r_upd on public.requests for update to authenticated
  using (to_user = auth.uid() or from_user = auth.uid());
drop policy if exists r_del on public.requests;
create policy r_del on public.requests for delete to authenticated
  using (from_user = auth.uid());

-- Statistik: jeder schreibt seine eigenen Einträge, nur der Admin liest.
drop policy if exists a_ins on public.activity;
create policy a_ins on public.activity for insert to authenticated with check (user_id = auth.uid());
drop policy if exists a_sel on public.activity;
create policy a_sel on public.activity for select to authenticated using (public.my_role() = 'admin');

-- Einstellungen (z. B. TMDB-Schlüssel): alle lesen, nur der Admin schreibt.
drop policy if exists c_sel on public.config;
create policy c_sel on public.config for select to authenticated using (true);
drop policy if exists c_ins on public.config;
create policy c_ins on public.config for insert to authenticated with check (public.my_role() = 'admin');
drop policy if exists c_upd on public.config;
create policy c_upd on public.config for update to authenticated using (public.my_role() = 'admin');

-- ---------- Zugriffsrechte (neue Supabase-Projekte vergeben sie nicht mehr automatisch) ----------
grant usage on schema public to authenticated;
grant select on public.profiles to authenticated;
grant select, insert, update, delete on public.invites, public.films, public.requests, public.config to authenticated;
grant select, insert on public.activity to authenticated;
grant usage, select on all sequences in schema public to authenticated;
grant execute on function public.my_role(), public.my_coll() to authenticated;

-- ---------- Speicher für Cover und Profilbilder ----------
insert into storage.buckets (id, name, public) values ('covers', 'covers', true) on conflict (id) do nothing;
insert into storage.buckets (id, name, public) values ('avatars', 'avatars', true) on conflict (id) do nothing;

drop policy if exists s_ins on storage.objects;
create policy s_ins on storage.objects for insert to authenticated
  with check (bucket_id in ('covers','avatars') and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists s_upd on storage.objects;
create policy s_upd on storage.objects for update to authenticated
  using (bucket_id in ('covers','avatars') and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists s_del on storage.objects;
create policy s_del on storage.objects for delete to authenticated
  using (bucket_id in ('covers','avatars') and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists s_sel on storage.objects;
create policy s_sel on storage.objects for select to authenticated
  using (bucket_id in ('covers','avatars'));

-- ---------- Push-Benachrichtigungen und Echtzeit ----------
create table if not exists public.push_subs (
  endpoint text primary key,
  user_id uuid not null references public.profiles on delete cascade default auth.uid(),
  sub jsonb not null,
  created_at timestamptz default now()
);
alter table public.push_subs enable row level security;
drop policy if exists ps_all on public.push_subs;
create policy ps_all on public.push_subs for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
grant select, insert, update, delete on public.push_subs to authenticated;

alter table public.requests add column if not exists pushed text default '';

grant all on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;

do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'films') then
      alter publication supabase_realtime add table public.films;
    end if;
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'requests') then
      alter publication supabase_realtime add table public.requests;
    end if;
  end if;
end $$;

-- ---------- Zweites Profil ohne eigenes Konto (z. B. Nicole auf Bens Handy) ----------
alter table public.profiles add column if not exists partner jsonb;
grant update (partner) on public.profiles to authenticated;

-- Schnittstelle über neue Spalten informieren
notify pgrst, 'reload schema';
