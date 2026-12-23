-- =====================================================================
-- Nomina — konta użytkowników (Supabase)
-- Wklej całość w Supabase: SQL Editor → New query → Run.
-- Skrypt można uruchomić ponownie: niczego nie usuwa ani nie dubluje.
-- =====================================================================

-- Profil: nick widoczny w rankingu (e-mail nigdy nie jest publiczny)
create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  nick text not null,
  created_at timestamptz not null default now(),
  constraint nick_format check (char_length(nick) between 3 and 20 and nick ~ '^[A-Za-z0-9ĄĆĘŁŃÓŚŹŻąćęłńóśźż_.-]+$')
);
create unique index if not exists profiles_nick_unique on public.profiles (lower(nick));

-- Zdjęcie profilowe (od wersji 1.0.3): ścieżka pliku w Storage, np. <id>/avatar.jpg?v=1732712345
alter table public.profiles add column if not exists avatar text;
-- „Teraz w aplikacji” (od wersji 1.0.4): kiedy ktoś ostatnio był w aplikacji
alter table public.profiles add column if not exists seen_at timestamptz;
alter table public.profiles drop constraint if exists avatar_path;
alter table public.profiles add constraint avatar_path
  check (avatar is null or avatar ~ ('^' || id::text || '/avatar\.jpg\?v=[0-9]{1,15}$'));

-- Postępy nauki (prywatne — widzi je tylko właściciel)
create table if not exists public.progress (
  user_id uuid primary key references auth.users (id) on delete cascade,
  data jsonb not null,
  updated_at timestamptz not null default now()
);

-- Statystyki do rankingu (jedna linia na dział: kości / więzadła / mięśnie / nerwy i naczynia / narządy)
create table if not exists public.stats (
  user_id uuid not null references auth.users (id) on delete cascade,
  sec text not null check (sec in ('kosci', 'wiezadla', 'miesnie', 'nerwy', 'narzady')),
  known int not null default 0 check (known between 0 and 5000),
  total int not null default 0 check (total between 0 and 5000),
  best_exam int not null default 0 check (best_exam between 0 and 100),
  exams int not null default 0 check (exams between 0 and 100000),
  streak int not null default 0 check (streak between 0 and 10000),
  updated_at timestamptz not null default now(),
  primary key (user_id, sec),
  constraint known_le_total check (known <= total)
);

alter table public.profiles enable row level security;
alter table public.progress enable row level security;
alter table public.stats enable row level security;

drop policy if exists "profiles: każdy czyta" on public.profiles;
create policy "profiles: każdy czyta" on public.profiles for select to anon, authenticated using (true);
drop policy if exists "profiles: właściciel zmienia" on public.profiles;
create policy "profiles: właściciel zmienia" on public.profiles for update to authenticated
  using ((select auth.uid()) = id) with check ((select auth.uid()) = id);

drop policy if exists "progress: tylko właściciel" on public.progress;
create policy "progress: tylko właściciel" on public.progress for all to authenticated
  using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

drop policy if exists "stats: każdy czyta" on public.stats;
create policy "stats: każdy czyta" on public.stats for select to anon, authenticated using (true);
drop policy if exists "stats: właściciel dodaje" on public.stats;
create policy "stats: właściciel dodaje" on public.stats for insert to authenticated with check ((select auth.uid()) = user_id);
drop policy if exists "stats: właściciel zmienia" on public.stats;
create policy "stats: właściciel zmienia" on public.stats for update to authenticated
  using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);

grant select on public.profiles, public.stats to anon, authenticated;
grant update (nick, avatar) on public.profiles to authenticated;
grant select, insert, update on public.progress to authenticated;
grant insert, update on public.stats to authenticated;

-- Ranking: nick + statystyki; seria dni liczy się tylko, jeśli ktoś uczył się w ostatnich 2 dniach
create or replace view public.ranking with (security_invoker = on) as
  select p.nick, s.sec, s.known, s.total, s.best_exam, s.exams,
         case when s.updated_at >= now() - interval '48 hours' then s.streak else 0 end as streak,
         s.updated_at, p.avatar,
         coalesce(p.seen_at > now() - interval '40 seconds', false) as online
  from public.stats s join public.profiles p on p.id = s.user_id;
