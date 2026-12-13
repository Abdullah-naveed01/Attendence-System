-- =====================================================================
-- NOT MARKED status + AUTO CARDS for classes that were never started
-- Run ONCE in the Supabase SQL editor (after geofencing.sql).
-- Test: sql/test_not_marked_and_auto_sessions.sql (rolls back).
--
-- A. "Not marked"
--    A student with no attendance row for a class day is shown as
--    'not_marked' (grey), never as 'absent'. Nothing on the server ever
--    inserts absent rows automatically (end_session, end_old_sessions and
--    the 23:59 cron only update sessions - checked).
--    Percentage = (present + late + excused) / (present + late + absent + excused).
--    The teacher can mark a not-marked student later (edit_attendance),
--    or mark all remaining students absent at once (mark_remaining_absent).
--
-- B. Auto cards
--    When a course's timetable slot for TODAY has ended and the course has
--    no session today, create_auto_sessions() adds one: ended, no QR,
--    auto_created = true. pg_cron runs it every 15 minutes, and the app
--    calls check_auto_sessions() when the teacher opens Attendance Records.
--    Only today is checked: no cards are ever created for old dates.
--    Students cannot scan for such a session: it is never active, has no
--    QR, and start_session refuses to reopen it (CLASS_CLOSED).
--    The teacher can mark a card "Class not held" (not_held = true): it is
--    hidden from students and not counted. The row is never deleted.
-- =====================================================================


-- ---------------------------------------------------------------------
-- 1. New columns on sessions (nothing removed)
-- ---------------------------------------------------------------------
alter table public.sessions
  add column if not exists auto_created boolean not null default false,
  add column if not exists not_held     boolean not null default false;


-- ---------------------------------------------------------------------
-- 2. View: missing row = 'not_marked' (was 'absent'),
--    + two new columns at the end: auto_created, not_held
-- ---------------------------------------------------------------------
create or replace view public.student_daily_attendance
with (security_invoker = true) as
with course_days as (
  -- every day a course had at least one session
  select s.course_id,
         (s.started_at at time zone 'Asia/Karachi')::date as class_date,
         (array_agg(s.id order by s.started_at))[1]        as first_session_id,
         min(s.started_at)                                 as first_started_at,
         bool_or(s.is_active)                              as is_active,
         case when bool_or(s.is_active) then null
              else max(s.ended_at) end                     as last_ended_at,
         bool_or(s.auto_created)                           as auto_created,
         bool_or(s.not_held)                               as not_held
  from public.sessions s
  group by s.course_id, (s.started_at at time zone 'Asia/Karachi')::date
),
day_rows as (
  -- the student's best row for that course and day, from ANY session
  -- (present > late > excused > absent; then QR; then the earliest)
  select distinct on (a.student_id, s.course_id,
                      (s.started_at at time zone 'Asia/Karachi')::date)
         a.student_id,
         s.course_id,
         (s.started_at at time zone 'Asia/Karachi')::date as class_date,
         a.status, a.method, a.marked_at,
         a.edited_by, a.edited_at, a.edit_reason
  from public.attendance a
  join public.sessions s on s.id = a.session_id
  order by a.student_id, s.course_id,
           (s.started_at at time zone 'Asia/Karachi')::date,
           case a.status when 'present' then 1 when 'late' then 2
                         when 'excused' then 3 else 4 end,
           (a.method = 'qr') desc,
           a.marked_at
)
select e.student_id,
       d.course_id,
       d.class_date,
       d.first_session_id,
       d.first_started_at,
       d.last_ended_at,
       d.is_active,
       coalesce(r.status,
                case when d.is_active then 'in_progress' else 'not_marked' end) as status,
       r.method,
       r.marked_at,
       r.edited_by,
       r.edited_at,
       r.edit_reason,
       -- "Marked by teacher": a manual row or an edited row
       coalesce(r.method = 'manual' or r.edited_at is not null, false) as marked_by_teacher,
       d.auto_created,
       d.not_held
from course_days d
join public.enrollments e on e.course_id = d.course_id
left join day_rows r
       on r.student_id = e.student_id
      and r.course_id  = d.course_id
      and r.class_date = d.class_date;

