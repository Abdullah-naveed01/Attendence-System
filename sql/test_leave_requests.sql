-- =====================================================================
-- TEST for leave_requests.sql   (NOTHING IS KEPT)
-- Runs inside BEGIN ... ROLLBACK. The DO block ENDS WITH AN ERROR ON
-- PURPOSE: the error message is the report (PASS / FAIL per step).
-- Courses: ZZ-TEST (class every day, today's class already held),
-- ZZ-TEST2 (class only tomorrow's weekday), ZZ-TEST3 (slot today that has
-- ended, no session yet -> auto card), ZZ-TEST4 (auto card "not held").
-- Teacher ashfaq, other teacher riaz, admin, student1 / 2 / 3.
-- The older attendance tests are run separately after this one
-- (test_bulk_attendance, test_not_marked_and_auto_sessions,
-- test_attendance_latest_wins, test_session_one_day_only,
-- test_proxy_absent_device_fix, test_geofencing, test_web_*).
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
  sess uuid; sess_future uuid; card uuid; card4 uuid;
  req uuid; req2 uuid; req_today uuid; req_s2 uuid;
  today date := (now() at time zone 'Asia/Karachi')::date;
  good text := 'Family wedding out of town';
  r jsonb; n int; v text; pend_ta int; pend_tr int;
  report text := '';
begin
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
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course', 'ZZ-TEST', 'TEST', t_a) returning id into c;
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course 2', 'ZZ-TEST2', 'TEST', t_a) returning id into c2;
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course 3', 'ZZ-TEST3', 'TEST', t_a) returning id into c3;
  insert into courses (name, code, semester, teacher_id)
    values ('Test Course 4', 'ZZ-TEST4', 'TEST', t_a) returning id into c4;
  insert into enrollments (student_id, course_id) values
    (s1, c), (s2, c), (s1, c2), (s1, c3), (s1, c4);
  -- ZZ-TEST: a class every day of the week
  insert into timetable (course_id, day_of_week, start_time, end_time)
    select c, d, '08:00', '09:00' from generate_series(1, 7) d;
  -- ZZ-TEST2: only on tomorrow's weekday
  insert into timetable (course_id, day_of_week, start_time, end_time)
    values (c2, extract(isodow from today + 1), '08:00', '09:00');
  -- ZZ-TEST3: today, already ended (00:00-00:01)
  insert into timetable (course_id, day_of_week, start_time, end_time)
    values (c3, extract(isodow from today), '00:00', '00:01');
  -- ZZ-TEST: today's class held; s2 scanned (present)
  insert into sessions (course_id, started_at, ended_at, is_active)
    values (c, now() - interval '20 minutes', now() - interval '1 minute', false)
    returning id into sess;
  insert into attendance (session_id, student_id, course_id, device_id, method, status)
    values (sess, s2, c, 'ZZ-D2', 'qr', 'present');
  -- ZZ-TEST4: auto card marked "not held"
  insert into sessions (course_id, started_at, ended_at, is_active, auto_created, not_held)
    values (c4, now() - interval '20 minutes', now() - interval '1 minute', false, true, true)
    returning id into card4;

  -- Pending counts before the test (real requests may already exist)
  perform pg_temp.act_as(t_a);
  select public.count_pending_leave_requests() into pend_ta;
  perform pg_temp.act_as(t_r);
  select public.count_pending_leave_requests() into pend_tr;

  -- 1. Input checks (student1)
  perform pg_temp.act_as(s1);
  r := public.submit_leave_request(c, today + 2, 'too short');
  report := report || pg_temp.chk('1. reason 9 chars -> INVALID_REASON', r->>'code' = 'INVALID_REASON', r->>'code');
  r := public.submit_leave_request(c, today + 2, repeat('x', 301));
  report := report || pg_temp.chk('1. reason 301 chars -> INVALID_REASON', r->>'code' = 'INVALID_REASON', r->>'code');
  r := public.submit_leave_request(c, today + 2, '          ');
  report := report || pg_temp.chk('1. blank reason -> INVALID_REASON', r->>'code' = 'INVALID_REASON', r->>'code');
  r := public.submit_leave_request(c, today - 4, good);
  report := report || pg_temp.chk('1. 4 days ago -> INVALID_DATE', r->>'code' = 'INVALID_DATE', r->>'code');
  r := public.submit_leave_request(c, today + 15, good);
  report := report || pg_temp.chk('1. 15 days ahead -> INVALID_DATE', r->>'code' = 'INVALID_DATE', r->>'code');
  r := public.submit_leave_request(c2, today, good);
  report := report || pg_temp.chk('1. no class that day -> NO_CLASS_ON_DATE', r->>'code' = 'NO_CLASS_ON_DATE', r->>'code');
  perform pg_temp.act_as(s3);
  r := public.submit_leave_request(c, today + 2, good);
  report := report || pg_temp.chk('1. not enrolled -> NOT_ENROLLED', r->>'code' = 'NOT_ENROLLED', r->>'code');
  perform pg_temp.act_as(t_a);
  r := public.submit_leave_request(c, today + 2, good);
  report := report || pg_temp.chk('1. teacher -> NOT_STUDENT', r->>'code' = 'NOT_STUDENT', r->>'code');

  -- 2. Valid dates at both limits + duplicate
  perform pg_temp.act_as(s1);
  r := public.submit_leave_request(c, today - 3, good);
  report := report || pg_temp.chk('2. 3 days ago -> CREATED', r->>'code' = 'CREATED', r->>'code');
  r := public.submit_leave_request(c, today + 14, good);
  report := report || pg_temp.chk('2. 14 days ahead -> CREATED', r->>'code' = 'CREATED', r->>'code');
  r := public.submit_leave_request(c2, today + 1, good);
  report := report || pg_temp.chk('2. class day of ZZ-TEST2 -> CREATED', r->>'code' = 'CREATED', r->>'code');
  r := public.submit_leave_request(c, today + 2, '  ' || good || '  ');
  req := (r->>'id')::uuid;
  report := report || pg_temp.chk('2. today+2 -> CREATED', r->>'code' = 'CREATED', r->>'code');
  r := public.submit_leave_request(c, today + 2, good);
  report := report || pg_temp.chk('2. same course+date again -> DUPLICATE', r->>'code' = 'DUPLICATE', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('2. saved pending, reason trimmed',
    (select status = 'pending' and reason = good from leave_requests where id = req), null);

  -- 3. Who sees what
  perform pg_temp.act_as(s1);
  select count(*) into n from public.get_my_leave_requests();
  report := report || pg_temp.chk('3. student1 sees own 4', n = 4, n::text);
  perform pg_temp.act_as(s2);
  select count(*) into n from public.get_my_leave_requests();
  report := report || pg_temp.chk('3. student2 sees 0 (function)', n = 0, n::text);
  select count(*) into n from public.leave_requests;
  report := report || pg_temp.chk('3. student2 sees 0 (table, RLS)', n = 0, n::text);
  perform pg_temp.act_as(t_a);
  select count(*) into n from public.get_leave_requests() g where g.course_id in (c, c2);
  report := report || pg_temp.chk('3. course teacher sees 4', n = 4, n::text);
  select public.count_pending_leave_requests() - pend_ta into n;
  report := report || pg_temp.chk('3. teacher badge +4', n = 4, n::text);
  perform pg_temp.act_as(t_r);
  select count(*) into n from public.get_leave_requests() g where g.course_id in (c, c2);
  report := report || pg_temp.chk('3. other teacher sees 0', n = 0, n::text);
  select count(*) into n from public.leave_requests where course_id in (c, c2);
  report := report || pg_temp.chk('3. other teacher table 0 (RLS)', n = 0, n::text);
  select public.count_pending_leave_requests() - pend_tr into n;
  report := report || pg_temp.chk('3. other teacher badge unchanged', n = 0, n::text);
  perform pg_temp.act_as(adm);
  select count(*) into n from public.get_leave_requests() g where g.course_id in (c, c2);
  report := report || pg_temp.chk('3. admin sees 4', n = 4, n::text);

  -- 4. No direct writes from the app
  perform pg_temp.act_as(s1);
  begin
    insert into public.leave_requests (student_id, course_id, date, reason)
      values (s1, c, today + 5, good);
    v := 'inserted';
  exception when insufficient_privilege then v := 'denied';
  end;
  report := report || pg_temp.chk('4. student direct insert denied', v = 'denied', v);
  perform pg_temp.act_as(t_a);
  begin
    update public.leave_requests set status = 'approved' where id = req;
    v := 'updated';
  exception when insufficient_privilege then v := 'denied';
  end;
  report := report || pg_temp.chk('4. teacher direct update denied', v = 'denied', v);

  -- 5. Cancel
  perform pg_temp.act_as(s2);
  r := public.cancel_leave_request(req);
  report := report || pg_temp.chk('5. other student cancel -> NOT_FOUND', r->>'code' = 'NOT_FOUND', r->>'code');
  perform pg_temp.act_as(s1);
  r := public.cancel_leave_request(req);
  report := report || pg_temp.chk('5. own pending -> CANCELLED', r->>'code' = 'CANCELLED', r->>'code');
  r := public.cancel_leave_request(req);
  report := report || pg_temp.chk('5. again -> NOT_PENDING', r->>'code' = 'NOT_PENDING', r->>'code');
  r := public.submit_leave_request(c, today + 2, good);
  req := (r->>'id')::uuid;
  report := report || pg_temp.chk('5. new request after cancel -> CREATED', r->>'code' = 'CREATED', r->>'code');

  -- 6. Review permissions + reject
  perform pg_temp.act_as(t_r);
  r := public.review_leave_request(req, true, null);
  report := report || pg_temp.chk('6. other teacher -> NOT_ALLOWED', r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as(s1);
  r := public.review_leave_request(req, true, null);
  report := report || pg_temp.chk('6. student -> NOT_ALLOWED', r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as(t_a);
  r := public.review_leave_request(req, false, repeat('c', 301));
  report := report || pg_temp.chk('6. comment 301 -> INVALID_COMMENT', r->>'code' = 'INVALID_COMMENT', r->>'code');
  r := public.review_leave_request(req, false, '  Please attend, test day  ');
  report := report || pg_temp.chk('6. reject -> REJECTED', r->>'code' = 'REJECTED', r->>'code');
  r := public.review_leave_request(req, true, null);
  report := report || pg_temp.chk('6. review again -> NOT_PENDING', r->>'code' = 'NOT_PENDING', r->>'code');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('6. rejected row: comment trimmed, reviewer + time',
    (select status = 'rejected' and teacher_comment = 'Please attend, test day'
            and reviewed_by = t_a and reviewed_at is not null
       from leave_requests where id = req), null);

  -- 7. Approve a future date (no class yet) -> WAITING, no attendance
  perform pg_temp.act_as(s1);
  r := public.submit_leave_request(c, today + 2, good);
  req := (r->>'id')::uuid;
  report := report || pg_temp.chk('7. request after reject -> CREATED', r->>'code' = 'CREATED', r->>'code');
  perform pg_temp.act_as(t_a);
  r := public.review_leave_request(req, true, null);
  report := report || pg_temp.chk('7. approve future -> APPROVED / WAITING',
    r->>'code' = 'APPROVED' and r->>'attendance' = 'WAITING', r::text);
  perform pg_temp.act_as(s1);
  r := public.submit_leave_request(c, today + 2, good);
  report := report || pg_temp.chk('7. approved blocks a new one -> DUPLICATE', r->>'code' = 'DUPLICATE', r->>'code');
  r := public.cancel_leave_request(req);
  report := report || pg_temp.chk('7. cannot cancel approved -> NOT_PENDING', r->>'code' = 'NOT_PENDING', r->>'code');

  -- 8. The class happens later -> excused row added by the trigger
  perform pg_temp.act_as_db();
  insert into sessions (course_id, started_at, is_active)
    values (c, now() + interval '2 days', true) returning id into sess_future;
  report := report || pg_temp.chk('8. class created -> student1 excused, edited_by teacher, reason',
    (select count(*) = 1
            and bool_and(status = 'excused' and method = 'manual' and device_id is null
                         and edited_by = t_a and edited_at is not null
                         and edit_reason = 'Leave approved')
       from attendance where session_id = sess_future and student_id = s1), null);
  select count(*) into n from attendance where session_id = sess_future;
  report := report || pg_temp.chk('8. nobody else gets a row', n = 1, n::text);

  -- 9. Approve for a class that already happened
  --    s1 not marked -> CREATED (excused)
  --    s3 absent     -> UPDATED (excused, same row)
  --    s2 present    -> KEPT (stays present, row untouched)
  perform pg_temp.act_as_db();
  insert into enrollments (student_id, course_id) values (s3, c);
  insert into attendance (session_id, student_id, course_id, device_id, method,
                          status, edited_by, edited_at, edit_reason)
    values (sess, s3, c, null, 'manual', 'absent', t_a, now() - interval '5 minutes', 'roll call');
  select string_agg(a::text, '') into v from attendance a where session_id = sess and student_id = s2;

  perform pg_temp.act_as(s1);
  r := public.submit_leave_request(c, today, good);
  req_today := (r->>'id')::uuid;
  perform pg_temp.act_as(s2);
  r := public.submit_leave_request(c, today, good);
  req_s2 := (r->>'id')::uuid;
  perform pg_temp.act_as(s3);
  r := public.submit_leave_request(c, today, good);
  req2 := (r->>'id')::uuid;

  perform pg_temp.act_as(t_a);
  r := public.review_leave_request(req_today, true, 'Get well soon');
  report := report || pg_temp.chk('9. not marked -> APPROVED / CREATED',
    r->>'code' = 'APPROVED' and r->>'attendance' = 'CREATED', r::text);
  r := public.review_leave_request(req2, true, null);
  report := report || pg_temp.chk('9. absent -> APPROVED / UPDATED',
    r->>'code' = 'APPROVED' and r->>'attendance' = 'UPDATED', r::text);
  r := public.review_leave_request(req_s2, true, null);
  report := report || pg_temp.chk('9. present -> APPROVED / KEPT (current_status present)',
    r->>'code' = 'APPROVED' and r->>'attendance' = 'KEPT'
    and r->>'current_status' = 'present', r::text);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('9. s1 + s3 excused, reason Leave approved, edited_by teacher',
    (select count(*) = 2 and bool_and(status = 'excused' and edit_reason = 'Leave approved'
                                      and edited_by = t_a)
       from attendance where session_id = sess and student_id in (s1, s3)), null);
  report := report || pg_temp.chk('9. s3 still one row (updated, not added)',
    (select count(*) = 1 from attendance where session_id = sess and student_id = s3), null);
  report := report || pg_temp.chk('9. s2 present row completely unchanged',
    (select string_agg(a::text, '') from attendance a
      where session_id = sess and student_id = s2) = v, null);
  report := report || pg_temp.chk('9. request of s2 is still approved',
    (select status = 'approved' from leave_requests where id = req_s2), null);
  -- latest action wins: the teacher can still change an excused row
  perform pg_temp.act_as(t_a);
  r := public.edit_attendance(sess, s1, 'present', 'came after all');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('9. later teacher edit wins (present), still one row',
    r->>'code' = 'UPDATED'
    and (select count(*) = 1 and bool_and(status = 'present')
           from attendance where session_id = sess and student_id = s1), r->>'code');

  -- 10. Auto card: approved before the card exists -> applied when created
  perform pg_temp.act_as(s1);
  r := public.submit_leave_request(c3, today, good);
  req2 := (r->>'id')::uuid;
  perform pg_temp.act_as(t_a);
  r := public.review_leave_request(req2, true, null);
  report := report || pg_temp.chk('10. approve before auto card -> WAITING',
    r->>'attendance' = 'WAITING', r::text);
  perform pg_temp.act_as_db();
  perform public.create_auto_sessions(now());
  select id into card from sessions where course_id = c3 and auto_created;
  report := report || pg_temp.chk('10. auto card created -> student1 excused',
    card is not null
    and (select status = 'excused' and edit_reason = 'Leave approved'
           from attendance where session_id = card and student_id = s1), card::text);

  -- 11. "Class not held" card: approve -> not applied; undo -> applied
  perform pg_temp.act_as(s1);
  r := public.submit_leave_request(c4, today, good);
  req2 := (r->>'id')::uuid;
  report := report || pg_temp.chk('11. class day from session (no timetable) -> CREATED',
    r->>'code' = 'CREATED', r->>'code');
  perform pg_temp.act_as(t_a);
  r := public.review_leave_request(req2, true, null);
  report := report || pg_temp.chk('11. not held -> APPROVED / CLASS_NOT_HELD',
    r->>'code' = 'APPROVED' and r->>'attendance' = 'CLASS_NOT_HELD', r::text);
  perform pg_temp.act_as_db();
  select count(*) into n from attendance where session_id = card4;
  report := report || pg_temp.chk('11. no row while not held', n = 0, n::text);
  perform pg_temp.act_as(t_a);
  r := public.set_class_not_held(card4, false);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('11. undo not held -> student1 excused (new row)',
    (select status = 'excused' from attendance where session_id = card4 and student_id = s1),
    r->>'code');

  -- 12a. Trigger rules for existing rows (undo "not held" again on ZZ-TEST4):
  --      absent -> excused (same row); late -> stays late
  perform pg_temp.act_as_db();
  insert into enrollments (student_id, course_id) values (s2, c4), (s3, c4);
  insert into leave_requests (student_id, course_id, date, reason, status, reviewed_by, reviewed_at)
    values (s2, c4, today, good, 'approved', t_a, now()),
           (s3, c4, today, good, 'approved', t_a, now());
  update sessions set not_held = true where id = card4;
  insert into attendance (session_id, student_id, course_id, device_id, method, status)
    values (card4, s2, c4, null, 'manual', 'absent'),
           (card4, s3, c4, null, 'manual', 'late');
  update sessions set not_held = false where id = card4;
  report := report || pg_temp.chk('12a. trigger: absent -> excused, edited_by + reason',
    (select status = 'excused' and edited_by = t_a and edit_reason = 'Leave approved'
       from attendance where session_id = card4 and student_id = s2), null);
  report := report || pg_temp.chk('12a. trigger: late stays late, not edited',
    (select status = 'late' and edited_by is null
       from attendance where session_id = card4 and student_id = s3), null);
  report := report || pg_temp.chk('12a. trigger: student1 excused row unchanged (one row)',
    (select count(*) = 1 and bool_and(status = 'excused')
       from attendance where session_id = card4 and student_id = s1), null);

  -- 12. Admin can review
  perform pg_temp.act_as(s2);
  r := public.submit_leave_request(c, today + 1, good);
  req2 := (r->>'id')::uuid;
  perform pg_temp.act_as(adm);
  r := public.review_leave_request(req2, true, 'ok');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('12. admin approve -> APPROVED, reviewed_by admin',
    r->>'code' = 'APPROVED'
    and (select reviewed_by = adm from leave_requests where id = req2), r->>'code');

  -- 13. Order for the teacher: pending first
  perform pg_temp.act_as(t_a);
  select string_agg(g.status, ',') into v
  from (select status from public.get_leave_requests() where course_id in (c, c2, c3, c4)) g;
  report := report || pg_temp.chk('13. pending rows come first',
    v ~ '^(pending,)*pending(,(approved|rejected|cancelled))*$', v);

  -- 14. Permissions and RLS
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('14. anon cannot execute, authenticated can',
    not has_function_privilege('anon', 'public.submit_leave_request(uuid, date, text)', 'execute')
    and not has_function_privilege('anon', 'public.review_leave_request(uuid, boolean, text)', 'execute')
    and not has_function_privilege('anon', 'public.get_leave_requests()', 'execute')
    and has_function_privilege('authenticated', 'public.submit_leave_request(uuid, date, text)', 'execute')
    and has_function_privilege('authenticated', 'public.cancel_leave_request(uuid)', 'execute')
    and has_function_privilege('authenticated', 'public.count_pending_leave_requests()', 'execute')
    and not has_function_privilege('authenticated', 'public.apply_approved_leaves()', 'execute'),
    null);
  report := report || pg_temp.chk('14. RLS on, app has only SELECT',
    (select relrowsecurity from pg_class where oid = 'public.leave_requests'::regclass)
    and has_table_privilege('authenticated', 'public.leave_requests', 'select')
    and not has_table_privilege('authenticated', 'public.leave_requests', 'insert')
    and not has_table_privilege('authenticated', 'public.leave_requests', 'update')
    and not has_table_privilege('authenticated', 'public.leave_requests', 'delete')
    and not has_table_privilege('anon', 'public.leave_requests', 'select'),
    null);

  raise exception E'TEST REPORT (everything rolled back):%', report;
end $$;

rollback;