grant select on public.ranking to anon, authenticated;

-- Nowe konto → profil z nickiem podanym przy rejestracji
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (id, nick)
  values (new.id, coalesce(nullif(trim(new.raw_user_meta_data ->> 'nick'), ''), 'user_' || substr(new.id::text, 1, 8)));
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users for each row execute function public.handle_new_user();

-- Czy nick jest wolny (sprawdzane przed rejestracją)
create or replace function public.nick_available(n text) returns boolean
language sql stable security definer set search_path = '' as $$
  select not exists (select 1 from public.profiles where lower(nick) = lower(trim(n)));
$$;
grant execute on function public.nick_available(text) to anon, authenticated;

-- Usunięcie własnego konta (razem z postępami i wpisem w rankingu)
create or replace function public.delete_user() returns void
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  delete from auth.users where id = auth.uid();
end $$;
revoke execute on function public.delete_user() from public, anon;
grant execute on function public.delete_user() to authenticated;

-- Zdjęcia profilowe: publiczny folder „avatars” (każdy może obejrzeć zdjęcie, zmienić tylko własne).
-- Jeden plik na osobę: <id>/avatar.jpg, maks. 512 KB, tylko JPG (aplikacja sama kadruje i zmniejsza zdjęcie).
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', true, 524288, array['image/jpeg'])
on conflict (id) do update set public = true, file_size_limit = 524288, allowed_mime_types = array['image/jpeg'];

drop policy if exists "avatars: własne czyta" on storage.objects;
create policy "avatars: własne czyta" on storage.objects for select to authenticated
  using (bucket_id = 'avatars' and name = (select auth.uid())::text || '/avatar.jpg');
drop policy if exists "avatars: własne dodaje" on storage.objects;
create policy "avatars: własne dodaje" on storage.objects for insert to authenticated
  with check (bucket_id = 'avatars' and name = (select auth.uid())::text || '/avatar.jpg');
drop policy if exists "avatars: własne zmienia" on storage.objects;
create policy "avatars: własne zmienia" on storage.objects for update to authenticated
  using (bucket_id = 'avatars' and name = (select auth.uid())::text || '/avatar.jpg')
  with check (bucket_id = 'avatars' and name = (select auth.uid())::text || '/avatar.jpg');
drop policy if exists "avatars: własne usuwa" on storage.objects;
create policy "avatars: własne usuwa" on storage.objects for delete to authenticated
  using (bucket_id = 'avatars' and name = (select auth.uid())::text || '/avatar.jpg');

-- =====================================================================
-- Pojedynki na żywo (od wersji 1.0.4)
-- Dwóch graczy, te same 10 pytań w tym samym czasie. Serwer pilnuje zegara:
-- pytanie kończy się, gdy obaj odpowiedzą albo minie limit; potem 3 s na pokazanie wyniku.
-- =====================================================================

create table if not exists public.duels (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('invite', 'random', 'link')),
  sec text not null check (sec in ('kosci', 'wiezadla', 'miesnie', 'nerwy', 'narzady')),
  a uuid not null references auth.users (id) on delete cascade,   -- wyzywający
  b uuid references auth.users (id) on delete cascade,            -- przeciwnik
  status text not null default 'waiting' check (status in ('waiting', 'live', 'done', 'declined', 'cancelled', 'expired')),
  q jsonb not null check (jsonb_typeof(q) = 'array' and jsonb_array_length(q) = 10 and pg_column_size(q) < 16000),
  a_ans jsonb not null default '[]',
  b_ans jsonb not null default '[]',
  a_ping timestamptz not null default now(),
  b_ping timestamptz,
  created_at timestamptz not null default now(),
  started_at timestamptz,
  ended_at timestamptz,
  a_score int,
  b_score int,
  winner uuid,
  forfeit uuid
);
-- reakcje w trakcie pojedynku (od 1.0.6): ostatnie 12 emotek / GIF-ów i licznik na gracza
alter table public.duels add column if not exists reacts jsonb not null default '[]';
alter table public.duels add column if not exists a_rn int not null default 0;
alter table public.duels add column if not exists b_rn int not null default 0;
create index if not exists duels_a_idx on public.duels (a, created_at desc);
create index if not exists duels_b_idx on public.duels (b, created_at desc);
create index if not exists duels_wait_idx on public.duels (kind, sec, created_at) where status = 'waiting';
alter table public.duels enable row level security;
drop policy if exists "duels: uczestnicy czytają" on public.duels;
create policy "duels: uczestnicy czytają" on public.duels for select to authenticated
  using ((select auth.uid()) = a or (select auth.uid()) = b);