revoke all on public.student_daily_attendance from anon;
grant select on public.student_daily_attendance to authenticated;


-- attendance_summary (not used by the app; kept in step with the new rule)
-- present_count = attended days (present + late + excused)
create or replace view public.attendance_summary
with (security_invoker = true) as
select e.student_id,
       p.full_name,
       p.email,
       e.course_id,
       c.code as course_code,
       c.name as course_name,
       count(d.class_date) filter (where d.status in ('present', 'late', 'absent', 'excused')) as total_sessions,
       count(d.class_date) filter (where d.status in ('present', 'late', 'excused'))           as present_count,
       case
         when count(d.class_date) filter (where d.status in ('present', 'late', 'absent', 'excused')) = 0
           then 100::numeric
         else round(100.0
                    * count(d.class_date) filter (where d.status in ('present', 'late', 'excused'))
                    / count(d.class_date) filter (where d.status in ('present', 'late', 'absent', 'excused')), 1)
       end as percentage
from public.enrollments e
join public.profiles p on p.id = e.student_id
join public.courses  c on c.id = e.course_id
left join public.student_daily_attendance d
       on d.student_id = e.student_id and d.course_id = e.course_id
      and not d.not_held
group by e.student_id, p.full_name, p.email, e.course_id, c.code, c.name;

revoke all on public.attendance_summary from anon;
grant select on public.attendance_summary to authenticated;


-- ---------------------------------------------------------------------
-- 3. Student functions (classes marked "not held" are hidden)
--    Two of them get a new result column, so they are dropped and
--    created again (same name, same parameters, same permissions).
-- ---------------------------------------------------------------------
-- My Attendance: + not_marked_count
drop function if exists public.get_my_attendance_summary();
create function public.get_my_attendance_summary()
returns table (
  course_id         uuid,
  course_name       text,
  course_code       text,
  total_sessions    integer,   -- present + late + absent + excused
  attended_sessions integer,   -- present + late + excused
  not_marked_count  integer    -- shown separately, not counted
)
language sql stable security definer
set search_path = public
as $$
  select c.id, c.name::text, c.code::text,
         (count(d.class_date) filter (where d.status in ('present', 'late', 'absent', 'excused')))::integer,
         (count(d.class_date) filter (where d.status in ('present', 'late', 'excused')))::integer,
         (count(d.class_date) filter (where d.status = 'not_marked'))::integer
  from enrollments e
  join courses c on c.id = e.course_id
  left join student_daily_attendance d
         on d.student_id = e.student_id and d.course_id = e.course_id
        and not d.not_held
  where e.student_id = auth.uid()
  group by c.id, c.name, c.code
  order by c.code;
$$;

-- History: + status (present / late / absent / excused / not_marked / in_progress)
drop function if exists public.get_my_course_history(uuid);
create function public.get_my_course_history(p_course_id uuid)
returns table (
  session_id uuid,
  started_at timestamptz,
  ended_at   timestamptz,
  is_active  boolean,
  present    boolean,
  method     text,
  marked_at  timestamptz,
  status     text
)
language sql stable security definer
set search_path = public
as $$
  select d.first_session_id, d.first_started_at, d.last_ended_at, d.is_active,
         d.status in ('present', 'late'), d.method, d.marked_at, d.status
  from student_daily_attendance d
  where d.student_id = auth.uid() and d.course_id = p_course_id
    and not d.not_held
  order by d.class_date desc;
$$;

-- Course days (same columns as before)
create or replace function public.get_my_course_days(p_course_id uuid)
returns table (
  class_date        date,
  status            text,
  method            text,
  marked_by_teacher boolean,
  marked_at         timestamptz,
  is_active         boolean
)
language sql stable security definer
set search_path = public
as $$
  select d.class_date, d.status, d.method, d.marked_by_teacher,
         d.marked_at, d.is_active
  from student_daily_attendance d
  where d.student_id = auth.uid() and d.course_id = p_course_id
    and not d.not_held
  order by d.class_date desc;
$$;


