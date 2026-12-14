-- =====================================================================
-- TEST for web_start_no_geofence.sql   (NOTHING IS KEPT)
-- Runs inside BEGIN ... ROLLBACK. The DO block also ENDS WITH AN ERROR
-- ON PURPOSE: the error message is the report (PASS / FAIL per step).
-- Temporary courses ZZ-TEST (web start), ZZ-TEST2 (phone start),
-- ZZ-TEST3 (no slot now). Teacher ashfaq, other teacher riaz,
-- student1 / student2.
-- Run between 00:05 and 23:25 Pakistan time.
-- Updated for web_location_lock.sql: a web class is now "location
-- pending" (LOCATION_PENDING) until the teacher's phone locks it.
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
  s1 uuid; s2 uuid; t_a uuid; t_r uuid;
  c uuid; c2 uuid; c3 uuid;
  pk_now timestamp := now() at time zone 'Asia/Karachi';
  dow    smallint  := extract(isodow from now() at time zone 'Asia/Karachi')::smallint;
  -- a slot running now (for ZZ-TEST and ZZ-TEST2)
  run_start time := ((now() at time zone 'Asia/Karachi') - interval '5 minutes')::time;
  run_end   time := ((now() at time zone 'Asia/Karachi') + interval '30 minutes')::time;
  t_lat double precision := 31.5204;  t_lng double precision := 74.3587;  -- classroom
  far_lat double precision := 31.6000; far_lng double precision := 74.4000; -- ~9 km away
  sess uuid; sess2 uuid; tok text; tok2 text; r jsonb; n int; v text;
  report text := '';