grant select on public.duels to authenticated;
-- zmiany wyłącznie przez funkcje poniżej

-- Czasy: limit na pytanie (wybór / wpisywanie), pokazanie wyniku pytania, odliczanie przed startem
create or replace function public.duel_lim(t text) returns interval language sql immutable
  as $$ select case when t = 'w' then interval '30 seconds' else interval '15 seconds' end $$;
create or replace function public.duel_gap() returns interval language sql immutable as $$ select interval '3 seconds' $$;
create or replace function public.duel_cd() returns interval language sql immutable as $$ select interval '4 seconds' $$;

-- Odpowiedź gracza na pytanie i (albo null)
create or replace function public.duel_ans(ans jsonb, i int) returns jsonb language sql immutable
  as $$ select x from jsonb_array_elements(ans) x where (x ->> 'i')::int = i limit 1 $$;

-- Oś czasu: początki i końce 10 pytań
create or replace function public.duel_tl(d public.duels, out starts timestamptz[], out ends timestamptz[])
language plpgsql stable set search_path = '' as $$
declare t timestamptz := d.started_at; e timestamptz; aa jsonb; bb jsonb;
begin
  starts := '{}'; ends := '{}';
  if t is null then return; end if;
  for i in 0..9 loop
    e := t + public.duel_lim(d.q -> i ->> 't');
    aa := public.duel_ans(d.a_ans, i); bb := public.duel_ans(d.b_ans, i);
    if aa is not null and bb is not null then
      e := least(e, greatest((aa ->> 'at')::timestamptz, (bb ->> 'at')::timestamptz));
    end if;
    starts := starts || t; ends := ends || e;
    t := e + public.duel_gap();
  end loop;
end $$;

-- Zakończenie: po ostatnim pytaniu albo po poddaniu się
create or replace function public.duel_fin(d public.duels) returns public.duels
language plpgsql set search_path = '' as $$
declare tl record; sa int := 0; sb int := 0; ma bigint := 0; mb bigint := 0; aa jsonb; bb jsonb; lim bigint; w uuid;
begin
  if d.status <> 'live' then return d; end if;
  tl := public.duel_tl(d);
  if d.forfeit is null and now() < tl.ends[10] then return d; end if;
  for i in 0..9 loop
    lim := (extract(epoch from public.duel_lim(d.q -> i ->> 't')) * 1000)::bigint;
    aa := public.duel_ans(d.a_ans, i); bb := public.duel_ans(d.b_ans, i);
    if (aa ->> 'ok')::boolean then sa := sa + 1; end if;
    if (bb ->> 'ok')::boolean then sb := sb + 1; end if;
    ma := ma + coalesce((aa ->> 'ms')::bigint, lim);
    mb := mb + coalesce((bb ->> 'ms')::bigint, lim);
  end loop;
  if d.forfeit is not null then w := case when d.forfeit = d.a then d.b else d.a end;
  elsif sa > sb then w := d.a; elsif sb > sa then w := d.b;
  elsif ma < mb then w := d.a; elsif mb < ma then w := d.b;
  else w := null; end if;
  update public.duels set status = 'done', ended_at = now(), a_score = sa, b_score = sb, winner = w
    where id = d.id returning * into d;
  return d;
end $$;

