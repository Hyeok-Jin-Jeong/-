-- 2026-11-30 계정별 마지막 접속 시각(운영 현황 「마지막 접속」). bws_admin_stats.sql 보다 먼저 실행한다.
-- 화면이 보이는 동안 2분마다 오는 접속 신호(bws_ping)의 마지막 시각을 날짜·기기 줄마다 남긴다(오차 최대 2분).
-- 이 열을 더하기 전 기록은 비어 있다(null).
alter table public.bws_presence_days add column if not exists last_at timestamptz;

create or replace function public.bws_ping(p_vid uuid, p_device text)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_now timestamp := now() at time zone 'Asia/Seoul';
  v_dev text := case when p_device in ('mobile', 'desktop') then p_device else 'other' end;
begin
  if p_vid is null then return; end if;
  insert into public.bws_presence (vid, last_at, device) values (p_vid, now(), v_dev)
  on conflict (vid) do update set last_at = now(), device = excluded.device;
  insert into public.bws_presence_hours (day, hour, vid) values (v_now::date, extract(hour from v_now)::smallint, p_vid)
  on conflict do nothing;
  insert into public.bws_presence_days (day, vid, user_id, pings, last_at)
  values (v_now::date, p_vid, (select vu.user_id from public.bws_vid_user vu where vu.vid = p_vid), 1, now())
  on conflict (day, vid) do update set pings = public.bws_presence_days.pings + 1, user_id = coalesce(excluded.user_id, public.bws_presence_days.user_id), last_at = now();
  if random() < 0.01 then
    delete from public.bws_presence where last_at < now() - interval '1 day';
    delete from public.bws_presence_hours where day < v_now::date - 35;
    delete from public.bws_presence_days where day < v_now::date - 400;
  end if;
end;
$function$;
