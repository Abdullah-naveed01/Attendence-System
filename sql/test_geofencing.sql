-- =====================================================================
-- TEST for geofencing.sql   (rolls back - NOTHING IS KEPT)
-- Run AFTER geofencing.sql.
-- The DO block ENDS WITH AN ERROR ON PURPOSE: that undoes everything it
-- did, and the error message is the report (PASS / FAIL per step).
--
-- Teacher location T = 31.5204, 74.3587. 0.00027 deg latitude = 30 m,
-- 0.0045 deg = 500 m. Temporary courses ZZ-GEO (teacher ashfaq, slot
-- now) and ZZ-GEO2 (no slot, started by the admin). Users: ashfaq, riaz,
-- admin, student1/2/3. Run before 23:30 Pakistan time.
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

create function pg_temp.row_of(s uuid, c uuid) returns text
language sql as $$
  select coalesce(string_agg(status || '/' || coalesce(device_id, 'no-phone')
                  || '/d=' || coalesce(distance_m::text, 'null'), ','), 'no row')
  from public.attendance where student_id = s and course_id = c;
$$;

do $$
declare
  s1 uuid; s2 uuid; s3 uuid; t_a uuid; t_b uuid; adm uuid; c uuid; c2 uuid;
  pk_now timestamp := now() at time zone 'Asia/Karachi';
  t_lat double precision := 31.5204; t_lng double precision := 74.3587;
  r jsonb; v text; n int; sess uuid; sess2 uuid; tok text; tok2 text;
  report text := '';
