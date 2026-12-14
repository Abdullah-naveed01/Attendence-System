-- =====================================================================
-- TEST for web_location_lock.sql   (NOTHING IS KEPT)
-- Runs inside BEGIN ... ROLLBACK. The DO block also ENDS WITH AN ERROR
-- ON PURPOSE: the error message is the report (PASS / FAIL per step).
-- Temporary courses ZZ-TEST (web start), ZZ-TEST2 (phone start),
-- ZZ-TEST3 (admin start, no slot), ZZ-TEST4 (auto card).
-- Teacher ashfaq, other teacher riaz, admin, student1 / 2 / 3.
-- Also run sql/test_geofencing.sql and sql/test_web_start_no_geofence.sql.
-- Run between 00:05 and 23:25 Pakistan time.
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
  s1 uuid; s2 uuid; s3 uuid; t_a uuid; t_r uuid; adm uuid;
  c uuid; c2 uuid; c3 uuid; c4 uuid;
  pk_now timestamp := now() at time zone 'Asia/Karachi';
  dow    smallint  := extract(isodow from now() at time zone 'Asia/Karachi')::smallint;
  run_start time := ((now() at time zone 'Asia/Karachi') - interval '5 minutes')::time;
  run_end   time := ((now() at time zone 'Asia/Karachi') + interval '30 minutes')::time;
  t_lat double precision := 31.5204;  t_lng double precision := 74.3587;  -- classroom
  far_lat double precision := 31.6000; far_lng double precision := 74.4000; -- ~9 km away
  sess uuid; sess2 uuid; sess3 uuid; card uuid; tok text; tok2 text; tok3 text;
  r jsonb; n int; n2 int; v text;
  report text := '';
