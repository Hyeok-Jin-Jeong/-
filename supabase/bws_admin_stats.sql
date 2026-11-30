-- bws_admin_stats: 운영자 대시보드(admin.html) 집계.
-- 2026-11-30 가입자 현황 고도화: 기존 키는 그대로 두고 아래만 더한다(예전 화면도 그대로 동작).
--   playActive  실제 플레이(접속 신호) 기준 활성 계정 수. 신호 기록은 2026-11-26 부터.
--   funnel      방문 기기 → 2분 이상 플레이한 기기 → 로그인한 기기 (최근 30일, 신호 기록 시작일 이후)
--   cohorts     가입일별 다음 날 / 7일 안 재방문(플레이) 계정 수
-- 2026-11-30 users[].lastSeen: 계정의 마지막 접속 신호 시각(화면이 보이는 동안 2분마다, 오차 최대 2분). bws_last_seen.sql 먼저.
--   users[].playDays  플레이한 날 수
create or replace function public.bws_admin_stats(p_key text)
 returns json
 language plpgsql
 stable security definer
 set search_path to ''
as $function$
declare v_secret text; v json; v_today date := (now() at time zone 'Asia/Seoul')::date; v_track date; v_since date;
begin
  select secret into v_secret from public.bws_server_secret where id = 1;
  if v_secret is null or p_key is null or p_key <> v_secret then raise exception 'bws: admin' using errcode = '42501'; end if;
  select min(day) into v_track from public.bws_presence_days;
  v_since := greatest(v_today - 29, coalesce(v_track, v_today));
  with acc as materialized (
    select u.id, u.created_at, u.last_sign_in_at
    from auth.users u
    where coalesce(u.raw_app_meta_data ->> 'provider', '') = 'google'
      and (select count(*) from auth.identities i where i.user_id = u.id) = 1
  ),
  lives as materialized (
    select s.user_id,
      (l.value ->> 'flow') = 'retired' as retired,
      coalesce(l.value ->> 'difficulty', 'normal') as diff,
      coalesce(l.value -> 'player' ->> 'pos', '?') as pos,
      coalesce(l.value -> 'org' ->> 'league', '?') as league,
      case when jsonb_typeof(l.value -> 'history') = 'array' then jsonb_array_length(l.value -> 'history') else 0 end as seasons
    from public.bws_saves s, jsonb_array_elements(case when jsonb_typeof(s.data -> 'lives') = 'array' then s.data -> 'lives' else '[]'::jsonb end) l
  ),
  life_n as (select user_id, count(*) as lives, count(*) filter (where retired) as retired from lives group by user_id),
  rank_n as (select user_id, count(*) as ranked from public.bws_players group by user_id),
  play_n as (select user_id, sum(pings) * 2 as minutes, coalesce(sum(pings) filter (where day > v_today - 7), 0) * 2 as minutes7, max(day) as last_play_day, max(last_at) as last_seen,
               count(distinct day) filter (where pings > 0) as play_days
             from public.bws_presence_days where user_id is not null group by user_id),
  pd as materialized (select d.user_id, d.day from public.bws_presence_days d join acc a on a.id = d.user_id where d.pings > 0),
  per_user as materialized (
    select a.id, a.created_at, a.last_sign_in_at, p.nickname,
      coalesce(ln.lives, 0) as lives, coalesce(ln.retired, 0) as retired, coalesce(rn.ranked, 0) as ranked,
      s.bytes, s.updated_at as synced_at, pn.minutes, pn.minutes7, pn.last_play_day, pn.play_days, pn.last_seen
    from acc a
    left join public.bws_profiles p on p.user_id = a.id
    left join public.bws_saves s on s.user_id = a.id
    left join life_n ln on ln.user_id = a.id
    left join rank_n rn on rn.user_id = a.id
    left join play_n pn on pn.user_id = a.id
  ),
  vis as materialized (select vid, day, first_seen, device, hits from public.bws_visits where day > v_today - 30),
  ev as materialized (select day, kind, n from public.bws_event_counts where day > v_today - 30)
  select json_build_object(
    'at', now(),
    'live', json_build_object(
      'now5', (select count(*) from public.bws_presence where last_at > now() - interval '5 minutes'),
      'now5Mobile', (select count(*) from public.bws_presence where last_at > now() - interval '5 minutes' and device = 'mobile'),
      'now5Desktop', (select count(*) from public.bws_presence where last_at > now() - interval '5 minutes' and device = 'desktop'),
      'today', (select count(distinct vid) from public.bws_presence_hours where day = v_today),
      'hours', (select json_agg(coalesce(h.n, 0) order by g.hr) from generate_series(0, 23) g(hr)
                left join (select hour, count(*) n from public.bws_presence_hours where day = v_today group by hour) h on h.hour = g.hr)),
    'visits', json_build_object(
      'today', (select count(*) from vis where day = v_today),
      'newToday', (select count(*) from vis where day = v_today and first_seen),
      'd7', (select count(distinct vid) from vis where day > v_today - 7),
      'prev7', (select count(distinct vid) from vis where day > v_today - 14 and day <= v_today - 7),
      'd30', (select count(distinct vid) from vis),
      'all', (select count(distinct vid) from public.bws_visits),
      'hits7', coalesce((select sum(hits) from vis where day > v_today - 7), 0),
      'mobile30', (select count(distinct vid) from vis where device = 'mobile'),
      'desktop30', (select count(distinct vid) from vis where device = 'desktop'),
      'creates', coalesce((select sum(n) from public.bws_event_counts where kind = 'create'), 0),
      'retires', coalesce((select sum(n) from public.bws_event_counts where kind = 'retire'), 0)),
    'accounts', json_build_object(
      'total', (select count(*) from acc),
      'nickname', (select count(*) from per_user where nickname is not null),
      'active1', (select count(*) from acc where last_sign_in_at > now() - interval '1 day'),
      'active7', (select count(*) from acc where last_sign_in_at > now() - interval '7 days'),
      'active30', (select count(*) from acc where last_sign_in_at > now() - interval '30 days'),
      'today', (select count(*) from acc where created_at >= date_trunc('day', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul')),
    'playActive', json_build_object(
      'today', (select count(distinct user_id) from pd where day = v_today),
      'd7', (select count(distinct user_id) from pd where day > v_today - 7),
      'd30', (select count(distinct user_id) from pd where day > v_today - 30),
      'since', v_track),
    'funnel', json_build_object(
      'since', v_since,
      'visitors', (select count(distinct vid) from public.bws_visits where day >= v_since),
      'played', (select count(distinct vid) from public.bws_presence_days where day >= v_since and pings > 0),
      'login', (select count(distinct vid) from public.bws_presence_days where day >= v_since and pings > 0 and user_id is not null)),
    'cohorts', coalesce((
      select json_agg(json_build_object('day', c.sday, 'n', c.n, 'd1', c.d1, 'w1', c.w1) order by c.sday)
      from (
        select a.sday, count(*) as n,
          count(*) filter (where exists (select 1 from pd where pd.user_id = a.id and pd.day = a.sday + 1)) as d1,
          count(*) filter (where exists (select 1 from pd where pd.user_id = a.id and pd.day between a.sday + 1 and a.sday + 7)) as w1
        from (select id, (created_at at time zone 'Asia/Seoul')::date as sday from acc) a
        where a.sday > v_today - 30
        group by a.sday
      ) c), '[]'::json),
    'signupsByDay', coalesce((
      select json_agg(json_build_object('day', d.day, 'signups', d.n, 'active', d.a, 'visitors', d.vis, 'newVisitors', d.nv, 'creates', d.cr, 'retires', d.rt) order by d.day)
      from (
        select g.day::date as day,
          (select count(*) from acc where (created_at at time zone 'Asia/Seoul')::date = g.day::date) as n,
          (select count(*) from acc where (last_sign_in_at at time zone 'Asia/Seoul')::date = g.day::date) as a,
          (select count(*) from vis v where v.day = g.day::date) as vis,
          (select count(*) from vis v where v.day = g.day::date and v.first_seen) as nv,
          coalesce((select sum(n) from ev e where e.day = g.day::date and e.kind = 'create'), 0) as cr,
          coalesce((select sum(n) from ev e where e.day = g.day::date and e.kind = 'retire'), 0) as rt
        from generate_series(v_today - 29, v_today, interval '1 day') g(day)
      ) d), '[]'::json),
    'saves', json_build_object(
      'accounts', (select count(*) from public.bws_saves),
      'bytes', coalesce((select sum(bytes) from public.bws_saves), 0),
      'lives', (select count(*) from lives),
      'retired', (select count(*) from lives where retired),
      'playing', (select count(*) from lives where not retired),
      'seasons', coalesce((select sum(seasons) from lives), 0),
      'synced24h', (select count(*) from public.bws_saves where updated_at > now() - interval '1 day')),
    'byDifficulty', coalesce((select json_object_agg(k, n) from (select diff k, count(*) n from lives group by 1) t), '{}'::json),
    'byPos', coalesce((select json_object_agg(k, n) from (select pos k, count(*) n from lives group by 1) t), '{}'::json),
    'byLeague', coalesce((select json_object_agg(k, n) from (select league k, count(*) n from lives where not retired group by 1) t), '{}'::json),
    'ranking', json_build_object(
      'players', (select count(*) from public.bws_players),
      'byDifficulty', coalesce((select json_object_agg(difficulty, n) from (select difficulty, count(*) n from public.bws_players group by 1) t), '{}'::json),
      'byGrade', coalesce((select json_object_agg(k, n) from (select coalesce(grade, '?') k, count(*) n from public.bws_players group by 1) t), '{}'::json),
      'top', coalesce((
        select json_object_agg(t.difficulty, json_build_object('name', t.name, 'nickname', t.nickname, 'score', t.score, 'grade', t.grade, 'posText', t.pos_text))
        from (select distinct on (b.difficulty) b.difficulty, b.name, pr.nickname, b.score, b.grade, b.pos_text
              from public.bws_players b left join public.bws_profiles pr on pr.user_id = b.user_id order by b.difficulty, b.score desc) t), '{}'::json),
      'claims', (select count(*) from public.bws_life_claims),
      'recent', coalesce((
        select json_agg(json_build_object('name', p.name, 'nickname', pr.nickname, 'difficulty', p.difficulty, 'score', p.score, 'grade', p.grade, 'war', p.war, 'posText', p.pos_text, 'at', p.verified_at) order by p.verified_at desc)
        from (select * from public.bws_players order by verified_at desc limit 15) p left join public.bws_profiles pr on pr.user_id = p.user_id), '[]'::json)),
    'users', coalesce((
      select json_agg(json_build_object('nickname', u.nickname, 'createdAt', u.created_at, 'lastSignIn', u.last_sign_in_at, 'lastSeen', u.last_seen, 'lives', u.lives, 'retired', u.retired, 'ranked', u.ranked, 'bytes', u.bytes, 'syncedAt', u.synced_at, 'minutes', coalesce(u.minutes, 0), 'minutes7', coalesce(u.minutes7, 0), 'lastPlayDay', u.last_play_day, 'playDays', coalesce(u.play_days, 0)) order by u.last_sign_in_at desc nulls last)
      from (select * from per_user order by last_sign_in_at desc nulls last limit 200) u), '[]'::json)
  ) into v;
  return v;
end;
$function$;
