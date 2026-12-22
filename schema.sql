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
declare ts timestamptz;
begin
  if not public.team_seatmap_check(p_key) then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_game_id is null or p_game_id !~ '^[A-Za-z0-9_]{8,64}$' then raise exception 'bad game id'; end if;
  if octet_length(coalesce(p_seats,'{}'::jsonb)::text) > 300000 or octet_length(coalesce(p_onsite,'{}'::jsonb)::text) > 100000 or octet_length(coalesce(p_config,'{}'::jsonb)::text) > 2000 then raise exception 'too large'; end if;
  -- 서로 다른 대회를 동시에 진행으로 지정해도 한 대회만 남긴다.
  if coalesce(p_is_current,false) then
    perform pg_advisory_xact_lock(hashtextextended('team_seatmap|current', 0));
  end if;
  ts := clock_timestamp();
  if coalesce(p_is_current,false) then update public.team_seatmap set is_current = false, updated_at = greatest(ts, updated_at + interval '1 microsecond') where game_id <> p_game_id and is_current; end if;
  insert into public.team_seatmap(game_id,label,is_current,config,seats,onsite,updated_at)
  values (p_game_id, left(coalesce(p_label,''),80), coalesce(p_is_current,false), coalesce(p_config,'{}'::jsonb), coalesce(p_seats,'{}'::jsonb), coalesce(p_onsite,'{}'::jsonb), ts)
  on conflict (game_id) do update set label = excluded.label, is_current = excluded.is_current, config = excluded.config, seats = excluded.seats, onsite = excluded.onsite, updated_at = ts;
  return ts;
end $$;

create or replace function public.team_seatmap_delete(p_key text, p_game_id text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.team_seatmap_check(p_key) then raise exception 'forbidden' using errcode = '42501'; end if;
  -- 같은 대회를 다시 등록해도 예전 체크가 되살아나지 않도록 현재 체크도 지운다. 변경 이력(log)은 남긴다.
  if to_regclass('public.team_seatmap_headcount') is not null then
    delete from public.team_seatmap_headcount where game_id = p_game_id;
  end if;
  delete from public.team_seatmap where game_id = p_game_id;
end $$;
grant select on public.team_seatmap to anon, authenticated;
grant execute on function public.team_seatmap_check(text), public.team_seatmap_save(text,text,text,boolean,jsonb,jsonb,jsonb), public.team_seatmap_delete(text,text) to anon, authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- 2026-12-16 추가: 여러 스태프 동시 접속
--   1) 인원 체크(인원확인 · 인원미달 · 경고 · 관리자 확정)를 서버에 저장해 스태프끼리 공유
--   2) 세팅 화면을 여럿이 열어도 서로 덮어쓰지 않도록 저장 시 최신 여부 확인
-- 표에는 읽기 정책을 두지 않는다. 스태프 코드나 관리자 키를 가진 사람만 함수로 읽고 쓴다.
create table if not exists public.team_seatmap_staff (
  id int primary key default 1 check (id = 1),
  code_hash text not null,
  updated_at timestamptz not null default now()
);
create table if not exists public.team_seatmap_headcount (
  game_id text not null,
  round int not null check (round in (1, 2)),
  team_key text not null,
  status text not null default '',
  reg int,
  seen int,
  seen2 int,
  note text not null default '',
  by_name text not null default '',
  by_role text not null default '',
  updated_at timestamptz not null default now(),
  primary key (game_id, round, team_key)
);
-- 2026-12-21 추가: 인원확인 · 인원미달 · 경고를 처음 상태에서 바로 올리고, 인원미달 · 경고는 관리자가 확정한다.
--   raised_at = 처음 올린 시각(by_name 이 올린 시각), conf_name · conf_at = 확정한 관리자와 시각
alter table public.team_seatmap_headcount add column if not exists raised_at timestamptz;
alter table public.team_seatmap_headcount add column if not exists conf_name text;
alter table public.team_seatmap_headcount add column if not exists conf_at timestamptz;
alter table public.team_seatmap_headcount drop constraint if exists team_seatmap_headcount_status_check;
alter table public.team_seatmap_headcount add constraint team_seatmap_headcount_status_check check (status in ('', 'ok', 'warn', 'clear', 'abuse', 'warn_confirmed', 'abuse_confirmed'));
create table if not exists public.team_seatmap_headcount_log (
  id bigint generated always as identity primary key,
  game_id text not null,
  round int not null,
  team_key text not null,
  prev_status text not null,
  status text not null,
  reg int,
  seen int,
  seen2 int,
  note text not null default '',
  by_name text not null,
  by_role text not null,
  at timestamptz not null default now()
);
create index if not exists team_seatmap_headcount_log_team on public.team_seatmap_headcount_log (game_id, round, team_key, id);
alter table public.team_seatmap_staff enable row level security;
alter table public.team_seatmap_headcount enable row level security;
alter table public.team_seatmap_headcount_log enable row level security;