begin
  if pk_now::time < time '00:05' or pk_now::time > time '23:25' then
    raise exception 'Run this test between 00:05 and 23:25 Pakistan time. Nothing was changed.';
  end if;

  perform pg_temp.act_as_db();
  select id into s1  from profiles where email = 'student1@test.com';
  select id into s2  from profiles where email = 'student2@test.com';
  select id into t_a from profiles where email = 'ashfaq@test.com';
  select id into t_r from profiles where email = 'riaz@test.com';
  if s1 is null or s2 is null or t_a is null or t_r is null then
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
    (s1, c), (s2, c), (s1, c2), (s2, c2);
  insert into timetable (course_id, day_of_week, start_time, end_time) values
    (c,  dow, run_start, run_end),
    (c2, dow, run_start, run_end);
  -- ZZ-TEST3: no slot today at this time

  -- ===== Web start (no location at all) =====
  -- 1. Refused rules still apply
  perform pg_temp.act_as(t_r);
  r := public.start_session(c);
  report := report || pg_temp.chk('1. other teacher, no location -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as(t_a);
  r := public.start_session(c3);
  report := report || pg_temp.chk('1. outside timetable slot, no location -> NOT_SCHEDULED',
    r->>'code' = 'NOT_SCHEDULED', r->>'code');
  perform pg_temp.act_as(s1);
  r := public.start_session(c);
  report := report || pg_temp.chk('1. student -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');

  -- 2. Course teacher from the web: STARTED, no location saved
  perform pg_temp.act_as(t_a);
  r := public.start_session(c);
  sess := (r->>'session_id')::uuid; tok := r->>'token';
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('2. teacher, no location -> STARTED',
    r->>'code' = 'STARTED' and tok is not null, r->>'code');
  report := report || pg_temp.chk('2. session has no teacher location yet (location pending)',
    (select teacher_lat is null and teacher_lng is null and teacher_accuracy is null
            and location_pending
       from sessions where id = sess), null);

  -- 3. Before the lock: LOCATION_PENDING. After the phone locks the
  --    location: the geofence works (far -> OUT_OF_RANGE, in room -> MARKED)
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok, 'ZZ-W1', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('3. scan before the lock -> LOCATION_PENDING',
    r->>'code' = 'LOCATION_PENDING', r->>'code');
  perform pg_temp.act_as(t_a);
  r := public.lock_session_location(sess, t_lat, t_lng, 10, false);
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok, 'ZZ-W1', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('3. after the lock, far away -> OUT_OF_RANGE',
    r->>'code' = 'OUT_OF_RANGE', r->>'code');
  r := public.mark_attendance(tok, 'ZZ-W1', t_lat, t_lng, 10, false);
  report := report || pg_temp.chk('3. after the lock, in the room -> MARKED',
    r->>'code' = 'MARKED', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('3. distance_m saved (geofence on)',
    (select distance_m is not null from attendance where session_id = sess and student_id = s1), null);

  -- 4. Device binding still works: another student with the same phone
  perform pg_temp.act_as(s2);
  r := public.mark_attendance(tok, 'ZZ-W1', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('4. same phone, other student -> refused (device binding)',
    r->>'code' in ('DEVICE_MULTI_STUDENT', 'DEVICE_MISMATCH', 'DEVICE_ALREADY_BOUND'), r->>'code');
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok, 'ZZ-W1', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('4. scan again -> ALREADY_MARKED',
    r->>'code' = 'ALREADY_MARKED', r->>'code');

  -- 5. QR refresh still works; one session per day (resume from web)
  perform pg_temp.act_as(t_a);
  r := public.refresh_qr_token(sess);
  report := report || pg_temp.chk('5. refresh_qr_token -> ok',
    (r->>'ok')::boolean and r->>'token' is not null and r->>'token' <> tok, r->>'code');
  r := public.end_session(sess);
  r := public.start_session(c);
  perform pg_temp.act_as_db();
  select count(*) into n from sessions where course_id = c;
  report := report || pg_temp.chk('5. start again from web -> same session resumed, still 1',
    (r->>'session_id')::uuid = sess and (r->>'resumed')::boolean and n = 1, r->>'code' || ' n=' || n);

  -- ===== Phone start (location sent): exactly as before =====
  perform pg_temp.act_as(t_a);
  r := public.start_session(c2, t_lat, null, 10);
  report := report || pg_temp.chk('6. partial location -> LOCATION_REQUIRED',
    r->>'code' = 'LOCATION_REQUIRED', r->>'code');
  r := public.start_session(c2, null, null, 10);
  report := report || pg_temp.chk('6. accuracy only, no lat/lng -> LOCATION_REQUIRED',
    r->>'code' = 'LOCATION_REQUIRED', r->>'code');
  r := public.start_session(c2, 95, t_lng, 10);
  report := report || pg_temp.chk('6. latitude out of range -> LOCATION_REQUIRED',
    r->>'code' = 'LOCATION_REQUIRED', r->>'code');
  r := public.start_session(c2, t_lat, t_lng, null);
  report := report || pg_temp.chk('6. lat/lng without accuracy -> LOCATION_INACCURATE',
    r->>'code' = 'LOCATION_INACCURATE', r->>'code');
  r := public.start_session(c2, t_lat, t_lng, 150);
  report := report || pg_temp.chk('6. accuracy 150 m -> LOCATION_INACCURATE',
    r->>'code' = 'LOCATION_INACCURATE', r->>'code');
  perform pg_temp.act_as_db();
  select count(*) into n from sessions where course_id = c2;
  report := report || pg_temp.chk('6. none of these created a session', n = 0, n::text);

  perform pg_temp.act_as(t_a);
  r := public.start_session(c2, t_lat, t_lng, 10);
  sess2 := (r->>'session_id')::uuid; tok2 := r->>'token';
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('7. phone start with good location -> STARTED, location saved',
    r->>'code' = 'STARTED'
    and (select teacher_lat = t_lat and teacher_accuracy = 10 from sessions where id = sess2),
    r->>'code');

  -- 8. Geofence + fake GPS check still on for a phone session
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok2, 'ZZ-W1', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('8. phone session, student far away -> OUT_OF_RANGE',
    r->>'code' = 'OUT_OF_RANGE', r->>'code');
  r := public.mark_attendance(tok2, 'ZZ-W1', t_lat, t_lng, 10, true);
  report := report || pg_temp.chk('8. phone session, fake GPS -> MOCK_LOCATION',
    r->>'code' = 'MOCK_LOCATION', r->>'code');
  r := public.mark_attendance(tok2, 'ZZ-W1', t_lat, t_lng, 10, false);
  report := report || pg_temp.chk('8. phone session, in the room -> MARKED',
    r->>'code' = 'MARKED', r->>'code');

  -- 9. Phone class resumed from the web keeps the saved location
  perform pg_temp.act_as(t_a);
  r := public.end_session(sess2);
  r := public.start_session(c2);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('9. resume from web keeps phone location (geofence stays on)',
    (r->>'session_id')::uuid = sess2
    and (select teacher_lat = t_lat from sessions where id = sess2), r->>'code');

  -- 10. Still exactly ONE start_session
  select count(*) into n from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
   where ns.nspname = 'public' and p.proname = 'start_session';
  report := report || pg_temp.chk('10. exactly one start_session', n = 1, n::text);

  raise exception E'TEST REPORT (everything rolled back):%', report;
end $$;

rollback;