-- Stan pojedynku dla gracza (bez danych przeciwnika poza nickiem, zdjęciem i odpowiedziami)
create or replace function public.duel_json(d public.duels, me uuid) returns jsonb
language plpgsql stable set search_path = '' as $$
declare tl record; opp uuid := case when d.a = me then d.b else d.a end; p record;
begin
  tl := public.duel_tl(d);
  select nick, avatar into p from public.profiles where id = opp;
  return jsonb_build_object(
    'id', d.id, 'kind', d.kind, 'sec', d.sec, 'status', d.status, 'me', case when d.a = me then 'a' else 'b' end,
    'opp', case when opp is null then null else jsonb_build_object('nick', p.nick, 'avatar', p.avatar) end,
    'q', d.q,
    'mine', case when d.a = me then d.a_ans else d.b_ans end,
    'theirs', case when d.a = me then d.b_ans else d.a_ans end,
    'now', (extract(epoch from now()) * 1000)::bigint,
    'created', (extract(epoch from d.created_at) * 1000)::bigint,
    'starts', (select coalesce(jsonb_agg((extract(epoch from x) * 1000)::bigint), '[]') from unnest(tl.starts) x),
    'ends', (select coalesce(jsonb_agg((extract(epoch from x) * 1000)::bigint), '[]') from unnest(tl.ends) x),
    'lim', (select jsonb_agg((extract(epoch from public.duel_lim(d.q -> i ->> 't')) * 1000)::bigint) from generate_series(0, 9) i),
    'gap', (extract(epoch from public.duel_gap()) * 1000)::bigint,
    'score', case when d.status = 'done' then jsonb_build_object(
        'me', case when d.a = me then d.a_score else d.b_score end,
        'opp', case when d.a = me then d.b_score else d.a_score end) else null end,
    'result', case when d.status <> 'done' then null when d.winner is null then 'draw' when d.winner = me then 'win' else 'loss' end,
    'forfeit', case when d.forfeit is null then null when d.forfeit = me then 'me' else 'opp' end,
    'ended', case when d.ended_at is null then null else (extract(epoch from d.ended_at) * 1000)::bigint end,
    'reacts', (select coalesce(jsonb_agg(jsonb_build_object('me', (x ->> 'by') = case when d.a = me then 'a' else 'b' end,
        'r', x ->> 'r', 'at', (x ->> 'at')::bigint) order by (x ->> 'at')::bigint), '[]') from jsonb_array_elements(d.reacts) x)
  );
end $$;

-- Pomocnicze: pobierz pojedynek gracza z blokadą
create or replace function public.duel_get(p_id uuid, me uuid) returns public.duels
language plpgsql set search_path = '' as $$
declare d public.duels;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  select * into d from public.duels where id = p_id for update;
  if not found then raise exception 'duel_not_found'; end if;
  return d;
end $$;

-- Nowe wyzwanie: invite (po nicku), random (losowy przeciwnik), link (dla znajomego)
create or replace function public.duel_create(p_kind text, p_sec text, p_q jsonb, p_nick text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); opp uuid; seen timestamptz; d public.duels;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  if p_kind not in ('invite', 'random', 'link') or p_sec not in ('kosci', 'wiezadla', 'miesnie', 'nerwy', 'narzady') then raise exception 'bad_request'; end if;
  if jsonb_typeof(p_q) is distinct from 'array' or jsonb_array_length(p_q) <> 10
     or exists (select 1 from jsonb_array_elements(p_q) x where jsonb_typeof(x) <> 'object' or coalesce(x ->> 't', '') not in ('c', 'w'))
  then raise exception 'bad_questions'; end if;
  -- jedno czekające wyzwanie naraz
  update public.duels set status = 'cancelled' where a = me and status = 'waiting';
  if p_kind = 'invite' then
    select id, seen_at into opp, seen from public.profiles where lower(nick) = lower(trim(coalesce(p_nick, '')));
    if opp is null then raise exception 'nick_not_found'; end if;
    if opp = me then raise exception 'self_duel'; end if;
    if seen is null or seen < now() - interval '40 seconds' then raise exception 'opponent_offline'; end if;
  elsif p_kind = 'random' then
    select * into d from public.duels
      where kind = 'random' and sec = p_sec and status = 'waiting' and a <> me and a_ping > now() - interval '8 seconds'
        and coalesce(q -> 0 ->> 'l', 'la') = coalesce(p_q -> 0 ->> 'l', 'la')
      order by created_at limit 1 for update skip locked;
    if found then
      update public.duels set b = me, b_ping = now(), status = 'live', started_at = now() + public.duel_cd()
        where id = d.id returning * into d;
      return public.duel_json(d, me);
    end if;
  end if;
  insert into public.duels (kind, sec, a, b, q) values (p_kind, p_sec, me, opp, p_q) returning * into d;
  return public.duel_json(d, me);
