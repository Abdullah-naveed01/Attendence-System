-- =====================================================================
-- TEST for bulk_attendance.sql   (NOTHING IS KEPT)
-- Runs inside BEGIN ... ROLLBACK. The DO block also ENDS WITH AN ERROR
-- ON PURPOSE: the error message is the report (PASS / FAIL per step).
-- Temporary courses ZZ-TEST (main), ZZ-TEST2 (another course, class
-- running), ZZ-TEST3 (auto card marked "Class not held").
-- Teacher ashfaq, other teacher riaz, admin, student1 / 2 / 3.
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

-- Every attendance row NOT in the main session (to prove it is untouched)
create function pg_temp.others(p_session uuid) returns text
language sql as $$
  select coalesce(string_agg(a.id || ':' || a.status || ':' || coalesce(a.edited_at::text, '-'),
                             ',' order by a.id), '')
  from public.attendance a where a.session_id <> p_session;
$$;

do $$
declare
  s1 uuid; s2 uuid; s3 uuid; t_a uuid; t_r uuid; adm uuid;
  c uuid; c2 uuid; c3 uuid;
  sess uuid; sess_old uuid; sess2 uuid; card uuid;
  r jsonb; n int; v text; before_others text; before_main text;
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
  insert into enrollments (student_id, course_id) values
    (s1, c), (s2, c), (s3, c), (s1, c2), (s1, c3);

  -- ZZ-TEST: today's class (ended) + yesterday's class
  insert into sessions (course_id, started_at, ended_at, is_active)
    values (c, now() - interval '20 minutes', now() - interval '1 minute', false)
    returning id into sess;
  insert into sessions (course_id, started_at, ended_at, is_active)
    values (c, now() - interval '1 day', now() - interval '1 day' + interval '1 hour', false)
    returning id into sess_old;
  -- ZZ-TEST2: class running now
  insert into sessions (course_id, started_at, is_active)
    values (c2, now() - interval '5 minutes', true) returning id into sess2;
  -- ZZ-TEST3: auto card marked "Class not held"
  insert into sessions (course_id, started_at, ended_at, is_active, auto_created, not_held)
    values (c3, now() - interval '20 minutes', now() - interval '1 minute', false, true, true)
    returning id into card;

  -- Existing rows: s3 scanned today (QR, phone ZZ-D3);
  -- s1 present yesterday; s1 present in ZZ-TEST2
  insert into attendance (session_id, student_id, course_id, device_id, method, status)
  values (sess,     s3, c,  'ZZ-D3', 'qr', 'present'),
         (sess_old, s1, c,  'ZZ-D1', 'qr', 'present'),
         (sess2,    s1, c2, 'ZZ-D1', 'qr', 'present');

  before_others := pg_temp.others(sess);

  -- 1. Refused for another teacher and for students (nothing saved)
  perform pg_temp.act_as(t_r);
  r := public.bulk_set_attendance(sess, array[s1, s2], 'absent', null);
  report := report || pg_temp.chk('1. other teacher -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as(s1);
  r := public.bulk_set_attendance(sess, array[s1, s2], 'present', null);
  report := report || pg_temp.chk('1. student -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as_db();
  select count(*) into n from attendance where session_id = sess;
  report := report || pg_temp.chk('1. nothing saved (still 1 row)', n = 1, n::text);

  -- 2. Wrong input
  perform pg_temp.act_as(t_a);
  r := public.bulk_set_attendance(sess, array[s1], 'maybe', null);
  report := report || pg_temp.chk('2. bad status -> INVALID_STATUS',
    r->>'code' = 'INVALID_STATUS', r->>'code');
  r := public.bulk_set_attendance(sess, array[]::uuid[], 'present', null);
  report := report || pg_temp.chk('2. empty list -> NO_STUDENTS',
    r->>'code' = 'NO_STUDENTS', r->>'code');
  r := public.bulk_set_attendance(gen_random_uuid(), array[s1], 'present', null);
  report := report || pg_temp.chk('2. unknown session -> NOT_FOUND',
    r->>'code' = 'NOT_FOUND', r->>'code');

  -- 3. One student not enrolled -> NOTHING saved (all or nothing)
  r := public.bulk_set_attendance(sess, array[s1, t_r], 'present', null);
  perform pg_temp.act_as_db();
  select count(*) into n from attendance where session_id = sess;
  report := report || pg_temp.chk('3. one not enrolled -> NOT_ENROLLED, nothing saved',
    r->>'code' = 'NOT_ENROLLED' and n = 1, r->>'code' || ' rows=' || n);

  -- 4. Course teacher: s1 + s2 (not marked) -> present, s1 sent twice
  perform pg_temp.act_as(t_a);
  r := public.bulk_set_attendance(sess, array[s1, s2, s1], 'present', 'roll call');
  report := report || pg_temp.chk('4. teacher bulk present -> SAVED, count 2',
    r->>'code' = 'SAVED' and (r->>'count')::int = 2, r::text);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('4. one manual row each, edited_by/edited_at/reason filled',
    (select count(*) = 2
            and bool_and(status = 'present' and method = 'manual' and edited_by = t_a
                         and edited_at is not null and edit_reason = 'roll call')
       from attendance where session_id = sess and student_id in (s1, s2)),
    null);

  -- 5. Latest action wins: same rows are updated, never a second row
  perform pg_temp.act_as(t_a);
  r := public.bulk_set_attendance(sess, array[s1, s2, s3], 'late', null);
  perform pg_temp.act_as_db();
  select count(*) into n from attendance where session_id = sess;
  report := report || pg_temp.chk('5. bulk late for 3 -> SAVED, still 3 rows, all late',
    r->>'code' = 'SAVED' and n = 3
    and (select bool_and(status = 'late') from attendance where session_id = sess),
    r->>'code' || ' rows=' || n);
  report := report || pg_temp.chk('5. scanned row (s3) keeps method qr + phone, edited_by set',
    (select method = 'qr' and device_id = 'ZZ-D3' and edited_by = t_a
       from attendance where session_id = sess and student_id = s3),
    null);

  -- 6. Admin is allowed too
  perform pg_temp.act_as(adm);
  r := public.bulk_set_attendance(sess, array[s2], 'excused', 'medical');
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('6. admin bulk excused -> SAVED, edited_by = admin',
    r->>'code' = 'SAVED'
    and (select status = 'excused' and edited_by = adm
           from attendance where session_id = sess and student_id = s2),
    r->>'code');

  -- 7. Other sessions untouched (yesterday's class, another course)
  report := report || pg_temp.chk('7. rows of other sessions unchanged',
    pg_temp.others(sess) = before_others, null);

  -- 8. "Class not held" card -> refused, nothing saved
  perform pg_temp.act_as(t_a);
  r := public.bulk_set_attendance(card, array[s1], 'present', null);
  perform pg_temp.act_as_db();
  select count(*) into n from attendance where session_id = card;
  report := report || pg_temp.chk('8. not-held class -> CLASS_NOT_HELD, no rows',
    r->>'code' = 'CLASS_NOT_HELD' and n = 0, r->>'code' || ' rows=' || n);

  -- 9. mark_remaining_present
  --    ZZ-TEST2: running -> refused; then the class ends -> nobody left
  --    (s1 already present), so count 0
  perform pg_temp.act_as(t_a);
  r := public.mark_remaining_present(sess2);
  report := report || pg_temp.chk('9. class running -> SESSION_IS_ACTIVE',
    r->>'code' = 'SESSION_IS_ACTIVE', r->>'code');
  r := public.mark_remaining_present(card);
  report := report || pg_temp.chk('9. not-held class -> CLASS_NOT_HELD',
    r->>'code' = 'CLASS_NOT_HELD', r->>'code');
  perform pg_temp.act_as(t_r);
  r := public.mark_remaining_present(sess);
  report := report || pg_temp.chk('9. other teacher -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');
  perform pg_temp.act_as(s1);
  r := public.mark_remaining_present(sess);
  report := report || pg_temp.chk('9. student -> NOT_ALLOWED',
    r->>'code' = 'NOT_ALLOWED', r->>'code');

  -- ZZ-TEST: add a 4th student (admin) as "not marked" to fill
  perform pg_temp.act_as_db();
  insert into enrollments (student_id, course_id) values (adm, c);
  select string_agg(student_id || ':' || status, ',' order by student_id) into before_main
    from attendance where session_id = sess;
  perform pg_temp.act_as(t_a);
  r := public.mark_remaining_present(sess);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('9. remaining -> present: only the 1 not-marked student',
    r->>'code' = 'MARKED_PRESENT' and (r->>'count')::int = 1
    and (select status = 'present' and method = 'manual' and edited_by = t_a
           from attendance where session_id = sess and student_id = adm),
    r::text);
  select string_agg(student_id || ':' || status, ',' order by student_id) into v
    from attendance where session_id = sess and student_id <> adm;
  report := report || pg_temp.chk('9. already-marked students not changed',
    v = before_main, v);
  perform pg_temp.act_as(t_a);
  r := public.mark_remaining_present(sess);
  report := report || pg_temp.chk('9. again -> 0', (r->>'count')::int = 0, r::text);
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('9. rows of other sessions still unchanged',
    pg_temp.others(sess) = before_others, null);

  -- 10. mark_remaining_absent still works (unchanged)
  perform pg_temp.act_as(t_a);
  r := public.mark_remaining_absent(sess);
  report := report || pg_temp.chk('10. mark_remaining_absent still there -> 0 left',
    r->>'code' = 'MARKED_ABSENT' and (r->>'count')::int = 0, r::text);

  -- 11. The app (anon) cannot call the new functions
  perform pg_temp.act_as_db();
  report := report || pg_temp.chk('11. anon has no execute on the new functions',
    not has_function_privilege('anon', 'public.bulk_set_attendance(uuid, uuid[], text, text)', 'execute')
    and not has_function_privilege('anon', 'public.mark_remaining_present(uuid)', 'execute')
    and has_function_privilege('authenticated', 'public.bulk_set_attendance(uuid, uuid[], text, text)', 'execute'),
    null);

  raise exception E'TEST REPORT (everything rolled back):%', report;
end $$;

rollback;
