-- =====================================================================
-- TEST for admin_students.sql (admin_delete_student) and
-- last_attendance_info.sql (get_my_last_attendance)   (NOTHING IS KEPT)
-- Runs inside BEGIN ... ROLLBACK. The DO block ENDS WITH AN ERROR ON
-- PURPOSE: the error message is the report (PASS / FAIL per step).
-- A temporary login + student "ZZ Delete Test" is created (as a signup
-- would: the trigger makes the profile) and deleted again.
-- Temporary courses ZZ-TEST (ashfaq) and ZZ-TEST2 (riaz), each with a
-- slot open right now. Run before 23:30 Pakistan time.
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

-- Like the Edge Function: the service_role (no user)
create function pg_temp.act_as_service() returns void
language plpgsql as $$
begin
  perform pg_temp.act_as_db();
  perform set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
  perform set_config('role', 'service_role', true);
end $$;

create function pg_temp.chk(p_step text, p_ok boolean, p_got text)
returns text language sql as $$
  select E'\n' || case when coalesce(p_ok, false) then 'PASS  ' else 'FAIL  ' end
         || p_step || '   [' || coalesce(p_got, 'null') || ']';
$$;

do $$
declare
  s1 uuid; s2 uuid; t_a uuid; t_r uuid; adm uuid; zz uuid := gen_random_uuid();
  c uuid; c2 uuid; sess uuid; sess2 uuid; tok text; tok2 text; alert uuid;
  pk_now timestamp := now() at time zone 'Asia/Karachi';
  r jsonb; n int; v text; ok boolean; s1_rows_before int;
  rec record; name_a text; name_r text; scan_time timestamptz;
  report text := '';
