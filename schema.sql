-- Poker bank: run once in Supabase > SQL Editor.
-- Money is integer cents.
-- The banker signs in and owns every row. Players never sign in: they hold a
-- game link and can only call the three functions at the bottom.

create table players (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name text not null check (length(trim(name)) between 1 and 40),
  created_at timestamptz not null default now(),
  unique (id, owner)
);

create table games (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  join_code uuid not null unique default gen_random_uuid(),
  started_at timestamptz not null default now(),
  ended_at timestamptz,
  unique (id, owner)
);
-- Only one game can be running at a time.
create unique index one_live_game on games (owner) where ended_at is null;

create table transactions (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  game_id uuid not null,
  player_id uuid not null,
  type text not null check (type in ('buyin', 'cashout')),
  amount_cents integer not null check (amount_cents >= 0),
  by_player boolean not null default false,
  created_at timestamptz not null default now(),
  check (type = 'cashout' or amount_cents > 0),
  foreign key (game_id, owner) references games (id, owner) on delete cascade,
  foreign key (player_id, owner) references players (id, owner)
);
create index on transactions (game_id);
create index on transactions (player_id);
-- One payout per player per game.
create unique index one_cashout on transactions (game_id, player_id) where type = 'cashout';

-- Which phone has claimed which name in a game.
create table seats (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references auth.users(id) on delete cascade,
  game_id uuid not null,
  player_id uuid not null,
  device uuid not null,
  unique (game_id, player_id),
  unique (game_id, device),
  foreign key (game_id, owner) references games (id, owner) on delete cascade,
  foreign key (player_id, owner) references players (id, owner)
);

create table settings (
  owner uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  buyin_cents integer not null default 2000 check (buyin_cents > 0),
  small_blind_cents integer not null default 25 check (small_blind_cents > 0),
  big_blind_cents integer not null default 50 check (big_blind_cents > 0),
  chips jsonb not null default '[]'
);

-- Row level security: the banker reaches only their own rows; players reach none.
alter table players enable row level security;
alter table games enable row level security;
alter table transactions enable row level security;
alter table seats enable row level security;
alter table settings enable row level security;

create policy own_rows on players for all to authenticated
  using (owner = (select auth.uid())) with check (owner = (select auth.uid()));
create policy own_rows on games for all to authenticated
  using (owner = (select auth.uid())) with check (owner = (select auth.uid()));
create policy own_rows on transactions for all to authenticated
  using (owner = (select auth.uid())) with check (owner = (select auth.uid()));
create policy own_rows on seats for all to authenticated
  using (owner = (select auth.uid())) with check (owner = (select auth.uid()));
create policy own_rows on settings for all to authenticated
  using (owner = (select auth.uid())) with check (owner = (select auth.uid()));

revoke all on players, games, transactions, seats, settings from anon;
grant select, insert, update, delete on players, games, transactions, seats, settings to authenticated;

-- All-time P&L over finished games, handy in the Supabase dashboard.
create view player_pnl with (security_invoker = true) as
select p.owner, p.id as player_id, p.name,
  count(distinct g.id) as games,
  sum(case t.type when 'cashout' then t.amount_cents else -t.amount_cents end) / 100.0 as net_dollars
from players p
join transactions t on t.player_id = p.id
join games g on g.id = t.game_id and g.ended_at is not null
group by p.owner, p.id, p.name;
revoke all on player_pnl from anon;
grant select on player_pnl to authenticated;

-- ---------- What a player with the game link can do ----------

-- See this one game.
create function game_view(p_code uuid, p_device uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'live', g.ended_at is null,
    'started_at', g.started_at,
    'chips', (select s.chips from public.settings s where s.owner = g.owner), -- null = app defaults
    'players', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', x.id, 'name', x.name, 'buyin', x.buyin, 'cashout', x.cashout,
        'claimed', st.id is not null, 'mine', coalesce(st.device = p_device, false)) order by x.name)
      from (
        select p.id, p.name,
          coalesce(sum(t.amount_cents) filter (where t.type = 'buyin'), 0) as buyin,
          sum(t.amount_cents) filter (where t.type = 'cashout') as cashout
        from public.transactions t join public.players p on p.id = t.player_id
        where t.game_id = g.id group by p.id, p.name
      ) x left join public.seats st on st.game_id = g.id and st.player_id = x.id
    ), '[]'::jsonb))
  from public.games g where g.join_code = p_code
$$;

-- Claim a name nobody else has claimed.
create function claim_seat(p_code uuid, p_device uuid, p_player uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare g public.games;
begin
  select * into g from public.games where join_code = p_code and ended_at is null for share;
  if not found then raise exception 'This game is over'; end if;
  if not exists (select 1 from public.transactions where game_id = g.id and player_id = p_player) then
    raise exception 'That player is not in this game';
  end if;
  if exists (select 1 from public.seats where game_id = g.id and player_id = p_player and device <> p_device) then
    raise exception 'That name is already claimed. Ask the banker to release it';
  end if;
  delete from public.seats where game_id = g.id and device = p_device;
  insert into public.seats (owner, game_id, player_id, device) values (g.owner, g.id, p_player, p_device);
end $$;

-- Enter or change your own payout while the game is running.
create function submit_payout(p_code uuid, p_device uuid, p_cents integer) returns void
language plpgsql security definer set search_path = '' as $$
declare g public.games; me uuid; pot bigint;
begin
  select * into g from public.games where join_code = p_code and ended_at is null for share;
  if not found then raise exception 'This game is over'; end if;
  select player_id into me from public.seats where game_id = g.id and device = p_device;
  if me is null then raise exception 'Pick your name first'; end if;
  select sum(amount_cents) into pot from public.transactions where game_id = g.id and type = 'buyin';
  if p_cents is null or p_cents < 0 or p_cents > coalesce(pot, 0) then
    raise exception 'Payout must be between $0 and the total bought in';
  end if;
  insert into public.transactions (owner, game_id, player_id, type, amount_cents, by_player)
  values (g.owner, g.id, me, 'cashout', p_cents, true)
  on conflict (game_id, player_id) where type = 'cashout'
  do update set amount_cents = excluded.amount_cents, by_player = true;
end $$;

revoke execute on function game_view(uuid, uuid), claim_seat(uuid, uuid, uuid), submit_payout(uuid, uuid, integer) from public;
grant execute on function game_view(uuid, uuid), claim_seat(uuid, uuid, uuid), submit_payout(uuid, uuid, integer) to anon, authenticated;
