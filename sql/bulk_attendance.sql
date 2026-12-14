-- =====================================================================
-- BULK ATTENDANCE: fast manual marking for the teacher
-- Run ONCE in the Supabase SQL editor (after not_marked_and_auto_sessions.sql).
-- Test: sql/test_bulk_attendance.sql (rolls back).
--
-- Nothing is dropped or removed. Two NEW functions only:
--   bulk_set_attendance(p_session_id, p_student_ids, p_status, p_reason)
--     One status for many students of one class day, in ONE transaction.
--     It runs edit_attendance for each student, so the rules are exactly
--     the same: only the course teacher or an admin, never for a
--     "Class not held" class, latest action wins (the existing row is
--     updated, never a second row), edited_by / edited_at are filled.
--     All students are checked FIRST: if one is not enrolled, nothing
--     is saved (NOT_ENROLLED).
--   mark_remaining_present(p_session_id)
--     Same as mark_remaining_absent, but the still-not-marked students
--     become present. mark_remaining_absent is kept unchanged.
-- QR scanning, device binding and geofencing are not touched
-- (mark_attendance is unchanged).
-- =====================================================================


-- ---------------------------------------------------------------------
-- 1. bulk_set_attendance
-- ---------------------------------------------------------------------
create or replace function public.bulk_set_attendance(
  p_session_id uuid, p_student_ids uuid[], p_status text, p_reason text default null)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_course   uuid;
  v_not_held boolean;
  v_ids      uuid[];
  v_student  uuid;
  v_result   jsonb;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;
  if p_status is null or p_status not in ('present', 'late', 'absent', 'excused') then
    return jsonb_build_object('ok', false, 'code', 'INVALID_STATUS');
  end if;

  -- Each student once (the app may send the same id twice)
  select array_agg(distinct u.sid) into v_ids
  from unnest(p_student_ids) as u(sid)
  where u.sid is not null;
  if v_ids is null then
    return jsonb_build_object('ok', false, 'code', 'NO_STUDENTS');
  end if;

  select course_id, not_held into v_course, v_not_held
  from sessions where id = p_session_id;
  if v_course is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_FOUND');
  end if;

  -- Only this course's teacher or an admin (never a student)
  if not (public.my_role() = 'admin' or public.teaches_course(v_course)) then
    return jsonb_build_object('ok', false, 'code', 'NOT_ALLOWED');
  end if;

  if v_not_held then
    return jsonb_build_object('ok', false, 'code', 'CLASS_NOT_HELD');
  end if;

  -- Check every student BEFORE saving anything (all or nothing)
  if exists (select 1 from unnest(v_ids) as u(sid)
             where not exists (select 1 from enrollments e
                               where e.course_id = v_course and e.student_id = u.sid)) then
    return jsonb_build_object('ok', false, 'code', 'NOT_ENROLLED');
  end if;

  -- Same rules as one edit: edit_attendance for each student
  foreach v_student in array v_ids loop
    v_result := public.edit_attendance(p_session_id, v_student, p_status, p_reason);
    if (v_result->>'ok')::boolean is not true then
      -- Should never happen (checked above); undo everything just in case
      raise exception 'bulk_set_attendance failed: %', v_result->>'code';
    end if;
  end loop;

  return jsonb_build_object('ok', true, 'code', 'SAVED', 'count', cardinality(v_ids));
end;
$$;

revoke execute on function public.bulk_set_attendance(uuid, uuid[], text, text) from public, anon;
grant  execute on function public.bulk_set_attendance(uuid, uuid[], text, text) to authenticated;


-- ---------------------------------------------------------------------
-- 2. mark_remaining_present: every enrolled student who is still
--    "not marked" on that class day gets a present row.
--    Same rules as mark_remaining_absent (only after the class ended).
-- ---------------------------------------------------------------------
create or replace function public.mark_remaining_present(p_session_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_course   uuid;
  v_day      date;
  v_not_held boolean;
  v_count    integer;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;

  select course_id, (started_at at time zone 'Asia/Karachi')::date, not_held
    into v_course, v_day, v_not_held
  from sessions where id = p_session_id;
  if v_course is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_FOUND');
  end if;

  if not (public.my_role() = 'admin' or public.teaches_course(v_course)) then
    return jsonb_build_object('ok', false, 'code', 'NOT_ALLOWED');
  end if;

  if v_not_held then
    return jsonb_build_object('ok', false, 'code', 'CLASS_NOT_HELD');
  end if;

  -- Not while the class of that day is still running
  if exists (select 1 from sessions
             where course_id = v_course and is_active
               and (started_at at time zone 'Asia/Karachi')::date = v_day) then
    return jsonb_build_object('ok', false, 'code', 'SESSION_IS_ACTIVE');
  end if;

  insert into attendance (session_id, student_id, course_id, device_id, method,
                          status, edited_by, edited_at, edit_reason)
  select p_session_id, e.student_id, v_course, null, 'manual',
         'present', auth.uid(), now(), 'Marked present (all remaining)'
  from enrollments e
  where e.course_id = v_course
    and not exists (select 1
                    from attendance a
                    join sessions s on s.id = a.session_id
                    where a.student_id = e.student_id
                      and s.course_id  = v_course
                      and (s.started_at at time zone 'Asia/Karachi')::date = v_day)
  on conflict (session_id, student_id) do nothing;

  get diagnostics v_count = row_count;
  return jsonb_build_object('ok', true, 'code', 'MARKED_PRESENT', 'count', v_count);
end;
$$;

revoke execute on function public.mark_remaining_present(uuid) from public, anon;
grant  execute on function public.mark_remaining_present(uuid) to authenticated;