begin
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
  -- A new login account, like a signup: the trigger creates the profile
  insert into auth.users (id, email, aud, role, raw_user_meta_data)
    values (zz, 'zz-delete-test@test.com', 'authenticated', 'authenticated',
            '{"full_name": "ZZ Delete Test"}'::jsonb);
  report := report || pg_temp.chk('0. signup trigger made a student profile',
    (select role = 'student' and full_name = 'ZZ Delete Test' from profiles where id = zz), null);

  insert into courses (name, code, semester, teacher_id)
    values ('Test Course', 'ZZ-TEST', 'TEST', t_a) returning id into c;
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course 2', 'ZZ-TEST2', 'TEST', t_r) returning id into c2;
  insert into enrollments (student_id, course_id) values
    (zz, c), (s1, c), (s2, c), (s1, c2);
  insert into timetable (course_id, day_of_week, start_time, end_time)
    select x, extract(isodow from pk_now)::smallint,
           (pk_now - interval '1 minute')::time,
           least((pk_now + interval '30 minutes')::time, time '23:59:00')
    from unnest(array[c, c2]) x;

  perform pg_temp.act_as(t_a);
  r := public.start_session(c, 31.5204, 74.3587, 10);
  sess := (r->>'session_id')::uuid; tok := r->>'token';
  perform pg_temp.act_as(t_r);
  r := public.start_session(c2, 31.5204, 74.3587, 10);
  sess2 := (r->>'session_id')::uuid; tok2 := r->>'token';

  -- The test student scans (attendance + phone bound) and asks for leave
  perform pg_temp.act_as(zz);
  r := public.mark_attendance(tok, 'ZZ-DEL-PHONE', 31.5204, 74.3587, 10, false);
  report := report || pg_temp.chk('0. test student scans -> MARKED', r->>'code' = 'MARKED', r->>'code');
  r := public.submit_leave_request(c, (now() at time zone 'Asia/Karachi')::date + 7, 'Test leave for the delete test');
  perform pg_temp.act_as_db();
  -- An alert that names the test student (must be KEPT after the delete)
  insert into audit_logs (event_type, severity, session_id, course_id, account_id, device_owner_id, device_id)
    values ('DEVICE_MULTI_STUDENT', 'high', sess, c, zz, zz, 'ZZ-DEL-PHONE')
    returning id into alert;
  report := report || pg_temp.chk('0. setup: 1 attendance, 1 enrollment, 1 leave request',
    (select count(*) from attendance where student_id = zz) = 1
    and (select count(*) from enrollments where student_id = zz) = 1
    and (select count(*) from leave_requests where student_id = zz) = 1, null);

  -- =========================== A. Delete student ===========================

  -- A1. App users cannot call it (only the Edge Function = service_role)
  perform pg_temp.act_as(adm);
  begin
    r := public.admin_delete_student(zz); v := 'allowed';
  exception when insufficient_privilege then v := 'permission denied';
  end;
  report := report || pg_temp.chk('A1. admin from the app (authenticated) cannot call it',
    v = 'permission denied', v);
  perform pg_temp.act_as_db();
  perform set_config('role', 'anon', true);
  begin
    r := public.admin_delete_student(zz); v := 'allowed';
  exception when insufficient_privilege then v := 'permission denied';
  end;
  report := report || pg_temp.chk('A1. anon cannot call it', v = 'permission denied', v);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('A1. nothing deleted by the refused calls',
    exists (select 1 from profiles where id = zz), null);

  -- A2. Wrong targets are refused, nothing deleted
  perform pg_temp.act_as_service();
  r := public.admin_delete_student(t_a);
  report := report || pg_temp.chk('A2. a teacher -> NOT_A_STUDENT', r->>'code' = 'NOT_A_STUDENT', r->>'code');
  r := public.admin_delete_student(adm);
  report := report || pg_temp.chk('A2. the admin -> NOT_A_STUDENT', r->>'code' = 'NOT_A_STUDENT', r->>'code');
  r := public.admin_delete_student(gen_random_uuid());
  report := report || pg_temp.chk('A2. unknown id -> NOT_FOUND', r->>'code' = 'NOT_FOUND', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('A2. teacher and admin still exist',
    exists (select 1 from profiles where id = t_a) and exists (select 1 from profiles where id = adm), null);

  -- A3. Delete the test student (as the Edge Function does)
  perform pg_temp.act_as_db();
  select count(*) into s1_rows_before from attendance where student_id = s1;
  perform pg_temp.act_as_service();
  r := public.admin_delete_student(zz);
  report := report || pg_temp.chk('A3. delete -> DELETED, attendance_deleted 1',
    r->>'code' = 'DELETED' and (r->>'attendance_deleted')::int = 1, r::text);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('A3. attendance gone',
    not exists (select 1 from attendance where student_id = zz), null);
  report := report || pg_temp.chk('A3. enrollments gone',
    not exists (select 1 from enrollments where student_id = zz), null);
  report := report || pg_temp.chk('A3. leave requests gone (cascade)',
    not exists (select 1 from leave_requests where student_id = zz), null);
  report := report || pg_temp.chk('A3. profile gone',
    not exists (select 1 from profiles where id = zz), null);
  report := report || pg_temp.chk('A3. login account gone (auth.users)',
    not exists (select 1 from auth.users where id = zz), null);
  report := report || pg_temp.chk('A3. alert KEPT, account columns now NULL',
    (select account_id is null and device_owner_id is null and device_id = 'ZZ-DEL-PHONE'
       from audit_logs where id = alert), null);
  report := report || pg_temp.chk('A3. other students untouched (student1 rows, enrollment)',
    (select count(*) from attendance where student_id = s1) = s1_rows_before
    and exists (select 1 from enrollments where student_id = s1 and course_id = c), null);
  report := report || pg_temp.chk('A3. course and session still there',
    exists (select 1 from courses where id = c) and exists (select 1 from sessions where id = sess), null);

  -- A4. Deleting again -> NOT_FOUND
  perform pg_temp.act_as_service();
  r := public.admin_delete_student(zz);
  report := report || pg_temp.chk('A4. delete again -> NOT_FOUND', r->>'code' = 'NOT_FOUND', r->>'code');

  -- ======================= B. get_my_last_attendance =======================

  -- B1. student1 scans ZZ-TEST -> that class, its teacher and the time
  -- (The expected teacher names are read as the database user: a student
  --  may not read teacher profiles under RLS - that is why the function
  --  is SECURITY DEFINER.)
  perform pg_temp.act_as_db();
  select full_name into name_a from profiles where id = t_a;
  select full_name into name_r from profiles where id = t_r;
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok, 'ZZ-PHONE-1', 31.5204, 74.3587, 10, false);
  report := report || pg_temp.chk('B1. student1 scans ZZ-TEST -> MARKED', r->>'code' = 'MARKED', r->>'code');
  select * into rec from public.get_my_last_attendance();
  select marked_at into scan_time from attendance where session_id = sess and student_id = s1;
  report := report || pg_temp.chk('B1. last = ZZ-TEST / Test Course / ashfaq''s name / scan time',
    rec.course_code = 'ZZ-TEST' and rec.course_name = 'Test Course'
    and rec.teacher_name = name_a and rec.marked_at = scan_time,
    rec.course_code || ' / ' || rec.teacher_name || ' / ' || rec.marked_at);

  -- B2. A later scan in another course is returned instead.
  -- (Inside one transaction now() never changes, so the first scan is
  --  moved 1 minute back to make the order clear.)
  perform pg_temp.act_as_db();
  update attendance set marked_at = marked_at - interval '1 minute'
   where session_id = sess and student_id = s1;
  perform pg_temp.act_as(s1);
  r := public.mark_attendance(tok2, 'ZZ-PHONE-1', 31.5204, 74.3587, 10, false);
  report := report || pg_temp.chk('B2. student1 scans ZZ-TEST2 -> MARKED', r->>'code' = 'MARKED', r->>'code');
  select * into rec from public.get_my_last_attendance();
  report := report || pg_temp.chk('B2. last = ZZ-TEST2 with riaz''s name',
    rec.course_code = 'ZZ-TEST2' and rec.teacher_name = name_r,
    rec.course_code || ' / ' || rec.teacher_name);
  select count(*) into n from public.get_my_last_attendance();
  report := report || pg_temp.chk('B2. exactly one row', n = 1, n::text);

  -- B3. Only my own rows: student2 never gets student1's class
  perform pg_temp.act_as(s2);
  select course_code into v from public.get_my_last_attendance();
  report := report || pg_temp.chk('B3. student2 does not see student1''s ZZ scans',
    v is distinct from 'ZZ-TEST2' and v is distinct from 'ZZ-TEST', coalesce(v, 'no rows'));

  -- B4. Who may call it
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('B4. anon cannot execute, authenticated can',
    not has_function_privilege('anon', 'public.get_my_last_attendance()', 'execute')
    and has_function_privilege('authenticated', 'public.get_my_last_attendance()', 'execute'),
    null);
  report := report || pg_temp.chk('A5. admin_delete_student: only service_role can execute',
    not has_function_privilege('anon', 'public.admin_delete_student(uuid)', 'execute')
    and not has_function_privilege('authenticated', 'public.admin_delete_student(uuid)', 'execute')
    and has_function_privilege('service_role', 'public.admin_delete_student(uuid)', 'execute'),
    null);

  raise exception E'TEST REPORT (everything rolled back)\nFAIL count: %\n%',
    (length(report) - length(replace(report, 'FAIL  ', ''))) / length('FAIL  '), report;
end $$;

rollback;