end $$;

-- Przyjęcie wyzwania po nicku
create or replace function public.duel_accept(p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); d public.duels;
begin
  d := public.duel_get(p_id, me);
  if d.b is distinct from me or d.kind <> 'invite' then raise exception 'duel_not_found'; end if;
  if d.status <> 'waiting' then raise exception 'not_waiting'; end if;
  if d.a_ping < now() - interval '20 seconds' then
    update public.duels set status = 'expired' where id = d.id;
    raise exception 'opponent_away';
  end if;
  update public.duels set status = 'live', b_ping = now(), started_at = now() + public.duel_cd() where id = d.id returning * into d;
  return public.duel_json(d, me);
end $$;

-- Dołączenie przez link
create or replace function public.duel_join(p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); d public.duels;
begin
  d := public.duel_get(p_id, me);
  if d.kind <> 'link' then raise exception 'duel_not_found'; end if;
  if me in (d.a, d.b) then return public.duel_json(d, me); end if;
  if d.status <> 'waiting' then raise exception '%', case when d.b is not null then 'duel_taken' else 'not_waiting' end; end if;
  if d.a_ping < now() - interval '20 seconds' then
    update public.duels set status = 'expired' where id = d.id;
    raise exception 'opponent_away';
  end if;
  update public.duels set b = me, b_ping = now(), status = 'live', started_at = now() + public.duel_cd() where id = d.id returning * into d;
  return public.duel_json(d, me);
end $$;

create or replace function public.duel_decline(p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); d public.duels;
begin
  d := public.duel_get(p_id, me);
  if d.b is distinct from me then raise exception 'duel_not_found'; end if;
  if d.status = 'waiting' then update public.duels set status = 'declined' where id = d.id returning * into d; end if;
  return public.duel_json(d, me);
end $$;

create or replace function public.duel_cancel(p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); d public.duels;
begin
  d := public.duel_get(p_id, me);
  if d.a <> me then raise exception 'duel_not_found'; end if;
  if d.status = 'waiting' then update public.duels set status = 'cancelled' where id = d.id returning * into d; end if;
  return public.duel_json(d, me);
end $$;

create or replace function public.duel_forfeit(p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); d public.duels;
begin
  d := public.duel_get(p_id, me);
  if me is distinct from d.a and me is distinct from d.b then raise exception 'duel_not_found'; end if;
  if d.status = 'live' then
    update public.duels set forfeit = me where id = d.id returning * into d;
    d := public.duel_fin(d);
  end if;
  return public.duel_json(d, me);
end $$;

-- Stan pojedynku (wywoływany co ok. sekundę): „jestem tu”, wygaszanie porzuconych wyzwań, koniec gry
create or replace function public.duel_state(p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); d public.duels;
begin
  d := public.duel_get(p_id, me);
  if me is distinct from d.a and me is distinct from d.b then raise exception 'duel_not_found'; end if;
  if d.a = me then update public.duels set a_ping = now() where id = d.id returning * into d;
  else update public.duels set b_ping = now() where id = d.id returning * into d; end if;
  if d.status = 'waiting' and d.created_at < now() - (case when d.kind = 'link' then interval '10 minutes' else interval '3 minutes' end) then
    update public.duels set status = 'expired' where id = d.id returning * into d;
  end if;
  d := public.duel_fin(d);
  return public.duel_json(d, me);
end $$;