-- ---------------------------------------------------------------------
-- 4. Teacher: class days (+ not_marked_count, present_count,
--    auto_created, not_held). Not-held days are still listed for the
--    teacher, but the app does not count them.
-- ---------------------------------------------------------------------
drop function if exists public.get_course_class_days(uuid);
create function public.get_course_class_days(p_course_id uuid)
returns table (
  class_date       date,
  session_id       uuid,
  is_active        boolean,
  attended_count   integer,   -- present + late + excused
  counted_count    integer,   -- present + late + absent + excused
  enrolled_count   integer,
  not_marked_count integer,
  present_count    integer,   -- present + late ("Present X / Y")
  auto_created     boolean,
  not_held         boolean
)
language sql stable security definer
set search_path = public
as $$
  select d.class_date,
         min(d.first_session_id::text)::uuid,
         bool_or(d.is_active),
         (count(*) filter (where d.status in ('present', 'late', 'excused')))::integer,
         (count(*) filter (where d.status in ('present', 'late', 'absent', 'excused')))::integer,
         count(*)::integer,
         (count(*) filter (where d.status = 'not_marked'))::integer,
         (count(*) filter (where d.status in ('present', 'late')))::integer,
         bool_or(d.auto_created),
         bool_or(d.not_held)
  from student_daily_attendance d
  where d.course_id = p_course_id
    and (public.my_role() = 'admin' or public.teaches_course(p_course_id))
  group by d.class_date
  order by d.class_date desc;
$$;

