-- =====================================================================
-- TEST for not_marked_and_auto_sessions.sql   (NOTHING IS KEPT)
-- Runs inside BEGIN ... ROLLBACK. The DO block also ENDS WITH AN ERROR
-- ON PURPOSE: the error message is the report (PASS / FAIL per step).
-- Temporary courses ZZ-TEST (auto card), ZZ-TEST2 (normal class),
-- ZZ-TEST3 (class already held today). Teacher ashfaq, other teacher
-- riaz, admin, student1 / student2.
-- Run between 02:30 and 23:00 Pakistan time.
-- =====================================================================
begin;

create function pg_temp.act_as(p_user uuid) returns void
language plpgsql as $$
begin
  perform set_config('role', session_user::text, true);
  perform set_config('request.jwt.claim.sub', p_user::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
end $$;

create function pg_temp.act_as_db() returns void
language plpgsql as $$
begin
  perform set_config('role', session_user::text, true);
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claims', '', true);
end $$;

create function pg_temp.chk(p_step text, p_ok boolean, p_got text)
returns text language sql as $$
  select E'\n' || case when coalesce(p_ok, false) then 'PASS  ' else 'FAIL  ' end
         || p_step || '   [' || coalesce(p_got, 'null') || ']';
$$;

do $$
declare
  s1 uuid; s2 uuid; t_a uuid; t_r uuid; adm uuid;
  c uuid; c2 uuid; c3 uuid;
  pk_now   timestamp := now() at time zone 'Asia/Karachi';
  pk_today date      := (now() at time zone 'Asia/Karachi')::date;
  dow      smallint  := extract(isodow from now() at time zone 'Asia/Karachi')::smallint;
  -- ZZ-TEST / ZZ-TEST3: today's slot has ENDED one minute ago
  past_start time := ((now() at time zone 'Asia/Karachi') - interval '2 hours')::time;
  past_end   time := ((now() at time zone 'Asia/Karachi') - interval '1 minute')::time;
  -- ZZ-TEST2: today's slot is running now
  run_start  time := ((now() at time zone 'Asia/Karachi') - interval '1 minute')::time;
  run_end    time := ((now() at time zone 'Asia/Karachi') + interval '30 minutes')::time;
  card uuid; sess2 uuid; r jsonb; n int; v text; ok boolean;
  report text := '';
begin
  if pk_now::time < time '02:30' or pk_now::time > time '23:00' then
    raise exception 'Run this test between 02:30 and 23:00 Pakistan time. Nothing was changed.';
  end if;

  perform pg_temp.act_as_db();
  select id into s1  from profiles where email = 'student1@test.com';
  select id into s2  from profiles where email = 'student2@test.com';
  select id into t_a from profiles where email = 'ashfaq@test.com';
  select id into t_r from profiles where email = 'riaz@test.com';
  select id into adm from profiles where email = 'admin@test.com';
  if s1 is null or s2 is null or t_a is null or t_r is null or adm is null then
    raise exception 'Test users missing. Nothing was changed.';
  end if;

  -- ---------- Setup ----------
  update profiles set device_id = null where id in (s1, s2);
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course', 'ZZ-TEST', 'TEST', t_a) returning id into c;
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course 2', 'ZZ-TEST2', 'TEST', t_a) returning id into c2;
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course 3', 'ZZ-TEST3', 'TEST', t_a) returning id into c3;
  insert into enrollments (student_id, course_id) values
    (s1, c), (s2, c), (s1, c2), (s2, c2), (s1, c3);
  insert into timetable (course_id, day_of_week, start_time, end_time) values
    (c,  dow, past_start, past_end),
    (c,  case when dow = 1 then 7 else dow - 1 end, past_start, past_end), -- yesterday
    (c2, dow, run_start, run_end),
    (c3, dow, past_start, past_end);
  -- ZZ-TEST3 was really held today (session exists, ended)
  insert into sessions (course_id, started_at, ended_at, is_active)
    values (c3, now() - interval '90 minutes', now() - interval '30 minutes', false);

  -- 1. Before the slot ends -> no card
  n := public.create_auto_sessions(now() - interval '2 minutes');
  select count(*) into n from sessions where course_id = c;
  report := report || pg_temp.chk('1. before slot end -> no card', n = 0, n || ' sessions');

  -- 2. Teacher opens Attendance Records -> card created
  perform pg_temp.act_as(t_a);
  r := public.check_auto_sessions();
  perform pg_temp.act_as_db();
  select id into card from sessions where course_id = c;
  report := report || pg_temp.chk('2. check_auto_sessions -> ok',
    r->>'ok' = 'true', r::text);
  report := report || pg_temp.chk('2. card: ended, no QR, auto_created, today, slot times',
    (select not is_active and qr_token is null and auto_created and not not_held
            and (started_at at time zone 'Asia/Karachi') = pk_today + past_start
            and (ended_at   at time zone 'Asia/Karachi') = pk_today + past_end
       from sessions where id = card),
    coalesce(card::text, 'no card'));

  -- 3. Cron run again -> no duplicate (one session per course per day)
  n := public.create_auto_sessions();
  select count(*) into n from sessions where course_id = c;
  report := report || pg_temp.chk('3. second run -> still ONE session', n = 1, n::text);

  -- 4. No card for a course already held today, none for a running slot
  select count(*) into n from sessions where course_id = c3;
  report := report || pg_temp.chk('4. ZZ-TEST3 (held today) -> no extra card', n = 1, n::text);
  select count(*) into n from sessions where course_id = c2;
  report := report || pg_temp.chk('4. ZZ-TEST2 (slot running) -> no card', n = 0, n::text);

  -- 5. No card for yesterday (old dates are never filled)
  select count(*) into n from sessions
   where course_id = c and (started_at at time zone 'Asia/Karachi')::date < pk_today;
  report := report || pg_temp.chk('5. no card for yesterday', n = 0, n::text);

  -- 6. Students: card shows "not_marked", not absent, not counted
  perform pg_temp.act_as(s1);
  select status into v from public.get_my_course_days(c) limit 1;
  report := report || pg_temp.chk('6. student day status = not_marked', v = 'not_marked', v);
  select status into v from public.get_my_course_history(c) limit 1;
  report := report || pg_temp.chk('6. history status = not_marked', v = 'not_marked', v);
  select total_sessions || '/' || attended_sessions || '/' || not_marked_count into v
    from public.get_my_attendance_summary() where course_id = c;
  report := report || pg_temp.chk('6. summary total/attended/not_marked = 0/0/1', v = '0/0/1', v);

  -- 7. Teacher class days: card flagged, 2 not marked
  perform pg_temp.act_as(t_a);
  select auto_created::text || '/' || not_marked_count || '/' || counted_count into v
    from public.get_course_class_days(c);
  report := report || pg_temp.chk('7. teacher card auto/not_marked/counted = true/2/0',
    v = 'true/2/0', v);

  -- 8. Nobody can open the card for scanning
  r := public.start_session(c, 31.5204, 74.3587, 10);
  report := report || pg_temp.chk('8. teacher start after slot -> NOT_SCHEDULED',
    r->>'code' = 'NOT_SCHEDULED', r->>'code');
  r := public.refresh_qr_token(card);
  report := report || pg_temp.chk('8. refresh QR of card -> SESSION_NOT_ACTIVE',
    r->>'code' = 'SESSION_NOT_ACTIVE', r->>'code');
  perform pg_temp.act_as(adm);
  r := public.start_session(c);
  report := report || pg_temp.chk('8. admin start (always allowed by time) -> CLASS_CLOSED',
    r->>'code' = 'CLASS_CLOSED', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('8. card still not active, no QR',
    (select not is_active and qr_token is null from sessions where id = card), null);

  -- 9. Teacher marks a not-marked student later (edit, latest action wins)
  perform pg_temp.act_as(t_a);
  r := public.edit_attendance(card, s1, 'present', 'came late to office');
  report := report || pg_temp.chk('9. edit not_marked -> present: CREATED',
    r->>'code' = 'CREATED', r->>'code');
  r := public.edit_attendance(card, s1, 'late', null);
  report := report || pg_temp.chk('9. edit present -> late: UPDATED (same row)',
    r->>'code' = 'UPDATED', r->>'code');
  perform pg_temp.act_as_db();
  select count(*) into n from attendance where session_id = card and student_id = s1;
  report := report || pg_temp.chk('9. still ONE row, edited_by set',
    n = 1 and (select edited_by = t_a from attendance where session_id = card and student_id = s1),
    n::text);

  -- 10. Mark all remaining as absent
  perform pg_temp.act_as(t_r);
  r := public.mark_remaining_absent(card);
  report := report || pg_temp.chk('10. other teacher -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as(t_a);
  r := public.mark_remaining_absent(card);
  report := report || pg_temp.chk('10. remaining -> absent (1 student)',
    r->>'code' = 'MARKED_ABSENT' and (r->>'count')::int = 1, r::text);
  r := public.mark_remaining_absent(card);
  report := report || pg_temp.chk('10. again -> 0 (nobody left)',
    (r->>'count')::int = 0, r::text);
  perform pg_temp.act_as(s2);
  select total_sessions || '/' || attended_sessions || '/' || not_marked_count into v
    from public.get_my_attendance_summary() where course_id = c;
  report := report || pg_temp.chk('10. student2 summary = 1/0/0 (absent counts)', v = '1/0/0', v);

  -- 11. Excused counts as attended: (present+late+excused)/(all four)
  perform pg_temp.act_as(t_a);
  r := public.edit_attendance(card, s2, 'excused', 'medical');
  perform pg_temp.act_as(s2);
  select total_sessions || '/' || attended_sessions into v
    from public.get_my_attendance_summary() where course_id = c;
  report := report || pg_temp.chk('11. excused -> summary 1/1', v = '1/1', v);

  -- 12. Normal class: end_session adds NO absent rows; mark remaining
  --     absent; reopen; a scan turns absent into present (same row)
  perform pg_temp.act_as(t_a);
  r := public.start_session(c2, 31.5204, 74.3587, 10);
  sess2 := (r->>'session_id')::uuid;
  report := report || pg_temp.chk('12. start normal class', r->>'code' = 'STARTED', r->>'code');
  r := public.mark_remaining_absent(sess2);
  report := report || pg_temp.chk('12. mark remaining while running -> SESSION_IS_ACTIVE',
    r->>'code' = 'SESSION_IS_ACTIVE', r->>'code');
  r := public.end_session(sess2);
  perform pg_temp.act_as_db();
  n := public.end_old_sessions(c2, true);
  select count(*) into n from attendance where session_id = sess2;
  report := report || pg_temp.chk('12. end_session / end_old_sessions insert NO rows', n = 0, n::text);
  perform pg_temp.act_as(s1);
  select status into v from public.get_my_course_days(c2) limit 1;
  report := report || pg_temp.chk('12. ended class, no row -> not_marked', v = 'not_marked', v);
  perform pg_temp.act_as(t_a);
  r := public.mark_remaining_absent(sess2);
  report := report || pg_temp.chk('12. mark remaining after end -> 2 absent',
    (r->>'count')::int = 2, r::text);
  r := public.start_session(c2, 31.5204, 74.3587, 10);
  report := report || pg_temp.chk('12. reopen same day -> resumed',
    (r->>'session_id')::uuid = sess2 and (r->>'resumed')::boolean, r::text);
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(r->>'token', 'ZZ-P1', 31.5204, 74.3587, 10, false);
  perform pg_temp.act_as_db();
  select count(*) into n from attendance where session_id = sess2 and student_id = s1;
  report := report || pg_temp.chk('12. scan after absent -> MARKED, same row present',
    r->>'code' = 'MARKED' and n = 1
    and (select status = 'present' from attendance where session_id = sess2 and student_id = s1),
    r->>'code' || ' rows=' || n);

  -- 13. "Class not held"
  perform pg_temp.act_as(t_r);
  r := public.set_class_not_held(card, true);
  report := report || pg_temp.chk('13. other teacher -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as(t_a);
  r := public.set_class_not_held(sess2, true);
  report := report || pg_temp.chk('13. normal (not auto) session -> NOT_AUTO_CREATED',
    r->>'code' = 'NOT_AUTO_CREATED', r->>'code');
  r := public.set_class_not_held(card, true);
  report := report || pg_temp.chk('13. card -> not held', r->>'code' = 'UPDATED', r->>'code');
  r := public.edit_attendance(card, s1, 'present', null);
  report := report || pg_temp.chk('13. edit a not-held class -> CLASS_NOT_HELD',
    r->>'code' = 'CLASS_NOT_HELD', r->>'code');
  select not_held::text into v from public.get_course_class_days(c);
  report := report || pg_temp.chk('13. teacher still sees the card (not_held = true)', v = 'true', v);
  perform pg_temp.act_as(s2);
  select count(*) into n from public.get_my_course_days(c);
  report := report || pg_temp.chk('13. hidden from student day list', n = 0, n::text);
  select count(*) into n from public.get_my_course_history(c);
  report := report || pg_temp.chk('13. hidden from student history', n = 0, n::text);
  select total_sessions || '/' || attended_sessions || '/' || not_marked_count into v
    from public.get_my_attendance_summary() where course_id = c;
  report := report || pg_temp.chk('13. not counted: summary 0/0/0', v = '0/0/0', v);
  perform pg_temp.act_as_db();
  select count(*) into n from sessions where id = card;
  report := report || pg_temp.chk('13. session row NOT deleted', n = 1, n::text);
  select count(*) into n from attendance where session_id = card;
  report := report || pg_temp.chk('13. attendance rows NOT deleted', n = 2, n::text);
  perform pg_temp.act_as(t_a);
  r := public.set_class_not_held(card, false);
  perform pg_temp.act_as(s2);
  select count(*) into n from public.get_my_course_days(c);
  report := report || pg_temp.chk('13. undo -> visible again', n = 1, n::text);

  -- 14. Permissions
  perform pg_temp.act_as(s1);
  r := public.check_auto_sessions();
  report := report || pg_temp.chk('14. student check_auto_sessions -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');
  ok := false;
  begin
    perform public.create_auto_sessions();
  exception when insufficient_privilege then ok := true;
  end;
  report := report || pg_temp.chk('14. app cannot call create_auto_sessions directly', ok, null);
  r := public.mark_remaining_absent(card);
  report := report || pg_temp.chk('14. student mark_remaining_absent -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');

  -- 15. The cron job exists
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('15. cron job create-auto-sessions every 15 min',
    exists (select 1 from cron.job where jobname = 'create-auto-sessions'
              and schedule = '*/15 * * * *'), null);

  raise exception E'TEST REPORT (everything rolled back):%', report;
end $$;

rollback;