-- Odpowiedź na pytanie i (ok = czy dobrze, ms = czas odpowiedzi)
create or replace function public.duel_answer(p_id uuid, p_i int, p_ok boolean, p_ms int) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); d public.duels; tl record; lim interval; ans jsonb; mine jsonb;
begin
  d := public.duel_get(p_id, me);
  if me is distinct from d.a and me is distinct from d.b then raise exception 'duel_not_found'; end if;
  if p_i is null or p_i < 0 or p_i > 9 then raise exception 'bad_request'; end if;
  if d.status = 'live' then
    mine := case when d.a = me then d.a_ans else d.b_ans end;
    tl := public.duel_tl(d);
    lim := public.duel_lim(d.q -> p_i ->> 't');
    if public.duel_ans(mine, p_i) is null
       and now() >= tl.starts[p_i + 1] - interval '1 second'
       and now() <= tl.starts[p_i + 1] + lim + interval '2 seconds'
       and now() <= tl.ends[p_i + 1] + interval '2 seconds' then
      ans := jsonb_build_object('i', p_i, 'ok', coalesce(p_ok, false),
        'ms', least(greatest(coalesce(p_ms, 0), 0), (extract(epoch from lim) * 1000)::int), 'at', now());
      if d.a = me then update public.duels set a_ans = a_ans || ans, a_ping = now() where id = d.id returning * into d;
      else update public.duels set b_ans = b_ans || ans, b_ping = now() where id = d.id returning * into d; end if;
    end if;
    d := public.duel_fin(d);
  end if;
  return public.duel_json(d, me);
end $$;

-- Reakcja w pojedynku: e:<kod emotki> albo g:<id GIF-a z GIPHY>; w trakcie i do minuty po końcu
create or replace function public.duel_react(p_id uuid, p_r text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); d public.duels; side text; n int; last bigint; t bigint := (extract(epoch from now()) * 1000)::bigint;
begin
  d := public.duel_get(p_id, me);
  if me is distinct from d.a and me is distinct from d.b then raise exception 'duel_not_found'; end if;
  if p_r is null or p_r !~ '^(e:[0-9a-f]{4,6}|g:[A-Za-z0-9]{5,40})$' then raise exception 'bad_request'; end if;
  if not (d.status = 'live' or (d.status = 'done' and d.ended_at > now() - interval '60 seconds')) then
    return public.duel_json(d, me);
  end if;
  side := case when d.a = me then 'a' else 'b' end;
  n := case when side = 'a' then d.a_rn else d.b_rn end;
  select max((x ->> 'at')::bigint) into last from jsonb_array_elements(d.reacts) x where x ->> 'by' = side;
  if n >= 60 or (last is not null and last > t - 1500) then raise exception 'react_limit'; end if;
  update public.duels set
    reacts = (select coalesce(jsonb_agg(y order by (y ->> 'at')::bigint), '[]')
              from (select y from jsonb_array_elements(d.reacts || jsonb_build_array(jsonb_build_object('by', side, 'r', p_r, 'at', t))) y
                    order by (y ->> 'at')::bigint desc limit 12) z),
    a_rn = a_rn + case when side = 'a' then 1 else 0 end,
    b_rn = b_rn + case when side = 'b' then 1 else 0 end
  where id = d.id returning * into d;
  return public.duel_json(d, me);
end $$;

-- Skrzynka (co kilkanaście sekund): oznacza „jestem w aplikacji”, zwraca wyzwania do mnie i mój trwający pojedynek
create or replace function public.duel_inbox() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); inv jsonb; live uuid; r public.duels;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  update public.profiles set seen_at = now() where id = me;
  -- porzucone: moje czekające wyzwania (już nie czekam) i pojedynki, którym minął czas
  update public.duels set status = 'expired' where a = me and status = 'waiting' and a_ping < now() - interval '20 seconds';
  for r in select * from public.duels where (a = me or b = me) and status = 'live' for update loop
    perform public.duel_fin(r);
  end loop;
  update public.duels set status = 'expired'
    where b = me and kind = 'invite' and status = 'waiting' and (a_ping < now() - interval '20 seconds' or created_at < now() - interval '3 minutes');
  select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'sec', d.sec, 'nick', p.nick, 'avatar', p.avatar) order by d.created_at desc), '[]')
    into inv
    from public.duels d join public.profiles p on p.id = d.a
    where d.b = me and d.kind = 'invite' and d.status = 'waiting';
  select id into live from public.duels where me in (a, b) and status = 'live' order by started_at desc limit 1;
  return jsonb_build_object('invites', inv, 'live', live);
end $$;

-- Kto jest teraz w aplikacji (do wyzwania)
create or replace function public.duel_online() returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('nick', nick, 'avatar', avatar) order by seen_at desc), '[]')
  from (select nick, avatar, seen_at from public.profiles
        where seen_at > now() - interval '40 seconds' and id is distinct from auth.uid()
        order by seen_at desc limit 30) x;
$$;

