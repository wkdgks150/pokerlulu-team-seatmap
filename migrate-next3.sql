-- 대회 삭제 시 그 대회의 현재 인원 체크도 함께 지운다(변경 이력은 유지).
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