revoke execute on function public.get_my_attendance_summary() from public, anon;
revoke execute on function public.get_my_course_history(uuid) from public, anon;
revoke execute on function public.get_my_course_days(uuid)    from public, anon;
revoke execute on function public.get_course_class_days(uuid) from public, anon;
grant  execute on function public.get_my_attendance_summary() to authenticated;
grant  execute on function public.get_my_course_history(uuid) to authenticated;
grant  execute on function public.get_my_course_days(uuid)    to authenticated;
grant  execute on function public.get_course_class_days(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- 5. edit_attendance: same as before, with two changes
--    - "absent" for a not-marked student now SAVES an absent row
--      (before, a missing row already meant absent: NO_CHANGE)
--    - a class marked "not held" cannot be edited (CLASS_NOT_HELD)
-- ---------------------------------------------------------------------
create or replace function public.edit_attendance(
  p_session_id uuid, p_student_id uuid, p_status text, p_reason text default null)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_course   uuid;
  v_day      date;
  v_not_held boolean;
  v_row      uuid;
  v_reason   text := nullif(trim(coalesce(p_reason, '')), '');
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;
  if p_status not in ('present', 'late', 'absent', 'excused') then
    return jsonb_build_object('ok', false, 'code', 'INVALID_STATUS');
  end if;

  select course_id, (started_at at time zone 'Asia/Karachi')::date, not_held
    into v_course, v_day, v_not_held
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

  if not exists (select 1 from enrollments
                 where course_id = v_course and student_id = p_student_id) then
    return jsonb_build_object('ok', false, 'code', 'NOT_ENROLLED');
  end if;

  -- The student's row for this course and day (any session of that day)
  select a.id into v_row
  from attendance a
  join sessions s on s.id = a.session_id
  where a.student_id = p_student_id
    and s.course_id = v_course
    and (s.started_at at time zone 'Asia/Karachi')::date = v_day
  order by case a.status when 'present' then 1 when 'late' then 2
                         when 'excused' then 3 else 4 end,
           a.marked_at
  limit 1;

  if v_row is not null then
    update attendance
       set status      = p_status,
           edited_by   = auth.uid(),
           edited_at   = now(),
           edit_reason = v_reason
     where id = v_row;
    return jsonb_build_object('ok', true, 'code', 'UPDATED');
  end if;

  -- No row yet (not marked): add a manual row with the chosen status
  insert into attendance (session_id, student_id, course_id, device_id, method,
                          status, edited_by, edited_at, edit_reason)
  values (p_session_id, p_student_id, v_course, null, 'manual',
          p_status, auth.uid(), now(), v_reason);
  return jsonb_build_object('ok', true, 'code', 'CREATED');
end;
$$;


-- ---------------------------------------------------------------------
-- 6. mark_remaining_absent: every enrolled student who is still
--    "not marked" on that class day gets an absent row.
--    Only after the class has ended. A later valid scan (if the class is
--    reopened the same day) still turns the row into present
--    (latest action wins).
-- ---------------------------------------------------------------------
create or replace function public.mark_remaining_absent(p_session_id uuid)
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
         'absent', auth.uid(), now(), 'Marked absent (all remaining)'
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
  return jsonb_build_object('ok', true, 'code', 'MARKED_ABSENT', 'count', v_count);
end;
$$;

revoke execute on function public.mark_remaining_absent(uuid) from public, anon;
grant  execute on function public.mark_remaining_absent(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- 7. create_auto_sessions (internal, like end_old_sessions):
--    for every course whose LAST slot of today has ended and that has no
--    session today, insert an ended session with auto_created = true.
--    p_now exists only so the test can pretend it is a different time.
--    Only today's date is ever checked (no cards for old dates).
-- ---------------------------------------------------------------------
create or replace function public.create_auto_sessions(p_now timestamptz default now())
returns integer
language plpgsql
set search_path = public
as $$
declare
  v_pk_now timestamp := p_now at time zone 'Asia/Karachi';
  v_today  date      := (p_now at time zone 'Asia/Karachi')::date;
  v_count  integer;
begin
  -- The cron job and the app may run this at the same moment:
  -- the lock makes the second call wait, so it sees the first one's rows.
  perform pg_advisory_xact_lock(hashtext('create_auto_sessions'));

  insert into sessions (course_id, started_at, ended_at, is_active, auto_created)
  select t.course_id,
         (v_today + min(t.start_time)) at time zone 'Asia/Karachi',
         (v_today + max(t.end_time))   at time zone 'Asia/Karachi',
         false,
         true
  from timetable t
  where t.day_of_week = extract(isodow from v_today)
  group by t.course_id
  having max(t.end_time) <= v_pk_now::time
     -- one session per course per day: do nothing if one exists
     and not exists (select 1 from sessions s
                     where s.course_id = t.course_id
                       and (s.started_at at time zone 'Asia/Karachi')::date = v_today);

  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- Internal: the app (anon / authenticated) cannot call it directly
revoke execute on function public.create_auto_sessions(timestamptz) from public, anon, authenticated;


-- check_auto_sessions: what the app calls when the teacher opens
-- Attendance Records (always uses the real time).
create or replace function public.check_auto_sessions()
returns jsonb
language plpgsql security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;
  if public.my_role() not in ('admin', 'teacher') then
    return jsonb_build_object('ok', false, 'code', 'NOT_ALLOWED');
  end if;
  return jsonb_build_object('ok', true, 'code', 'CHECKED',
                            'created', public.create_auto_sessions());
end;
$$;

revoke execute on function public.check_auto_sessions() from public, anon;
grant  execute on function public.check_auto_sessions() to authenticated;


-- ---------------------------------------------------------------------
-- 8. set_class_not_held: the teacher marks an auto card "Class not held"
--    (or undoes it). Only for auto-created sessions. Nothing is deleted.
-- ---------------------------------------------------------------------
create or replace function public.set_class_not_held(p_session_id uuid, p_not_held boolean)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_course uuid;
  v_auto   boolean;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;

  select course_id, auto_created into v_course, v_auto
  from sessions where id = p_session_id;
  if v_course is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_FOUND');
  end if;

  if not (public.my_role() = 'admin' or public.teaches_course(v_course)) then
    return jsonb_build_object('ok', false, 'code', 'NOT_ALLOWED');
  end if;

  if not v_auto then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTO_CREATED');
  end if;

  update sessions set not_held = coalesce(p_not_held, false) where id = p_session_id;
  return jsonb_build_object('ok', true, 'code', 'UPDATED');
end;
$$;

revoke execute on function public.set_class_not_held(uuid, boolean) from public, anon;
grant  execute on function public.set_class_not_held(uuid, boolean) to authenticated;


-- ---------------------------------------------------------------------
-- 9. start_session: same as before + ONE new check: if today's session
--    of this course is an auto card, the class cannot be started
--    (CLASS_CLOSED), so students can never scan for it.
--    (Normally impossible anyway: a card is made only after the last
--    slot has ended, and teachers can start only inside a slot.)
-- ---------------------------------------------------------------------
create or replace function public.start_session(
  p_course_id uuid,
  p_lat double precision default null,
  p_lng double precision default null,
  p_accuracy double precision default null)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_session_id uuid;
  v_resumed    boolean     := false;
  v_token      text        := replace(gen_random_uuid()::text, '-', '');
  v_expires    timestamptz := now() + interval '30 seconds';
  v_pk_now     timestamp   := now() at time zone 'Asia/Karachi';
  v_has_loc    boolean     := p_lat is not null and p_lng is not null;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;

  if not (public.my_role() = 'admin' or public.teaches_course(p_course_id)) then
    return jsonb_build_object('ok', false, 'code', 'NOT_ALLOWED');
  end if;

  if public.my_role() <> 'admin'
     and not exists (select 1 from public.timetable t
                     where t.course_id   = p_course_id
                       and t.day_of_week = extract(isodow from v_pk_now)
                       and v_pk_now::time >= t.start_time
                       and v_pk_now::time <  t.end_time)
  then
    return jsonb_build_object('ok', false, 'code', 'NOT_SCHEDULED');
  end if;

  -- a teacher must send a usable location (the admin may skip it)
  if public.my_role() <> 'admin' then
    if not v_has_loc
       or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
      return jsonb_build_object('ok', false, 'code', 'LOCATION_REQUIRED');
    end if;
    if p_accuracy is null or p_accuracy > 100 then
      return jsonb_build_object('ok', false, 'code', 'LOCATION_INACCURATE');
    end if;
  end if;

  -- NEW: today's class was never started and is now an auto card
  if exists (select 1 from public.sessions
             where course_id = p_course_id and auto_created
               and (started_at at time zone 'Asia/Karachi')::date = v_pk_now::date) then
    return jsonb_build_object('ok', false, 'code', 'CLASS_CLOSED');
  end if;

  -- A session from an earlier day is ended, never continued.
  perform public.end_old_sessions(p_course_id);

  select id into v_session_id
  from public.sessions
  where course_id = p_course_id and is_active;

  if v_session_id is not null then
    update public.sessions
       set qr_token = v_token, qr_expires_at = v_expires
     where id = v_session_id;
  else
    select id into v_session_id
    from public.sessions
    where course_id = p_course_id
      and (started_at at time zone 'Asia/Karachi')::date = v_pk_now::date
    order by started_at desc
    limit 1;

    if v_session_id is not null then
      begin
        update public.sessions
           set is_active          = true,
               ended_at           = null,
               qr_token           = v_token,
               qr_expires_at      = v_expires,
               qr_prev_token      = null,
               qr_prev_expires_at = null
         where id = v_session_id;
        v_resumed := true;
      exception when unique_violation then
        select id into v_session_id
        from public.sessions
        where course_id = p_course_id and is_active;
      end;
    else
      begin
        insert into public.sessions (course_id, qr_token, qr_expires_at)
        values (p_course_id, v_token, v_expires)
        returning id into v_session_id;
      exception when unique_violation then
        select id into v_session_id
        from public.sessions
        where course_id = p_course_id and is_active;
        update public.sessions
           set qr_token = v_token, qr_expires_at = v_expires
         where id = v_session_id;
      end;
    end if;
  end if;

  -- save the teacher's location on the session (new, running or
  -- resumed). Without a location (admin) the saved one is kept.
  if v_has_loc then
    update public.sessions
       set teacher_lat      = p_lat,
           teacher_lng      = p_lng,
           teacher_accuracy = p_accuracy
     where id = v_session_id;
  end if;

  return jsonb_build_object('ok', true, 'code', 'STARTED',
    'session_id', v_session_id, 'token', v_token, 'expires_at', v_expires,
    'resumed', v_resumed);
end;
$$;
-- (create or replace keeps the existing permissions of start_session)


-- ---------------------------------------------------------------------
-- 10. pg_cron: create auto cards every 15 minutes
--     (scheduling a job with an existing name replaces it)
-- ---------------------------------------------------------------------
select cron.schedule(
  'create-auto-sessions',
  '*/15 * * * *',
  $$ select public.create_auto_sessions(); $$
);