-- 코드가 관리자 키면 'admin', 스태프 코드면 'staff', 아니면 null
create or replace function public.team_seatmap_role(p_code text) returns text
language sql stable security definer set search_path = public as $$
  select case
    when coalesce(p_code, '') = '' then null
    when public.team_seatmap_check(p_code) then 'admin'
    when exists (select 1 from public.team_seatmap_staff where code_hash = encode(sha256(convert_to(p_code, 'utf8')), 'hex')) then 'staff'
    else null end;
$$;

create or replace function public.team_seatmap_set_staff_code(p_key text, p_code text) returns void
language plpgsql security definer set search_path = public as $$
declare v text := trim(coalesce(p_code, ''));
begin
  if not public.team_seatmap_check(p_key) then raise exception 'forbidden' using errcode = '42501'; end if;
  if length(v) < 4 or length(v) > 64 then raise exception '스태프 코드는 4~64자로 정해 주세요.'; end if;
  if public.team_seatmap_check(v) then raise exception '스태프 코드는 관리자 키와 달라야 합니다.'; end if;
  insert into public.team_seatmap_staff(id, code_hash, updated_at) values (1, encode(sha256(convert_to(v, 'utf8')), 'hex'), now())
  on conflict (id) do update set code_hash = excluded.code_hash, updated_at = now();
end $$;

