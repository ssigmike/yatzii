-- =====================================================================
-- Yatzii – Supabase adatbázis
-- Másold be az egészet: Supabase → SQL Editor → New query → Run.
-- Többször is lefuttatható (nem töröl adatot).
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------- táblák ----------
create table if not exists public.profiles (
  id         uuid primary key references auth.users(id) on delete cascade,
  name       text not null check (char_length(name) between 1 and 16),
  emoji      text not null default '🎲',
  seen_at    timestamptz,                       -- utolsó aktivitás (nyitott appnál nem küldünk értesítést)
  created_at timestamptz not null default now()
);

create table if not exists public.games (
  id         uuid primary key default gen_random_uuid(),
  code       text not null,
  status     text not null default 'lobby' check (status in ('lobby','playing','done','abandoned')),
  host       uuid not null references public.profiles(id) on delete cascade,
  player_ids uuid[] not null default '{}',
  state      jsonb not null default '{}'::jsonb,
  version    int  not null default 0,
  next_game  uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index if not exists games_active_code on public.games(code) where status in ('lobby','playing');
create index if not exists games_players on public.games using gin (player_ids);

create table if not exists public.results (
  game_id     uuid not null references public.games(id) on delete cascade,
  player_id   uuid not null references public.profiles(id) on delete cascade,
  score       int  not null,
  won         boolean not null,
  yachts      int  not null default 0,
  finished_at timestamptz not null default now(),
  primary key (game_id, player_id)
);

create table if not exists public.push_subs (
  endpoint   text primary key,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  sub        jsonb not null,
  created_at timestamptz not null default now()
);

-- ---------- jogosultságok (RLS) ----------
alter table public.profiles  enable row level security;
alter table public.games     enable row level security;
alter table public.results   enable row level security;
alter table public.push_subs enable row level security;

drop policy if exists profiles_read  on public.profiles;
drop policy if exists profiles_write on public.profiles;
drop policy if exists games_read     on public.games;
drop policy if exists results_read   on public.results;
drop policy if exists push_own       on public.push_subs;

create policy profiles_read  on public.profiles  for select to authenticated using (true);
create policy profiles_write on public.profiles  for update to authenticated using (id = auth.uid()) with check (id = auth.uid());
create policy games_read     on public.games     for select to authenticated using (auth.uid() = any (player_ids));
create policy results_read   on public.results   for select to authenticated using (true);
create policy push_own       on public.push_subs for all    to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
-- A games táblát csak az alábbi függvények írják (security definer), közvetlen írás nincs.

-- ---------- élő frissítés (Realtime) ----------
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'games') then
    alter publication supabase_realtime add table public.games;
  end if;
end $$;

-- ---------- segédfüggvények ----------
create or replace function public.yz_me() returns public.profiles
language plpgsql security definer set search_path = public as $$
declare me public.profiles;
begin
  if auth.uid() is null then raise exception 'NOT_LOGGED_IN'; end if;
  select * into me from public.profiles where id = auth.uid();
  if not found then raise exception 'NO_PROFILE'; end if;
  return me;
end $$;

create or replace function public.yz_active_for(uid uuid) returns public.games
language sql stable security definer set search_path = public as $$
  select * from public.games
  where uid = any (player_ids) and status in ('lobby','playing')
  order by updated_at desc limit 1
$$;

create or replace function public.yz_player_json(p public.profiles) returns jsonb
language sql immutable as $$
  select jsonb_build_object('id', p.id, 'name', p.name, 'emoji', p.emoji)
$$;

-- ---------- profil ----------
create or replace function public.yz_set_profile(p_name text, p_emoji text) returns public.profiles
language plpgsql security definer set search_path = public as $$
declare me public.profiles; n text := left(btrim(coalesce(p_name, '')), 16);
begin
  if auth.uid() is null then raise exception 'NOT_LOGGED_IN'; end if;
  if n = '' then raise exception 'BAD_NAME'; end if;
  insert into public.profiles (id, name, emoji) values (auth.uid(), n, coalesce(nullif(p_emoji, ''), '🎲'))
  on conflict (id) do update set name = excluded.name, emoji = excluded.emoji
  returning * into me;
  return me;
end $$;

create or replace function public.yz_ping() returns void
language sql security definer set search_path = public as $$
  update public.profiles set seen_at = now() where id = auth.uid()
$$;

-- ---------- játék: létrehozás, csatlakozás, kilépés ----------
create or replace function public.yz_create() returns public.games
language plpgsql security definer set search_path = public as $$
declare me public.profiles; g public.games; c text; abc text := 'ABCDEFGHJKLMNPRSTUVWXYZ';
begin
  me := public.yz_me();
  g := public.yz_active_for(me.id);
  if g.id is not null then return g; end if;       -- egyszerre csak egy félbehagyott játszma
  loop
    c := '';
    for i in 1..4 loop c := c || substr(abc, 1 + floor(random() * length(abc))::int, 1); end loop;
    exit when not exists (select 1 from public.games where code = c and status in ('lobby','playing'));
  end loop;
  insert into public.games (code, host, player_ids, state)
  values (c, me.id, array[me.id], jsonb_build_object('players', jsonb_build_array(public.yz_player_json(me))))
  returning * into g;
  return g;