begin
  perform pg_temp.act_as_db();
  select id into s1  from profiles where email = 'student1@test.com';
  select id into s2  from profiles where email = 'student2@test.com';
  select id into s3  from profiles where email = 'student3@test.com';
  select id into t_a from profiles where email = 'ashfaq@test.com';
  select id into t_b from profiles where email = 'riaz@test.com';
  select id into adm from profiles where email = 'admin@test.com';
  if s1 is null or s2 is null or s3 is null or t_a is null or t_b is null or adm is null then
    raise exception 'Test users missing. Nothing was changed.';
  end if;

  -- Setup (undone at the end)
  update profiles set device_id = null where id in (s1, s2, s3);
  insert into courses (name, code, semester, teacher_id)
    values ('Geo Test', 'ZZ-GEO', 'TEST', t_a) returning id into c;
  insert into courses (name, code, semester, teacher_id)
    values ('Geo Test 2', 'ZZ-GEO2', 'TEST', t_a) returning id into c2;
  insert into enrollments (student_id, course_id) values (s1, c), (s2, c), (s3, c), (s1, c2);
  insert into timetable (course_id, day_of_week, start_time, end_time)
    values (c, extract(isodow from pk_now)::smallint,
            (pk_now - interval '1 minute')::time,
            least((pk_now + interval '30 minutes')::time, time '23:59:00'));

  -- ===== Structure =====
  select count(*) into n from pg_proc
   where pronamespace = 'public'::regnamespace and proname in ('start_session', 'mark_attendance');
  report := report || pg_temp.chk('S1. exactly ONE start_session and ONE mark_attendance', n = 2, n::text);
  select (select geofence_radius_m from courses where id = c)::text into v;
  report := report || pg_temp.chk('S2. new course radius defaults to 100 m', v = '100', v);
  begin
    update courses set geofence_radius_m = 400 where id = c;
    v := 'allowed';
  exception when check_violation then
    v := 'check_violation';
  end;
  report := report || pg_temp.chk('S3. radius 400 m is refused (50-300 only)', v = 'check_violation', v);

  -- ===== Teacher start =====
  perform pg_temp.act_as(t_a);
  -- (since web_start_no_geofence.sql NO location at all is allowed for the
  --  web app; a partial / broken location is still refused)
  r := public.start_session(c, t_lat, null, 10);
  report := report || pg_temp.chk('T1. teacher start with a PARTIAL location -> LOCATION_REQUIRED',
    r->>'code' = 'LOCATION_REQUIRED', r->>'code');
  r := public.start_session(c, t_lat, t_lng, 150);
  report := report || pg_temp.chk('T2. teacher accuracy 150 m -> LOCATION_INACCURATE',
    r->>'code' = 'LOCATION_INACCURATE', r->>'code');
  r := public.start_session(c, t_lat, t_lng, 10);
  sess := (r->>'session_id')::uuid; tok := r->>'token';
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('T3. teacher start with location -> STARTED, location saved',
    r->>'code' = 'STARTED'
    and (select teacher_lat = t_lat and teacher_lng = t_lng and teacher_accuracy = 10
           from sessions where id = sess), r->>'code');

  -- ===== Student scans =====
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok, 'ZZ-P1', t_lat + 0.00027, t_lng, 15, false);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('1. inside range (30 m) -> MARKED, distance saved',
    r->>'code' = 'MARKED' and pg_temp.row_of(s1, c) like 'present/ZZ-P1/d=30%',
    r->>'code' || ' | ' || pg_temp.row_of(s1, c));

  perform pg_temp.act_as(s2);
  r := public.mark_attendance(tok, 'ZZ-P2', t_lat + 0.0045, t_lng, 15, false);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('2. 500 m away -> OUT_OF_RANGE, nothing saved',
    r->>'code' = 'OUT_OF_RANGE' and (r->>'distance_m')::numeric between 495 and 505
    and pg_temp.row_of(s2, c) = 'no row',
    r::text || ' | ' || pg_temp.row_of(s2, c));
  report := report || pg_temp.chk('2. LOW alert OUT_OF_RANGE with the distance',
    exists (select 1 from audit_logs where session_id = sess and event_type = 'OUT_OF_RANGE'
            and severity = 'low' and account_id = s2 and (details->>'distance_m')::numeric > 495), '');

  perform pg_temp.act_as(s2);
  r := public.mark_attendance(tok, 'ZZ-P2', t_lat, t_lng, 5, true);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('3. mock location -> MOCK_LOCATION, nothing saved',
    r->>'code' = 'MOCK_LOCATION' and pg_temp.row_of(s2, c) = 'no row', r->>'code');
  report := report || pg_temp.chk('3. HIGH alert MOCK_LOCATION',
    exists (select 1 from audit_logs where session_id = sess and event_type = 'MOCK_LOCATION'
            and severity = 'high' and account_id = s2), '');

  perform pg_temp.act_as(s2);
  r := public.mark_attendance(tok, 'ZZ-P2');
  report := report || pg_temp.chk('4. no location -> LOCATION_REQUIRED', r->>'code' = 'LOCATION_REQUIRED', r->>'code');
  r := public.mark_attendance(tok, 'ZZ-P2', t_lat, t_lng, 150, false);
  report := report || pg_temp.chk('5. accuracy 150 m -> LOCATION_INACCURATE', r->>'code' = 'LOCATION_INACCURATE', r->>'code');

  -- Latest-wins still works with location: teacher sets student2 absent, then a valid scan
  perform pg_temp.act_as(t_a);
  r := public.edit_attendance(sess, s2, 'late', null);
  r := public.edit_attendance(sess, s2, 'absent', null);
  perform pg_temp.act_as(s2);
  r := public.mark_attendance(tok, 'ZZ-P2', t_lat - 0.00027, t_lng, 12, false);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('6. absent -> scan in range -> SAME row present (latest wins)',
    r->>'code' = 'MARKED' and pg_temp.row_of(s2, c) like 'present/ZZ-P2/d=30%',
    r->>'code' || ' | ' || pg_temp.row_of(s2, c));

  -- ===== Resume the same day updates the location =====
  perform pg_temp.act_as(t_a);
  r := public.end_session(sess);
  r := public.start_session(c, t_lat + 0.001, t_lng, 8);
  tok := r->>'token';
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('7. end + start again -> SAME session, location updated',
    (r->>'session_id')::uuid = sess and (r->>'resumed')::boolean
    and (select teacher_lat = t_lat + 0.001 and teacher_accuracy = 8 from sessions where id = sess),
    'resumed=' || (r->>'resumed'));

  -- ===== Proxy tests (unchanged rules, students in range) =====
  perform pg_temp.act_as(s3);
  r := public.mark_attendance(tok, 'ZZ-P1', t_lat + 0.001, t_lng, 10, false);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('P1. student3 on student1''s phone (student1 present) -> blocked',
    r->>'code' = 'DEVICE_MULTI_STUDENT' and pg_temp.row_of(s3, c) = 'no row', r->>'code');

  perform pg_temp.act_as(t_a);
  r := public.edit_attendance(sess, s1, 'absent', 'test');
  perform pg_temp.act_as(adm);
  r := public.reset_device(s1);
  perform pg_temp.act_as(s3);
  r := public.mark_attendance(tok, 'ZZ-P1', t_lat + 0.001, t_lng, 10, false);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('P2. student1 absent + phone reset -> student3 on that phone MARKED',
    r->>'code' = 'MARKED' and pg_temp.row_of(s3, c) like 'present/ZZ-P1/%'
    and pg_temp.row_of(s1, c) like 'absent/ZZ-P1/%',
    r->>'code' || ' | s3=' || pg_temp.row_of(s3, c) || ' s1=' || pg_temp.row_of(s1, c));

  perform pg_temp.act_as(s2);
  r := public.mark_attendance(tok, 'ZZ-P1', t_lat + 0.001, t_lng, 10, false);
  report := report || pg_temp.chk('P3. student2 on that phone while student3 present -> blocked',
    r->>'code' in ('ALREADY_MARKED', 'DEVICE_MULTI_STUDENT'), r->>'code');

  perform pg_temp.act_as(t_a);
  select count(*) into n from audit_logs
   where session_id = sess and event_type in ('OUT_OF_RANGE', 'MOCK_LOCATION', 'DEVICE_MULTI_STUDENT');
  report := report || pg_temp.chk('P4. course teacher sees the alerts', n >= 3, n::text);
  perform pg_temp.act_as(adm);
  select count(*) into n from audit_logs;
  report := report || pg_temp.chk('P5. ADMIN sees no alert at all', n = 0, n::text);
  perform pg_temp.act_as(t_b);
  select count(*) into n from audit_logs where session_id = sess;
  report := report || pg_temp.chk('P6. other teacher sees none', n = 0, n::text);

  -- ===== Admin session without location -> no geofence =====
  perform pg_temp.act_as(adm);
  r := public.start_session(c2);
  sess2 := (r->>'session_id')::uuid; tok2 := r->>'token';
  perform pg_temp.act_as(s1);
  -- (student1's phone was reset in P2 and phone ZZ-P1 now belongs to
  --  student3, so student1 uses a new phone here)
  r := public.mark_attendance(tok2, 'ZZ-P1B');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('A1. admin starts WITHOUT location -> STARTED, no location saved',
    (select teacher_lat is null from sessions where id = sess2), '');
  report := report || pg_temp.chk('A2. scan in that session without location -> MARKED (no geofence)',
    r->>'code' = 'MARKED' and pg_temp.row_of(s1, c2) = 'present/ZZ-P1B/d=null',
    r->>'code' || ' | ' || pg_temp.row_of(s1, c2));

  -- ===== Internal helper =====
  perform pg_temp.act_as(s1);
  begin
    perform public.geo_distance_m(0, 0, 0, 0);
    v := 'allowed';
  exception when insufficient_privilege then
    v := 'permission denied';
  end;
  report := report || pg_temp.chk('H1. app cannot call geo_distance_m', v = 'permission denied', v);

  raise exception E'TEST REPORT (everything was rolled back)\nFAIL count: %\n%',
    (length(report) - length(replace(report, 'FAIL  ', ''))) / length('FAIL  '),
    report;
end $$;

rollback;