-- Historia moich pojedynków i bilans
create or replace function public.duel_history() returns jsonb
language sql stable security definer set search_path = '' as $$
  with me as (select auth.uid() as id),
  h as (
    select d.*, case when d.a = me.id then d.b else d.a end as opp_id,
           case when d.winner is null then 'draw' when d.winner = me.id then 'win' else 'loss' end as res
    from public.duels d, me
    where d.status = 'done' and me.id in (d.a, d.b)
  )
  select jsonb_build_object(
    'win', (select count(*) from h where res = 'win'),
    'loss', (select count(*) from h where res = 'loss'),
    'draw', (select count(*) from h where res = 'draw'),
    'items', coalesce((select jsonb_agg(x order by x ->> 'at' desc) from (
      select jsonb_build_object('id', h.id, 'sec', h.sec, 'res', h.res, 'forfeit', h.forfeit is not null,
        'my', case when h.a = (select id from me) then h.a_score else h.b_score end,
        'their', case when h.a = (select id from me) then h.b_score else h.a_score end,
        'nick', p.nick, 'avatar', p.avatar, 'at', h.ended_at) as x
      from h left join public.profiles p on p.id = h.opp_id
      order by h.ended_at desc limit 20) y), '[]'));
$$;

do $$ declare f text; begin
  foreach f in array array['duel_create(text, text, jsonb, text)', 'duel_accept(uuid)', 'duel_join(uuid)', 'duel_decline(uuid)',
    'duel_cancel(uuid)', 'duel_forfeit(uuid)', 'duel_state(uuid)', 'duel_answer(uuid, int, boolean, int)', 'duel_inbox()',
    'duel_online()', 'duel_history()', 'duel_react(uuid, text)'] loop
    execute 'revoke execute on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
  foreach f in array array['duel_tl(public.duels)', 'duel_fin(public.duels)', 'duel_json(public.duels, uuid)', 'duel_get(uuid, uuid)'] loop
    execute 'revoke execute on function public.' || f || ' from public, anon, authenticated';
  end loop;
end $$;

-- =====================================================================
-- „Cała Nomina” na stronie Start (od wersji 1.6.0)
-- Łączne liczby dla wszystkich kont razem — bez nicków i bez wyników pojedynczych osób.
-- Każdy zapis postępów aktualizuje krótkie podsumowanie tej osoby (progress_sum),
-- a strona Start czyta tylko sumy — szybko, nawet przy tysiącach kont.
-- =====================================================================
create table if not exists public.progress_sum (
  user_id uuid primary key references auth.users (id) on delete cascade,
  answers bigint not null default 0,   -- wszystkie odpowiedzi tej osoby (nie maleje po wyczyszczeniu postępów)
  known int not null default 0,        -- opanowane struktury teraz
  days jsonb not null default '{}',    -- odpowiedzi z ostatnich 14 dni, np. {"2026-12-12": 40}
  updated_at timestamptz not null default now()
);
alter table public.progress_sum enable row level security;
-- bez zasad dostępu: tabelę czytają i zapisują tylko funkcje poniżej
revoke all on table public.progress_sum from anon, authenticated;

-- Podsumowanie jednego zapisu postępów (pola „json” i „days” to tekst JSON zapisany przez aplikację)
create or replace function public.progress_sum_of(d jsonb, out answers bigint, out known int, out days jsonb)
language plpgsql stable set search_path = '' as $$
declare it jsonb; dy jsonb; ua bigint := 0; ud bigint := 0; d0 date := (now() at time zone 'Europe/Warsaw')::date;
begin
  known := 0; days := '{}';
  it := (d ->> 'json')::jsonb;
  if jsonb_typeof(it) = 'object' then
    select coalesce(sum(least(greatest(coalesce((e.v ->> 'r')::numeric, 0), 0), 100000)
                      + least(greatest(coalesce((e.v ->> 'w')::numeric, 0), 0), 100000)), 0),
           count(*) filter (where coalesce((e.v ->> 's')::numeric, 0) >= 2)
      into ua, known
      from jsonb_each(it) as e(k, v)
      where jsonb_typeof(e.v) = 'object';
  end if;
  dy := (d ->> 'days')::jsonb;
  if jsonb_typeof(dy) = 'object' then
    select coalesce(sum(least(x.v::bigint, 5000)), 0),
           coalesce(jsonb_object_agg(x.k, least(x.v::bigint, 5000))
             filter (where x.k >= to_char(d0 - 13, 'YYYY-MM-DD') and x.k <= to_char(d0 + 1, 'YYYY-MM-DD') and x.v::bigint > 0), '{}')
      into ud, days
      from jsonb_each_text(dy) as x(k, v)
      where x.v ~ '^[0-9]{1,9}$' and x.k ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$';
  end if;
  answers := least(greatest(ua, ud), 2000000);
  known := least(known, 5000);
