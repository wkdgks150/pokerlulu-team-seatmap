-- migrate-next.sql 적용 후 실행. 함수 시그니처와 기존 호출 권한은 유지한다.
begin;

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

commit;
