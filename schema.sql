-- 팀전 자리 맵: 배치 데이터 저장 (project-dashboard Supabase 프로젝트에 추가)
create table if not exists public.team_seatmap (
  game_id text primary key,
  label text not null default '',
  is_current boolean not null default false,
  config jsonb not null default '{}'::jsonb,
  seats jsonb not null default '{}'::jsonb,
  onsite jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
create table if not exists public.team_seatmap_admin (
  id int primary key default 1 check (id = 1),
  key_hash text not null
);
alter table public.team_seatmap enable row level security;
alter table public.team_seatmap_admin enable row level security;
drop policy if exists team_seatmap_read on public.team_seatmap;
create policy team_seatmap_read on public.team_seatmap for select to anon, authenticated using (true);

create or replace function public.team_seatmap_check(p_key text) returns boolean
language sql security definer set search_path = public as $$
  select exists (select 1 from public.team_seatmap_admin where key_hash = encode(sha256(convert_to(coalesce(p_key,''), 'utf8')), 'hex'));
$$;

create or replace function public.team_seatmap_save(p_key text, p_game_id text, p_label text, p_is_current boolean, p_config jsonb, p_seats jsonb, p_onsite jsonb)
returns timestamptz language plpgsql security definer set search_path = public as $$
declare ts timestamptz := now();
begin
  if not public.team_seatmap_check(p_key) then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_game_id is null or p_game_id !~ '^[A-Za-z0-9_]{8,64}$' then raise exception 'bad game id'; end if;
  if octet_length(coalesce(p_seats,'{}'::jsonb)::text) > 300000 or octet_length(coalesce(p_onsite,'{}'::jsonb)::text) > 100000 or octet_length(coalesce(p_config,'{}'::jsonb)::text) > 2000 then raise exception 'too large'; end if;
  if coalesce(p_is_current,false) then update public.team_seatmap set is_current = false where game_id <> p_game_id and is_current; end if;
  insert into public.team_seatmap(game_id,label,is_current,config,seats,onsite,updated_at)
  values (p_game_id, left(coalesce(p_label,''),80), coalesce(p_is_current,false), coalesce(p_config,'{}'::jsonb), coalesce(p_seats,'{}'::jsonb), coalesce(p_onsite,'{}'::jsonb), ts)
  on conflict (game_id) do update set label = excluded.label, is_current = excluded.is_current, config = excluded.config, seats = excluded.seats, onsite = excluded.onsite, updated_at = ts;
  return ts;
end $$;

create or replace function public.team_seatmap_delete(p_key text, p_game_id text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.team_seatmap_check(p_key) then raise exception 'forbidden' using errcode = '42501'; end if;
  delete from public.team_seatmap where game_id = p_game_id;
end $$;
grant select on public.team_seatmap to anon, authenticated;
grant execute on function public.team_seatmap_check(text), public.team_seatmap_save(text,text,text,boolean,jsonb,jsonb,jsonb), public.team_seatmap_delete(text,text) to anon, authenticated;