end $$;
revoke execute on function public.progress_sum_of(jsonb) from public, anon, authenticated;

create or replace function public.progress_sum_trg() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  begin
    insert into public.progress_sum as ps (user_id, answers, known, days, updated_at)
      select new.user_id, s.answers, s.known, s.days, now() from public.progress_sum_of(new.data) s
      on conflict (user_id) do update set answers = greatest(ps.answers, excluded.answers),
        known = excluded.known, days = excluded.days, updated_at = now();
  exception when others then
    null; -- podsumowanie nigdy nie blokuje zapisu postępów
  end;
  return new;
end $$;
revoke execute on function public.progress_sum_trg() from public, anon, authenticated;
drop trigger if exists progress_sum on public.progress;
create trigger progress_sum after insert or update of data on public.progress
  for each row execute function public.progress_sum_trg();

-- Podsumowania dla postępów zapisanych przed tą zmianą
do $$ declare r record; begin
  for r in select user_id, data from public.progress loop
    begin
      insert into public.progress_sum as ps (user_id, answers, known, days)
        select r.user_id, s.answers, s.known, s.days from public.progress_sum_of(r.data) s
        on conflict (user_id) do update set answers = greatest(ps.answers, excluded.answers),
          known = excluded.known, days = excluded.days, updated_at = now();
    exception when others then null;
    end;
  end loop;
end $$;

-- Sumy dla strony Start
create or replace function public.global_stats() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare d0 date := (now() at time zone 'Europe/Warsaw')::date; k text; n bigint; dd bigint[] := '{}'; ppl bigint;
begin
  for i in reverse 13..0 loop
    k := to_char(d0 - i, 'YYYY-MM-DD');
    select coalesce(sum((s.days ->> k)::bigint), 0) into n from public.progress_sum s where s.days ? k;
    dd := dd || n;
  end loop;
  k := to_char(d0, 'YYYY-MM-DD');
  select count(*) into ppl from public.progress_sum s where s.days ? k;
  return jsonb_build_object(
    'answers', (select coalesce(sum(s.answers), 0) from public.progress_sum s),
    'known', (select coalesce(sum(s.known), 0) from public.progress_sum s),
    'today', dd[14],
    'learners', ppl,
    'accounts', (select count(*) from public.profiles),
    'duels', (select count(*) from public.duels where status = 'done'),
    'days', to_jsonb(dd),
    'day', k,
    'at', now());
end $$;
revoke execute on function public.global_stats() from public;
grant execute on function public.global_stats() to anon, authenticated;

-- =====================================================================
-- Aktualizacja 1.8.0 i 4.0.0: działy „Mięśnie”, „Nerwy i naczynia” oraz „Narządy” w rankingu i pojedynkach.
-- Na istniejącej bazie wystarczy uruchomić cały ten plik jeszcze raz — można to robić wielokrotnie.
-- =====================================================================
do $$
declare c record;
begin
  for c in select conrelid::regclass::text as t, conname from pg_constraint
    where contype = 'c' and conrelid in ('public.stats'::regclass, 'public.duels'::regclass)
      and pg_get_constraintdef(oid) like '%sec%' and pg_get_constraintdef(oid) like '%kosci%'
  loop
    execute format('alter table %s drop constraint %I', c.t, c.conname);
  end loop;
end $$;
alter table public.stats add constraint stats_sec_check check (sec in ('kosci', 'wiezadla', 'miesnie', 'nerwy', 'narzady'));
alter table public.duels add constraint duels_sec_check check (sec in ('kosci', 'wiezadla', 'miesnie', 'nerwy', 'narzady'));