begin
  if pk_now::time < time '00:05' or pk_now::time > time '23:25' then
    raise exception 'Run this test between 00:05 and 23:25 Pakistan time. Nothing was changed.';
  end if;

  perform pg_temp.act_as_db();
  select id into s1  from profiles where email = 'student1@test.com';
  select id into s2  from profiles where email = 'student2@test.com';
  select id into s3  from profiles where email = 'student3@test.com';
  select id into t_a from profiles where email = 'ashfaq@test.com';
  select id into t_r from profiles where email = 'riaz@test.com';
  select id into adm from profiles where email = 'admin@test.com';
  if s1 is null or s2 is null or s3 is null or t_a is null or t_r is null or adm is null then
    raise exception 'Test users missing. Nothing was changed.';
  end if;

  -- ---------- Setup ----------
  update profiles set device_id = null where id in (s1, s2, s3);
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course', 'ZZ-TEST', 'TEST', t_a) returning id into c;
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course 2', 'ZZ-TEST2', 'TEST', t_a) returning id into c2;
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course 3', 'ZZ-TEST3', 'TEST', t_a) returning id into c3;
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course 4', 'ZZ-TEST4', 'TEST', t_a) returning id into c4;
  insert into enrollments (student_id, course_id) values
    (s1, c), (s2, c), (s3, c), (s1, c2), (s1, c3);
  insert into timetable (course_id, day_of_week, start_time, end_time) values
    (c,  dow, run_start, run_end),
    (c2, dow, run_start, run_end);

  -- ===== 1. Web start -> "location pending" =====
  perform pg_temp.act_as(t_a);
  r := public.start_session(c);
  sess := (r->>'session_id')::uuid; tok := r->>'token';
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('1. teacher web start (no location) -> STARTED with a QR',
    r->>'code' = 'STARTED' and tok is not null, r->>'code');
  report := report || pg_temp.chk('1. session is location_pending, no centre',
    (select location_pending and teacher_lat is null from sessions where id = sess), null);

  -- ===== 2. Scan while pending -> LOCATION_PENDING, nothing saved =====
  select count(*) into n2 from audit_logs;
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok, 'ZZ-L1', t_lat, t_lng, 10, false);
  report := report || pg_temp.chk('2. scan while pending -> LOCATION_PENDING',
    r->>'code' = 'LOCATION_PENDING', r->>'code');
  r := public.mark_attendance(tok, 'ZZ-L1', t_lat, t_lng, 10, true);
  report := report || pg_temp.chk('2. fake GPS while pending -> LOCATION_PENDING too',
    r->>'code' = 'LOCATION_PENDING', r->>'code');
  perform pg_temp.act_as_db();
  select count(*) into n from attendance where session_id = sess;
  report := report || pg_temp.chk('2. no attendance row saved', n = 0, n::text);
  select count(*) into n from audit_logs;
  report := report || pg_temp.chk('2. no alert created', n = n2, (n - n2)::text);
  report := report || pg_temp.chk('2. phone not bound',
    (select device_id is null from profiles where id = s1), null);

  -- ===== 3. Lock location: who and what is refused =====
  perform pg_temp.act_as(t_r);
  r := public.lock_session_location(sess, t_lat, t_lng, 10, false);
  report := report || pg_temp.chk('3. other teacher lock -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as(s1);
  r := public.lock_session_location(sess, t_lat, t_lng, 10, false);
  report := report || pg_temp.chk('3. student lock -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as(t_a);
  r := public.lock_session_location(sess, t_lat, t_lng, 10, true);
  report := report || pg_temp.chk('3. mocked location -> MOCK_LOCATION',
    r->>'code' = 'MOCK_LOCATION', r->>'code');
  r := public.lock_session_location(sess, t_lat, t_lng, 150, false);
  report := report || pg_temp.chk('3. accuracy 150 m -> LOCATION_INACCURATE',
    r->>'code' = 'LOCATION_INACCURATE', r->>'code');
  r := public.lock_session_location(sess, t_lat, t_lng, null, false);
  report := report || pg_temp.chk('3. no accuracy -> LOCATION_INACCURATE',
    r->>'code' = 'LOCATION_INACCURATE', r->>'code');
  r := public.lock_session_location(sess, null, t_lng, 10, false);
  report := report || pg_temp.chk('3. no latitude -> LOCATION_REQUIRED',
    r->>'code' = 'LOCATION_REQUIRED', r->>'code');
  r := public.lock_session_location(gen_random_uuid(), t_lat, t_lng, 10, false);
  report := report || pg_temp.chk('3. unknown session -> NOT_FOUND',
    r->>'code' = 'NOT_FOUND', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('3. still pending after the refused locks',
    (select location_pending and teacher_lat is null from sessions where id = sess), null);

  -- ===== 4. Course teacher locks from the phone =====
  perform pg_temp.act_as(t_a);
  r := public.lock_session_location(sess, t_lat, t_lng, 12, false);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('4. teacher lock (12 m) -> LOCKED, centre saved, not pending',
    r->>'code' = 'LOCKED'
    and (select not location_pending and teacher_lat = t_lat and teacher_lng = t_lng
                and teacher_accuracy = 12 from sessions where id = sess),
    r::text);

  -- ===== 5. After the lock every normal check applies =====
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok, 'ZZ-L1', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('5. far away -> OUT_OF_RANGE',
    r->>'code' = 'OUT_OF_RANGE', r->>'code');
  r := public.mark_attendance(tok, 'ZZ-L1', t_lat, t_lng, 10, true);
  report := report || pg_temp.chk('5. fake GPS -> MOCK_LOCATION',
    r->>'code' = 'MOCK_LOCATION', r->>'code');
  r := public.mark_attendance(tok, 'ZZ-L1', t_lat, t_lng, 150, false);
  report := report || pg_temp.chk('5. accuracy 150 m -> LOCATION_INACCURATE',
    r->>'code' = 'LOCATION_INACCURATE', r->>'code');
  r := public.mark_attendance(tok, 'ZZ-L1', t_lat + 0.00027, t_lng, 10, false);
  report := report || pg_temp.chk('5. in the room (30 m) -> MARKED',
    r->>'code' = 'MARKED', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('5. distance saved, phone bound',
    (select distance_m between 29 and 31 from attendance where session_id = sess and student_id = s1)
    and (select device_id = 'ZZ-L1' from profiles where id = s1), null);
  perform pg_temp.act_as(s2);
  r := public.mark_attendance(tok, 'ZZ-L1', t_lat, t_lng, 10, false);
  report := report || pg_temp.chk('5. other student, same phone -> DEVICE_MULTI_STUDENT',
    r->>'code' = 'DEVICE_MULTI_STUDENT', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('5. alerts for the course teacher are created again',
    exists (select 1 from audit_logs where session_id = sess and event_type = 'OUT_OF_RANGE')
    and exists (select 1 from audit_logs where session_id = sess and event_type = 'MOCK_LOCATION'),
    null);

  -- ===== 6. QR refresh; restart from the web keeps the lock =====
  perform pg_temp.act_as(t_a);
  r := public.refresh_qr_token(sess);
  report := report || pg_temp.chk('6. refresh_qr_token still works',
    r->>'code' = 'REFRESHED' and r->>'token' <> tok, r->>'code');
  r := public.end_session(sess);
  r := public.lock_session_location(sess, t_lat, t_lng, 10, false);
  report := report || pg_temp.chk('6. lock on an ended class -> SESSION_NOT_ACTIVE',
    r->>'code' = 'SESSION_NOT_ACTIVE', r->>'code');
  r := public.start_session(c);
  perform pg_temp.act_as_db();
  select count(*) into n from sessions where course_id = c;
  report := report || pg_temp.chk('6. web restart same day -> same session, still locked',
    (r->>'session_id')::uuid = sess and (r->>'resumed')::boolean and n = 1
    and (select not location_pending and teacher_lat = t_lat from sessions where id = sess),
    r->>'code' || ' n=' || n);

  -- ===== 7. Phone start: exactly as before =====
  perform pg_temp.act_as(t_a);
  r := public.start_session(c2, t_lat, null, 10);
  report := report || pg_temp.chk('7. partial location -> LOCATION_REQUIRED',
    r->>'code' = 'LOCATION_REQUIRED', r->>'code');
  r := public.start_session(c2, t_lat, t_lng, 150);
  report := report || pg_temp.chk('7. accuracy 150 m -> LOCATION_INACCURATE',
    r->>'code' = 'LOCATION_INACCURATE', r->>'code');
  r := public.start_session(c2, t_lat, t_lng, 10);
  sess2 := (r->>'session_id')::uuid; tok2 := r->>'token';
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('7. phone start -> STARTED, location saved, NOT pending',
    r->>'code' = 'STARTED'
    and (select not location_pending and teacher_lat = t_lat from sessions where id = sess2),
    r->>'code');
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok2, 'ZZ-L1', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('7. phone class, far away -> OUT_OF_RANGE',
    r->>'code' = 'OUT_OF_RANGE', r->>'code');

  -- ===== 8. Admin session: still no geofence, never pending =====
  perform pg_temp.act_as(adm);
  r := public.start_session(c3);
  sess3 := (r->>'session_id')::uuid; tok3 := r->>'token';
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('8. admin start without location -> STARTED, NOT pending',
    r->>'code' = 'STARTED'
    and (select not location_pending and teacher_lat is null from sessions where id = sess3),
    r->>'code');
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok3, 'ZZ-L1', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('8. admin class, far away -> MARKED (no geofence)',
    r->>'code' = 'MARKED', r->>'code');

  -- ===== 9. Auto card: not pending, still CLASS_CLOSED =====
  perform pg_temp.act_as_db();
  insert into sessions (course_id, started_at, ended_at, is_active, auto_created)
    values (c4, now() - interval '20 minutes', now() - interval '1 minute', false, true)
    returning id into card;
  perform pg_temp.act_as(adm);
  r := public.start_session(c4);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('9. auto card: not pending, start -> CLASS_CLOSED',
    r->>'code' = 'CLASS_CLOSED'
    and (select not location_pending from sessions where id = card), r->>'code');

  -- ===== 10. Structure / permissions =====
  select count(*) into n from pg_proc
   where pronamespace = 'public'::regnamespace and proname in ('start_session', 'mark_attendance');
  report := report || pg_temp.chk('10. exactly ONE start_session and ONE mark_attendance', n = 2, n::text);
  report := report || pg_temp.chk('10. lock_session_location: authenticated yes, anon no',
    has_function_privilege('authenticated',
      'public.lock_session_location(uuid, double precision, double precision, double precision, boolean)', 'execute')
    and not has_function_privilege('anon',
      'public.lock_session_location(uuid, double precision, double precision, double precision, boolean)', 'execute'),
    null);

  raise exception E'TEST REPORT (everything rolled back):%', report;
end $$;

rollback;