create or replace function public.team_seatmap_headcount_list(p_code text, p_game_id text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if public.team_seatmap_role(p_code) is null then raise exception 'forbidden' using errcode = '42501'; end if;
  return jsonb_build_object('rows', coalesce((
    select jsonb_agg(to_jsonb(h) order by h.round, h.team_key) from public.team_seatmap_headcount h where h.game_id = p_game_id), '[]'::jsonb));
end $$;

-- 2026-12-21 후속 수정. p_expect 는 화면에서 본 '상태|updated_at' (기존 화면은 상태만).
-- 그 사이 다른 사람이 바꿨으면 저장하지 않고 conflict 로 최신 값을 돌려준다.
create or replace function public.team_seatmap_headcount_set(
  p_code text, p_game_id text, p_round int, p_team_key text, p_status text, p_expect text,
  p_name text, p_reg int, p_seen int, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_role text := public.team_seatmap_role(p_code);
  v_name text := left(trim(coalesce(p_name, '')), 20);
  v_to text := coalesce(p_status, '');
  v_from text;
  v_ok boolean;
  v_conf boolean;
  v_now timestamptz;
  cur public.team_seatmap_headcount%rowtype;
begin
  if v_role is null then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_game_id is null or p_game_id !~ '^[A-Za-z0-9_]{8,64}$' then raise exception 'bad game id'; end if;
  if p_round is null or p_round not in (1, 2) then raise exception 'bad round'; end if;
  if p_team_key is null or length(p_team_key) < 1 or length(p_team_key) > 80 then raise exception 'bad team key'; end if;
  if v_to not in ('', 'ok', 'warn', 'abuse', 'warn_confirmed', 'abuse_confirmed') then raise exception 'bad status'; end if;
  if v_name = '' then raise exception '이름을 넣어 주세요.'; end if;
  if p_reg is not null and (p_reg < 0 or p_reg > 99) then raise exception 'bad reg'; end if;
  if p_seen is not null and (p_seen < 0 or p_seen > 99) then raise exception 'bad seen'; end if;
  if not exists (select 1 from public.team_seatmap where game_id = p_game_id) then raise exception '등록되지 않은 대회입니다.'; end if;

  -- 같은 팀·같은 차수에 대한 요청은 한 번에 하나씩만 처리한다
  perform pg_advisory_xact_lock(hashtextextended(p_game_id || '|' || p_round::text || '|' || p_team_key, 0));
  select * into cur from public.team_seatmap_headcount where game_id = p_game_id and round = p_round and team_key = p_team_key;
  v_from := coalesce(cur.status, '');

  -- 해소 후 같은 상태로 다시 올라온 경우에도 예전 화면에서 확정하거나 해소할 수 없다.
  if v_from <> split_part(coalesce(p_expect, ''), '|', 1)
     or (strpos(p_expect, '|') > 0 and cur.updated_at is distinct from nullif(split_part(p_expect, '|', 2), '')::timestamptz) then
    return jsonb_build_object('ok', false, 'conflict', true, 'row', case when cur.game_id is null then null else to_jsonb(cur) end);
  end if;
  if v_from = v_to then
    return jsonb_build_object('ok', true, 'changed', false, 'row', case when cur.game_id is null then null else to_jsonb(cur) end);
  end if;

  -- 인원확인(ok) · 인원미달(warn) · 경고(abuse)는 처음 상태에서 바로 올린다. 확정(_confirmed)은 관리자만.
  v_ok := case v_from
    when '' then v_to in ('ok', 'warn', 'abuse')
    when 'ok' then v_to = ''
    when 'warn' then v_to in ('', 'warn_confirmed')
    when 'clear' then v_to = '' -- 기존 기록만 원상 복구
    when 'abuse' then v_to in ('', 'abuse_confirmed')
    when 'warn_confirmed' then v_to = 'warn'
    when 'abuse_confirmed' then v_to = 'abuse'
    else false end;
  if not v_ok then raise exception '지금 상태에서는 그렇게 바꿀 수 없습니다.'; end if;
  v_conf := v_to in ('warn_confirmed', 'abuse_confirmed');
  if (v_conf or v_from in ('warn_confirmed', 'abuse_confirmed')) and v_role <> 'admin' then
    raise exception '확정은 관리자 키로만 바꿀 수 있습니다.' using errcode = '42501';
  end if;

  v_now := greatest(clock_timestamp(), cur.updated_at + interval '1 microsecond');
  insert into public.team_seatmap_headcount as h (game_id, round, team_key, status, reg, seen, seen2, note, by_name, by_role, raised_at, conf_name, conf_at, updated_at)
  values (p_game_id, p_round, p_team_key, v_to,
          p_reg,
          case when v_to in ('warn', 'abuse', 'warn_confirmed', 'abuse_confirmed') then p_seen end,
          null,
          left(coalesce(p_note, ''), 200), v_name, v_role, v_now,
          case when v_conf then v_name end, case when v_conf then v_now end, v_now)
  on conflict (game_id, round, team_key) do update set
    status = excluded.status,
    reg = case when v_to = '' then null when v_from = '' then p_reg else h.reg end,
    seen = case when v_to = '' then null when v_from = '' then excluded.seen else h.seen end,
    seen2 = case when v_to = '' or v_from = '' then null else h.seen2 end,
    note = case when v_to = '' then '' when v_from = '' then excluded.note else h.note end,
    -- 확정하거나 확정을 취소할 때는 처음 올린 사람을 그대로 둔다
    by_name = case when v_from in ('warn', 'abuse') and v_conf then h.by_name when v_from in ('warn_confirmed', 'abuse_confirmed') then h.by_name else excluded.by_name end,
    by_role = case when v_from in ('warn', 'abuse') and v_conf then h.by_role when v_from in ('warn_confirmed', 'abuse_confirmed') then h.by_role else excluded.by_role end,
    raised_at = case when v_from in ('warn', 'abuse') and v_conf then coalesce(h.raised_at, h.updated_at) when v_from in ('warn_confirmed', 'abuse_confirmed') then h.raised_at else excluded.raised_at end,
    conf_name = case when v_conf then v_name else null end,
    conf_at = case when v_conf then v_now else null end,
    updated_at = excluded.updated_at
  returning * into cur;

  insert into public.team_seatmap_headcount_log (game_id, round, team_key, prev_status, status, reg, seen, seen2, note, by_name, by_role, at)
  values (p_game_id, p_round, p_team_key, v_from, v_to, cur.reg, cur.seen, cur.seen2, cur.note, v_name, v_role, cur.updated_at);

  return jsonb_build_object('ok', true, 'changed', true, 'row', to_jsonb(cur));
end $$;

create or replace function public.team_seatmap_headcount_log(p_code text, p_game_id text, p_round int, p_team_key text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if public.team_seatmap_role(p_code) is null then raise exception 'forbidden' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(to_jsonb(x) order by x.id) from (
      select l.id, l.prev_status, l.status, l.reg, l.seen, l.seen2, l.note, l.by_name, l.by_role, l.at
      from public.team_seatmap_headcount_log l
      where l.game_id = p_game_id and l.round = p_round and l.team_key = p_team_key
      order by l.id desc limit 40) x), '[]'::jsonb);
end $$;

-- 세팅 저장 (동시 편집 보호). p_expect 는 화면이 마지막으로 받은 updated_at 이다.
-- 서버 값이 그것과 다르면 저장하지 않고 conflict 로 최신 행을 돌려준다.
create or replace function public.team_seatmap_save2(
  p_key text, p_game_id text, p_label text, p_is_current boolean, p_config jsonb, p_seats jsonb, p_onsite jsonb, p_expect timestamptz)
returns jsonb language plpgsql security definer set search_path = public as $$
declare ts timestamptz; cur public.team_seatmap%rowtype;
begin
  if not public.team_seatmap_check(p_key) then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_game_id is null or p_game_id !~ '^[A-Za-z0-9_]{8,64}$' then raise exception 'bad game id'; end if;
  if octet_length(coalesce(p_seats,'{}'::jsonb)::text) > 300000 or octet_length(coalesce(p_onsite,'{}'::jsonb)::text) > 100000 or octet_length(coalesce(p_config,'{}'::jsonb)::text) > 2000 then raise exception 'too large'; end if;
  -- 서로 다른 대회를 동시에 진행으로 지정해도 한 대회만 남긴다.
  if coalesce(p_is_current,false) then
    perform pg_advisory_xact_lock(hashtextextended('team_seatmap|current', 0));
  end if;
  perform pg_advisory_xact_lock(hashtextextended('team_seatmap|' || p_game_id, 0));
  select * into cur from public.team_seatmap where game_id = p_game_id for update;
  if found and (p_expect is null or cur.updated_at <> p_expect) then
    return jsonb_build_object('ok', false, 'conflict', true, 'row', to_jsonb(cur));
  end if;
  if not found and p_expect is not null then
    return jsonb_build_object('ok', false, 'conflict', true, 'row', null);
  end if;
  ts := greatest(clock_timestamp(), cur.updated_at + interval '1 microsecond');
  if coalesce(p_is_current,false) then update public.team_seatmap set is_current = false, updated_at = greatest(ts, updated_at + interval '1 microsecond') where game_id <> p_game_id and is_current; end if;
  insert into public.team_seatmap(game_id,label,is_current,config,seats,onsite,updated_at)
  values (p_game_id, left(coalesce(p_label,''),80), coalesce(p_is_current,false), coalesce(p_config,'{}'::jsonb), coalesce(p_seats,'{}'::jsonb), coalesce(p_onsite,'{}'::jsonb), ts)
  on conflict (game_id) do update set label = excluded.label, is_current = excluded.is_current, config = excluded.config, seats = excluded.seats, onsite = excluded.onsite, updated_at = ts;
  return jsonb_build_object('ok', true, 'updated_at', ts);
end $$;

revoke all on public.team_seatmap_staff, public.team_seatmap_headcount, public.team_seatmap_headcount_log from anon, authenticated;
grant execute on function
  public.team_seatmap_role(text),
  public.team_seatmap_set_staff_code(text, text),
  public.team_seatmap_headcount_list(text, text),
  public.team_seatmap_headcount_set(text, text, int, text, text, text, text, int, int, text),
  public.team_seatmap_headcount_log(text, text, int, text),
  public.team_seatmap_save2(text, text, text, boolean, jsonb, jsonb, jsonb, timestamptz)
  to anon, authenticated;