end $$;

create or replace function public.yz_join(p_code text) returns public.games
language plpgsql security definer set search_path = public as $$
declare me public.profiles; g public.games; other public.games;
begin
  me := public.yz_me();
  select * into g from public.games where code = upper(btrim(p_code)) and status in ('lobby','playing') for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  if me.id = any (g.player_ids) then return g; end if;
  other := public.yz_active_for(me.id);
  if other.id is not null then raise exception 'ACTIVE_GAME'; end if;
  if g.status <> 'lobby' then raise exception 'STARTED'; end if;
  if cardinality(g.player_ids) >= 4 then raise exception 'FULL'; end if;
  update public.games
     set player_ids = player_ids || me.id,
         state = jsonb_set(state, '{players}', coalesce(state -> 'players', '[]'::jsonb) || jsonb_build_array(public.yz_player_json(me))),
         version = version + 1, updated_at = now()
   where id = g.id returning * into g;
  return g;
end $$;

create or replace function public.yz_leave(p_game uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me public.profiles; g public.games;
begin
  me := public.yz_me();
  select * into g from public.games where id = p_game for update;
  if not found or not (me.id = any (g.player_ids)) then raise exception 'NOT_FOUND'; end if;
  if g.status <> 'lobby' then raise exception 'STARTED'; end if;
  if g.host = me.id then
    update public.games set status = 'abandoned', version = version + 1, updated_at = now() where id = g.id;
  else
    update public.games
       set player_ids = array_remove(player_ids, me.id),
           state = jsonb_set(state, '{players}', coalesce((select jsonb_agg(x) from jsonb_array_elements(state -> 'players') x where x ->> 'id' <> me.id::text), '[]'::jsonb)),
           version = version + 1, updated_at = now()
     where id = g.id;
  end if;
end $$;

create or replace function public.yz_abandon(p_game uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me public.profiles; g public.games;
begin
  me := public.yz_me();
  select * into g from public.games where id = p_game for update;
  if not found or not (me.id = any (g.player_ids)) then raise exception 'NOT_FOUND'; end if;
  if g.status not in ('lobby','playing') then return; end if;
  update public.games
     set status = 'abandoned', state = state || jsonb_build_object('abandonedBy', me.name),
         version = version + 1, updated_at = now()
   where id = g.id;
end $$;

-- ---------- játék: indítás és lépések ----------
-- A kliens küldi az új állapotot; a szerver ellenőrzi, hogy
--  * a küldő van soron (az előző állapot szerint),
--  * a verzió egyezik (nincs elcsúszás),
--  * a játékosok és a már beírt pontok nem változtak.
create or replace function public.yz_ids(s jsonb) returns text[]
language sql immutable as $$
  select coalesce(array_agg(x ->> 'id' order by ord), '{}') from jsonb_array_elements(s -> 'players') with ordinality as t(x, ord)
$$;

create or replace function public.yz_start(p_game uuid, p_state jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare me public.profiles; g public.games; ids text[];
begin
  me := public.yz_me();
  select * into g from public.games where id = p_game for update;
  if not found or not (me.id = any (g.player_ids)) then raise exception 'NOT_FOUND'; end if;
  if g.host <> me.id then raise exception 'NOT_HOST'; end if;
  if g.status <> 'lobby' then raise exception 'STARTED'; end if;
  if cardinality(g.player_ids) < 2 then raise exception 'NEED_PLAYERS'; end if;
  ids := public.yz_ids(p_state);
  if cardinality(ids) <> cardinality(g.player_ids)
     or exists (select 1 from unnest(g.player_ids) pid where not (pid::text = any (ids))) then
    raise exception 'BAD_STATE';
  end if;
  update public.games set status = 'playing', state = p_state, version = version + 1, updated_at = now()
   where id = g.id returning version into g.version;
  return g.version;
end $$;

create or replace function public.yz_move(p_game uuid, p_version int, p_state jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare me public.profiles; g public.games; cur int; n int; k text; v jsonb; old_p jsonb; new_p jsonb; r jsonb;
begin
  me := public.yz_me();
  select * into g from public.games where id = p_game for update;
  if not found or not (me.id = any (g.player_ids)) then raise exception 'NOT_FOUND'; end if;
  if g.status <> 'playing' then raise exception 'NOT_PLAYING'; end if;
  if g.version <> p_version then raise exception 'STALE'; end if;
  cur := (g.state ->> 'cur')::int;
  if (g.state -> 'players' -> cur ->> 'id') <> me.id::text then raise exception 'NOT_YOUR_TURN'; end if;
  if public.yz_ids(p_state) <> public.yz_ids(g.state) then raise exception 'BAD_STATE'; end if;
  n := jsonb_array_length(g.state -> 'players');
  for i in 0 .. n - 1 loop
    old_p := g.state -> 'players' -> i;  new_p := p_state -> 'players' -> i;
    for k, v in select * from jsonb_each(coalesce(old_p -> 'scores', '{}'::jsonb)) loop
      if v <> 'null'::jsonb and (new_p -> 'scores' -> k) is distinct from v then raise exception 'BAD_STATE'; end if;
    end loop;
    if i <> cur and (new_p -> 'scores') is distinct from (old_p -> 'scores') then raise exception 'BAD_STATE'; end if;
  end loop;

  if coalesce((p_state ->> 'done')::boolean, false) then
    update public.games set state = p_state, status = 'done', version = version + 1, updated_at = now()
     where id = g.id returning version into g.version;
    for r in select * from jsonb_array_elements(coalesce(p_state -> 'final', '[]'::jsonb)) loop
      if (r ->> 'id')::uuid = any (g.player_ids) then
        insert into public.results (game_id, player_id, score, won, yachts)
        values (g.id, (r ->> 'id')::uuid, (r ->> 'score')::int, coalesce((r ->> 'won')::boolean, false), coalesce((r ->> 'yachts')::int, 0))
        on conflict do nothing;
      end if;
    end loop;
  else
    update public.games set state = p_state, version = version + 1, updated_at = now()
     where id = g.id returning version into g.version;
  end if;
  return g.version;
end $$;

-- ---------- visszavágó ----------
create or replace function public.yz_rematch(p_game uuid) returns public.games
language plpgsql security definer set search_path = public as $$
declare me public.profiles; g public.games; ng public.games; c text; abc text := 'ABCDEFGHJKLMNPRSTUVWXYZ'; ids uuid[]; pl jsonb;
begin
  me := public.yz_me();
  select * into g from public.games where id = p_game for update;
  if not found or not (me.id = any (g.player_ids)) then raise exception 'NOT_FOUND'; end if;
  if g.next_game is not null then
    select * into ng from public.games where id = g.next_game;
    return ng;
  end if;
  if g.status <> 'done' then raise exception 'NOT_DONE'; end if;
  ng := public.yz_active_for(me.id);
  if ng.id is not null then raise exception 'ACTIVE_GAME'; end if;
  -- az előző sorrendben mindenki, akinek nincs másik futó játszmája
  select array_agg(pid order by ord), jsonb_agg(public.yz_player_json(p) order by ord)
    into ids, pl
    from unnest(g.player_ids) with ordinality as t(pid, ord)
    join public.profiles p on p.id = t.pid
   where (public.yz_active_for(t.pid)).id is null;
  loop
    c := '';
    for i in 1..4 loop c := c || substr(abc, 1 + floor(random() * length(abc))::int, 1); end loop;
    exit when not exists (select 1 from public.games where code = c and status in ('lobby','playing'));
  end loop;
  insert into public.games (code, host, player_ids, state)
  values (c, me.id, ids, jsonb_build_object('players', pl)) returning * into ng;
  update public.games set next_game = ng.id, version = version + 1, updated_at = now() where id = g.id;
  return ng;
end $$;

-- ---------- lekérdezések ----------
create or replace function public.yz_my_active() returns public.games
language plpgsql security definer set search_path = public as $$
declare me public.profiles;
begin
  me := public.yz_me();
  return public.yz_active_for(me.id);
end $$;

-- Az összes befejezett játszma, amiben részt vettél (statisztikához), időrendben.
create or replace function public.yz_history() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(h order by (h ->> 't')::bigint), '[]'::jsonb) from (
    select jsonb_build_object(
      't', (extract(epoch from max(r.finished_at)) * 1000)::bigint,
      'ps', jsonb_agg(jsonb_build_object('id', p.id, 'n', p.name, 'e', p.emoji, 's', r.score, 'y', r.yachts, 'w', r.won) order by r.score desc)
    ) as h
    from public.results r join public.profiles p on p.id = r.player_id
    where r.game_id in (select game_id from public.results where player_id = auth.uid())
    group by r.game_id
    order by max(r.finished_at) desc
    limit 300
  ) q
$$;

-- ---------- függvényjogok ----------
do $$ declare f text; begin
  foreach f in array array['yz_me()','yz_active_for(uuid)','yz_player_json(public.profiles)','yz_ids(jsonb)','yz_set_profile(text,text)','yz_ping()','yz_create()','yz_join(text)','yz_leave(uuid)','yz_abandon(uuid)','yz_start(uuid,jsonb)','yz_move(uuid,int,jsonb)','yz_rematch(uuid)','yz_my_active()','yz_history()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
  end loop;
  foreach f in array array['yz_set_profile(text,text)','yz_ping()','yz_create()','yz_join(text)','yz_leave(uuid)','yz_abandon(uuid)','yz_start(uuid,jsonb)','yz_move(uuid,int,jsonb)','yz_rematch(uuid)','yz_my_active()','yz_history()'] loop
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
