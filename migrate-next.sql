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
