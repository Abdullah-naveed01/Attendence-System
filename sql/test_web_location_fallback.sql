-- =====================================================================
-- TEST for web_location_fallback.sql   (NOTHING IS KEPT)
-- Runs inside BEGIN ... ROLLBACK. The DO block also ENDS WITH AN ERROR
-- ON PURPOSE: the error message is the report (PASS / FAIL per step).
-- Temporary courses ZZ-TEST (web start), ZZ-TEST2 (phone start),
-- ZZ-TEST3 (admin start, no slot), ZZ-TEST4 (web restart).
-- Teacher ashfaq, other teacher riaz, admin, student1 / 2 / 3.
-- "3 minutes later" is simulated by moving location_pending_since back
-- (inside one transaction now() does not change).
-- Also run sql/test_geofencing.sql, sql/test_web_start_no_geofence.sql
-- and sql/test_web_location_lock.sql (they must still pass).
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
  today  date      := (now() at time zone 'Asia/Karachi')::date;
  dow    smallint  := extract(isodow from now() at time zone 'Asia/Karachi')::smallint;
  run_start time := ((now() at time zone 'Asia/Karachi') - interval '5 minutes')::time;
  run_end   time := ((now() at time zone 'Asia/Karachi') + interval '30 minutes')::time;
  t_lat double precision := 31.5204;  t_lng double precision := 74.3587;  -- classroom
  far_lat double precision := 31.6000; far_lng double precision := 74.4000; -- ~9 km away
  sess uuid; sess2 uuid; sess3 uuid; sess4 uuid; tok text; tok2 text; tok3 text;
  since timestamptz;
  r jsonb; n int; n2 int;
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
    values ('Test Course', 'ZZ-TEST', 'TEST', t_a) returning id into c;   -- radius 100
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
    (c2, dow, run_start, run_end),
    (c4, dow, run_start, run_end);

  -- ===== 1. Web start -> pending, the 3-minute clock starts =====
  perform pg_temp.act_as(t_a);
  r := public.start_session(c);
  sess := (r->>'session_id')::uuid; tok := r->>'token';
  report := report || pg_temp.chk('1. teacher web start -> STARTED',
    r->>'code' = 'STARTED', r->>'code');
  r := public.get_session_location(sess);
  report := report || pg_temp.chk('1. get_session_location -> pending, fallback in 180 s',
    r->>'mode' = 'pending' and (r->>'fallback_in_s')::int = 180, r::text);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('1. location_pending_since = start time',
    (select location_pending and location_pending_since = now() from sessions where id = sess), null);

  -- ===== 2. Laptop backup: who and what is refused =====
  perform pg_temp.act_as(t_r);
  r := public.save_laptop_location(sess, t_lat, t_lng, 300);
  report := report || pg_temp.chk('2. other teacher -> NOT_ALLOWED', r->>'code' = 'NOT_ALLOWED', r->>'code');
  r := public.get_session_location(sess);
  report := report || pg_temp.chk('2. other teacher reads status -> NOT_ALLOWED', r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as(s1);
  r := public.save_laptop_location(sess, t_lat, t_lng, 300);
  report := report || pg_temp.chk('2. student -> NOT_ALLOWED', r->>'code' = 'NOT_ALLOWED', r->>'code');
  r := public.get_session_location(sess);
  report := report || pg_temp.chk('2. student reads status -> NOT_ALLOWED', r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as(t_a);
  r := public.save_laptop_location(sess, null, t_lng, 300);
  report := report || pg_temp.chk('2. no latitude -> LOCATION_REQUIRED', r->>'code' = 'LOCATION_REQUIRED', r->>'code');
  r := public.save_laptop_location(sess, t_lat, t_lng, null);
  report := report || pg_temp.chk('2. no accuracy -> LOCATION_REQUIRED', r->>'code' = 'LOCATION_REQUIRED', r->>'code');
  r := public.save_laptop_location(gen_random_uuid(), t_lat, t_lng, 300);
  report := report || pg_temp.chk('2. unknown session -> NOT_FOUND', r->>'code' = 'NOT_FOUND', r->>'code');
  r := public.save_laptop_location(sess, t_lat, t_lng, 300);
  report := report || pg_temp.chk('2. course teacher, 300 m -> SAVED', r->>'code' = 'SAVED', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('2. backup saved, class still pending, no centre',
    (select laptop_lat = t_lat and laptop_accuracy = 300 and location_pending and teacher_lat is null
       from sessions where id = sess), null);

  -- ===== 3. Within 3 minutes: still LOCATION_PENDING (backup not used) =====
  select count(*) into n2 from audit_logs;
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok, 'ZZ-F1', t_lat, t_lng, 10, false);
  report := report || pg_temp.chk('3. scan before 3 minutes -> LOCATION_PENDING',
    r->>'code' = 'LOCATION_PENDING', r->>'code');
  perform pg_temp.act_as_db();
  select count(*) into n from attendance where session_id = sess;
  report := report || pg_temp.chk('3. nothing saved, no alert, phone not bound',
    n = 0 and (select count(*) from audit_logs) = n2
    and (select device_id is null from profiles where id = s1), n::text);

  -- ===== 4. After 3 minutes, laptop 300 m -> laptop centre, radius 100 + 300 =====
  update sessions set location_pending_since = now() - interval '3 minutes 1 second' where id = sess;
  perform pg_temp.act_as(t_a);
  r := public.get_session_location(sess);
  report := report || pg_temp.chk('4. status -> laptop, accuracy 300, radius 400',
    r->>'mode' = 'laptop' and (r->>'accuracy_m')::numeric = 300
    and (r->>'radius_m')::int = 400 and r->'fallback_in_s' = 'null'::jsonb, r::text);
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok, 'ZZ-F1', t_lat + 0.00315, t_lng, 10, false);   -- ~350 m
  report := report || pg_temp.chk('4. 350 m from the laptop -> MARKED (inside 400)',
    r->>'code' = 'MARKED' and (r->>'location_unverified')::boolean = false, r::text);
  perform pg_temp.act_as(s2);
  r := public.mark_attendance(tok, 'ZZ-F2', t_lat + 0.0045, t_lng, 10, false);    -- ~500 m
  report := report || pg_temp.chk('4. 500 m -> OUT_OF_RANGE, radius_m 400',
    r->>'code' = 'OUT_OF_RANGE' and (r->>'radius_m')::int = 400, r::text);
  r := public.mark_attendance(tok, 'ZZ-F2', t_lat, t_lng, 10, true);
  report := report || pg_temp.chk('4. fake GPS -> MOCK_LOCATION', r->>'code' = 'MOCK_LOCATION', r->>'code');
  r := public.mark_attendance(tok, 'ZZ-F2', null, null, null, false);
  report := report || pg_temp.chk('4. no location -> LOCATION_REQUIRED', r->>'code' = 'LOCATION_REQUIRED', r->>'code');
  r := public.mark_attendance(tok, 'ZZ-F2', t_lat, t_lng, 150, false);
  report := report || pg_temp.chk('4. accuracy 150 m -> LOCATION_INACCURATE', r->>'code' = 'LOCATION_INACCURATE', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('4. row: distance ~350, NOT unverified, phone bound',
    (select distance_m between 349 and 352 and not location_unverified
       from attendance where session_id = sess and student_id = s1)
    and (select device_id = 'ZZ-F1' from profiles where id = s1), null);
  report := report || pg_temp.chk('4. OUT_OF_RANGE alert says centre = laptop',
    exists (select 1 from audit_logs where session_id = sess and event_type = 'OUT_OF_RANGE'
              and details->>'centre' = 'laptop' and (details->>'radius_m')::int = 400), null);

  -- ===== 5. Accuracy limit: 500 m still laptop, 501 m / none -> unverified =====
  perform pg_temp.act_as(t_a);
  r := public.save_laptop_location(sess, t_lat, t_lng, 500);
  r := public.get_session_location(sess);
  report := report || pg_temp.chk('5. laptop 500 m -> laptop, radius 600',
    r->>'mode' = 'laptop' and (r->>'radius_m')::int = 600, r::text);
  perform pg_temp.act_as_db();
  update sessions set laptop_lat = null, laptop_lng = null, laptop_accuracy = null where id = sess;
  perform pg_temp.act_as(t_a);
  r := public.get_session_location(sess);
  report := report || pg_temp.chk('5. no backup at all -> unverified',
    r->>'mode' = 'unverified' and r->'radius_m' = 'null'::jsonb, r::text);
  r := public.save_laptop_location(sess, t_lat, t_lng, 501);
  r := public.get_session_location(sess);
  report := report || pg_temp.chk('5. laptop 501 m -> unverified, backup accuracy still shown',
    r->>'mode' = 'unverified' and (r->>'laptop_accuracy_m')::numeric = 501, r::text);

  -- ===== 6. Unverified: no distance check, other rules still apply =====
  perform pg_temp.act_as(s2);
  r := public.mark_attendance(tok, 'ZZ-F2', null, null, null, false);
  report := report || pg_temp.chk('6. no location -> MARKED, location_unverified',
    r->>'code' = 'MARKED' and (r->>'location_unverified')::boolean, r::text);
  perform pg_temp.act_as(s3);
  r := public.mark_attendance(tok, 'ZZ-F3', far_lat, far_lng, 10, true);
  report := report || pg_temp.chk('6. fake GPS -> MOCK_LOCATION', r->>'code' = 'MOCK_LOCATION', r->>'code');
  r := public.mark_attendance(tok, 'ZZ-F2', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('6. student2''s phone -> DEVICE_MULTI_STUDENT',
    r->>'code' = 'DEVICE_MULTI_STUDENT', r->>'code');
  r := public.mark_attendance('not-a-token', 'ZZ-F3', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('6. wrong QR -> INVALID_QR', r->>'code' = 'INVALID_QR', r->>'code');
  r := public.mark_attendance(tok, 'ZZ-F3', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('6. far away -> MARKED (no distance check)', r->>'code' = 'MARKED', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('6. rows flagged, no distance, phones bound',
    (select bool_and(location_unverified and distance_m is null)
       from attendance where session_id = sess and student_id in (s2, s3))
    and (select device_id = 'ZZ-F2' from profiles where id = s2)
    and (select device_id = 'ZZ-F3' from profiles where id = s3), null);
  report := report || pg_temp.chk('6. MOCK_LOCATION alert (high) for the fake GPS',
    exists (select 1 from audit_logs where session_id = sess and event_type = 'MOCK_LOCATION'
              and severity = 'high' and details->>'centre' = 'unverified'), null);

  -- ===== 7. The phone can still lock later: normal radius from then on =====
  perform pg_temp.act_as(t_a);
  r := public.edit_attendance(sess, s3, 'absent', 'test');
  report := report || pg_temp.chk('7. teacher sets student3 absent -> UPDATED', r->>'code' = 'UPDATED', r->>'code');
  r := public.lock_session_location(sess, t_lat, t_lng, 12, false);
  report := report || pg_temp.chk('7. phone lock after the fallback -> LOCKED', r->>'code' = 'LOCKED', r->>'code');
  r := public.get_session_location(sess);
  report := report || pg_temp.chk('7. status -> phone, accuracy 12, radius 100',
    r->>'mode' = 'phone' and (r->>'accuracy_m')::numeric = 12 and (r->>'radius_m')::int = 100, r::text);
  perform pg_temp.act_as(s3);
  r := public.mark_attendance(tok, 'ZZ-F3', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('7. far away -> OUT_OF_RANGE again', r->>'code' = 'OUT_OF_RANGE', r->>'code');
  r := public.mark_attendance(tok, 'ZZ-F3', t_lat + 0.00027, t_lng, 10, false);   -- ~30 m
  report := report || pg_temp.chk('7. in the room -> MARKED', r->>'code' = 'MARKED', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('7. same row, present, flag cleared, distance ~30',
    (select count(*) = 1 and bool_and(status = 'present' and not location_unverified
                                      and distance_m between 29 and 31)
       from attendance where session_id = sess and student_id = s3), null);

  -- ===== 8. Attendance Records: the "unverified" tag =====
  perform pg_temp.act_as(t_a);
  report := report || pg_temp.chk('8. records: student2 unverified, student1 / 3 not',
    (select location_unverified from public.get_course_day_records(c, today) where student_id = s2)
    and not (select location_unverified from public.get_course_day_records(c, today) where student_id = s1)
    and not (select location_unverified from public.get_course_day_records(c, today) where student_id = s3),
    null);
  r := public.edit_attendance(sess, s2, 'absent', 'test');
  report := report || pg_temp.chk('8. student2 set absent -> no tag (only present / late)',
    not (select location_unverified from public.get_course_day_records(c, today) where student_id = s2),
    r->>'code');
  perform pg_temp.act_as(t_r);
  select count(*) into n from public.get_course_day_records(c, today);
  report := report || pg_temp.chk('8. other teacher gets no records', n = 0, n::text);

  -- ===== 9. Phone start: exactly as before, never pending =====
  perform pg_temp.act_as(t_a);
  r := public.start_session(c2, t_lat, t_lng, 10);
  sess2 := (r->>'session_id')::uuid; tok2 := r->>'token';
  r := public.get_session_location(sess2);
  report := report || pg_temp.chk('9. phone start -> mode phone, radius 100',
    r->>'mode' = 'phone' and (r->>'radius_m')::int = 100, r::text);
  r := public.save_laptop_location(sess2, t_lat, t_lng, 50);
  report := report || pg_temp.chk('9. laptop backup on a phone class -> NOT_PENDING',
    r->>'code' = 'NOT_PENDING', r->>'code');
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok2, 'ZZ-F1', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('9. far away -> OUT_OF_RANGE', r->>'code' = 'OUT_OF_RANGE', r->>'code');
  perform pg_temp.act_as(t_a);
  r := public.end_session(sess2);
  r := public.save_laptop_location(sess2, t_lat, t_lng, 50);
  report := report || pg_temp.chk('9. ended class -> SESSION_NOT_ACTIVE',
    r->>'code' = 'SESSION_NOT_ACTIVE', r->>'code');

  -- ===== 10. Admin session: still no geofence, no flag =====
  perform pg_temp.act_as(adm);
  r := public.start_session(c3);
  sess3 := (r->>'session_id')::uuid; tok3 := r->>'token';
  r := public.get_session_location(sess3);
  report := report || pg_temp.chk('10. admin start -> mode none', r->>'mode' = 'none', r::text);
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok3, 'ZZ-F1', far_lat, far_lng, 10, false);
  report := report || pg_temp.chk('10. admin class, far away -> MARKED, not unverified',
    r->>'code' = 'MARKED' and (r->>'location_unverified')::boolean = false, r::text);

  -- ===== 11. Web restart keeps the 3-minute clock =====
  perform pg_temp.act_as(t_a);
  r := public.start_session(c4);
  sess4 := (r->>'session_id')::uuid;
  perform pg_temp.act_as_db();
  since := now() - interval '10 minutes';
  update sessions set location_pending_since = since where id = sess4;
  perform pg_temp.act_as(t_a);
  r := public.end_session(sess4);
  r := public.start_session(c4);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('11. restart of a pending class: same session, clock kept',
    (r->>'session_id')::uuid = sess4
    and (select location_pending and location_pending_since = since from sessions where id = sess4),
    r->>'code');

  -- ===== 12. Structure / permissions =====
  select count(*) into n from pg_proc
   where pronamespace = 'public'::regnamespace and proname in ('start_session', 'mark_attendance');
  report := report || pg_temp.chk('12. exactly ONE start_session and ONE mark_attendance', n = 2, n::text);
  report := report || pg_temp.chk('12. session_location is internal (no anon / authenticated)',
    not has_function_privilege('authenticated', 'public.session_location(uuid)', 'execute')
    and not has_function_privilege('anon', 'public.session_location(uuid)', 'execute'), null);
  report := report || pg_temp.chk('12. new RPCs + day records: authenticated yes, anon no',
    has_function_privilege('authenticated',
      'public.save_laptop_location(uuid, double precision, double precision, double precision)', 'execute')
    and not has_function_privilege('anon',
      'public.save_laptop_location(uuid, double precision, double precision, double precision)', 'execute')
    and has_function_privilege('authenticated', 'public.get_session_location(uuid)', 'execute')
    and not has_function_privilege('anon', 'public.get_session_location(uuid)', 'execute')
    and has_function_privilege('authenticated', 'public.get_course_day_records(uuid, date)', 'execute')
    and not has_function_privilege('anon', 'public.get_course_day_records(uuid, date)', 'execute'),
    null);

  raise exception E'TEST REPORT (everything rolled back):%', report;
end $$;

rollback;
