-- =====================================================================
-- LEAVE REQUESTS
-- A student asks for leave for one course on one date; the course's
-- teacher (or the admin) approves or rejects it.
-- Approved -> the student's attendance for that course + date becomes
-- 'excused' through the existing edit_attendance() (same rules: latest
-- action wins, edited_by / edited_at, reason "Leave approved").
-- If that class has not happened yet, a trigger on sessions applies it
-- when the class is created (Start Class or the auto card), or when an
-- auto card's "Class not held" is undone.
-- The app never writes the table directly: only the functions below.
-- Test: sql/test_leave_requests.sql
-- =====================================================================

-- ---------- 1. Table ----------
create table public.leave_requests (
  id              uuid primary key default gen_random_uuid(),
  student_id      uuid not null references public.profiles(id) on delete cascade,
  course_id       uuid not null references public.courses(id)  on delete cascade,
  date            date not null,
  reason          text not null
                  check (length(trim(reason)) between 10 and 300),
  status          text not null default 'pending'
                  check (status in ('pending', 'approved', 'rejected', 'cancelled')),
  teacher_comment text check (teacher_comment is null or length(teacher_comment) <= 300),
  reviewed_by     uuid references public.profiles(id) on delete set null,
  reviewed_at     timestamptz,
  created_at      timestamptz not null default now()
);

-- One ACTIVE request (pending or approved) per student + course + date.
-- A rejected or cancelled request does not block a new one.
create unique index leave_requests_one_active
  on public.leave_requests (student_id, course_id, date)
  where status in ('pending', 'approved');

create index leave_requests_course_status
  on public.leave_requests (course_id, status);

-- ---------- 2. Access: read only, through RLS; no direct writes ----------
alter table public.leave_requests enable row level security;

revoke all on public.leave_requests from anon, authenticated;
grant select on public.leave_requests to authenticated;

create policy leave_requests_select on public.leave_requests
  for select to authenticated
  using (student_id = auth.uid()
         or public.my_role() = 'admin'
         or public.teaches_course(course_id));

-- ---------- 3. Student: submit ----------
-- Date (Pakistan date): from 3 days ago up to 14 days ahead, and the
-- course must have a class that day (timetable slot or a session).
create or replace function public.submit_leave_request(
  p_course_id uuid, p_date date, p_reason text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_today  date := (now() at time zone 'Asia/Karachi')::date;
  v_reason text := trim(coalesce(p_reason, ''));
  v_id     uuid;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;
  if coalesce(public.my_role(), '') <> 'student' then
    return jsonb_build_object('ok', false, 'code', 'NOT_STUDENT');
  end if;
  if not exists (select 1 from enrollments
                 where course_id = p_course_id and student_id = auth.uid()) then
    return jsonb_build_object('ok', false, 'code', 'NOT_ENROLLED');
  end if;
  if p_date is null or p_date < v_today - 3 or p_date > v_today + 14 then
    return jsonb_build_object('ok', false, 'code', 'INVALID_DATE');
  end if;
  if length(v_reason) < 10 or length(v_reason) > 300 then
    return jsonb_build_object('ok', false, 'code', 'INVALID_REASON');
  end if;
  if not exists (select 1 from timetable
                 where course_id = p_course_id
                   and day_of_week = extract(isodow from p_date))
     and not exists (select 1 from sessions
                     where course_id = p_course_id
                       and (started_at at time zone 'Asia/Karachi')::date = p_date) then
    return jsonb_build_object('ok', false, 'code', 'NO_CLASS_ON_DATE');
  end if;
  if exists (select 1 from leave_requests
             where student_id = auth.uid() and course_id = p_course_id
               and date = p_date and status in ('pending', 'approved')) then
    return jsonb_build_object('ok', false, 'code', 'DUPLICATE');
  end if;

  begin
    insert into leave_requests (student_id, course_id, date, reason)
    values (auth.uid(), p_course_id, p_date, v_reason)
    returning id into v_id;
  exception when unique_violation then
    -- two requests sent at the same moment
    return jsonb_build_object('ok', false, 'code', 'DUPLICATE');
  end;

  return jsonb_build_object('ok', true, 'code', 'CREATED', 'id', v_id);
end;
$$;

-- ---------- 4. Student: cancel own pending request ----------
create or replace function public.cancel_leave_request(p_request_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_status text;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;

  select status into v_status from leave_requests
  where id = p_request_id and student_id = auth.uid()
  for update;
  if v_status is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_FOUND');
  end if;
  if v_status <> 'pending' then
    return jsonb_build_object('ok', false, 'code', 'NOT_PENDING');
  end if;

  update leave_requests set status = 'cancelled' where id = p_request_id;
  return jsonb_build_object('ok', true, 'code', 'CANCELLED');
end;
$$;

-- ---------- 5. Teacher / admin: approve or reject ----------
-- Returns, for an approval, "attendance":
--   UPDATED / CREATED  -> applied now through edit_attendance
--                         (only when the student is absent or not marked)
--   KEPT               -> the student is already present / late / excused
--                         that day: nothing changed ("current_status")
--   WAITING            -> no class that day yet; applied when it happens
--   CLASS_NOT_HELD     -> the class is marked "not held"; applied if undone
--   NOT_ENROLLED       -> the student left the course; nothing applied
create or replace function public.review_leave_request(
  p_request_id uuid, p_approve boolean, p_comment text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_req     leave_requests%rowtype;
  v_comment text := nullif(trim(coalesce(p_comment, '')), '');
  v_session uuid;
  v_current text;
  v_result  jsonb;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;
  if p_approve is null then
    return jsonb_build_object('ok', false, 'code', 'INVALID_INPUT');
  end if;
  if length(v_comment) > 300 then
    return jsonb_build_object('ok', false, 'code', 'INVALID_COMMENT');
  end if;

  select * into v_req from leave_requests where id = p_request_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'NOT_FOUND');
  end if;
  if not (public.my_role() = 'admin' or public.teaches_course(v_req.course_id)) then
    return jsonb_build_object('ok', false, 'code', 'NOT_ALLOWED');
  end if;
  if v_req.status <> 'pending' then
    return jsonb_build_object('ok', false, 'code', 'NOT_PENDING');
  end if;

  update leave_requests
     set status          = case when p_approve then 'approved' else 'rejected' end,
         teacher_comment = v_comment,
         reviewed_by     = auth.uid(),
         reviewed_at     = now()
   where id = p_request_id;

  if not p_approve then
    return jsonb_build_object('ok', true, 'code', 'REJECTED');
  end if;

  -- The class of that course on that date (one per day), if it exists
  select id into v_session from sessions
  where course_id = v_req.course_id
    and (started_at at time zone 'Asia/Karachi')::date = v_req.date
  order by started_at
  limit 1;

  if v_session is null then
    return jsonb_build_object('ok', true, 'code', 'APPROVED', 'attendance', 'WAITING');
  end if;

  -- The student's current status that day (same row edit_attendance would
  -- pick). Present / late / excused are never overwritten by a leave.
  select a.status into v_current
  from attendance a
  join sessions s on s.id = a.session_id
  where a.student_id = v_req.student_id
    and s.course_id = v_req.course_id
    and (s.started_at at time zone 'Asia/Karachi')::date = v_req.date
  order by case a.status when 'present' then 1 when 'late' then 2
                         when 'excused' then 3 else 4 end,
           a.marked_at
  limit 1;

  if v_current in ('present', 'late', 'excused') then
    return jsonb_build_object('ok', true, 'code', 'APPROVED',
                              'attendance', 'KEPT', 'current_status', v_current);
  end if;

  -- Absent or not marked: same rules as a teacher's manual edit
  v_result := public.edit_attendance(v_session, v_req.student_id, 'excused', 'Leave approved');
  return jsonb_build_object('ok', true, 'code', 'APPROVED',
                            'attendance', v_result->>'code');
end;
$$;

-- ---------- 6. Reading ----------
-- Student: own requests, newest first.
create or replace function public.get_my_leave_requests()
returns table (id uuid, course_id uuid, course_code text, course_name text,
               leave_date date, reason text, status text, teacher_comment text,
               reviewed_by_name text, reviewed_at timestamptz, created_at timestamptz)
language sql stable security definer set search_path = public
as $$
  select l.id, l.course_id, c.code, c.name, l.date, l.reason, l.status,
         l.teacher_comment, r.full_name, l.reviewed_at, l.created_at
  from leave_requests l
  join courses c on c.id = l.course_id
  left join profiles r on r.id = l.reviewed_by
  where l.student_id = auth.uid()
  order by l.created_at desc;
$$;

-- Teacher: requests of own courses. Admin: all.
-- Pending first (earliest leave date first), then the rest newest first.
create or replace function public.get_leave_requests()
returns table (id uuid, student_id uuid, student_name text, student_email text,
               course_id uuid, course_code text, course_name text,
               leave_date date, reason text, status text, teacher_comment text,
               reviewed_by_name text, reviewed_at timestamptz, created_at timestamptz)
language sql stable security definer set search_path = public
as $$
  select l.id, l.student_id, p.full_name, p.email, l.course_id, c.code, c.name,
         l.date, l.reason, l.status, l.teacher_comment, r.full_name,
         l.reviewed_at, l.created_at
  from leave_requests l
  join courses c on c.id = l.course_id
  join profiles p on p.id = l.student_id
  left join profiles r on r.id = l.reviewed_by
  where public.my_role() = 'admin' or c.teacher_id = auth.uid()
  order by (l.status <> 'pending'),
           case when l.status = 'pending' then l.date end,
           l.created_at desc;
$$;

-- Badge on Teacher Home: pending requests of my courses (admin: all).
create or replace function public.count_pending_leave_requests()
returns integer
language sql stable security definer set search_path = public
as $$
  select count(*)::int
  from leave_requests l
  join courses c on c.id = l.course_id
  where l.status = 'pending'
    and (public.my_role() = 'admin' or c.teacher_id = auth.uid());
$$;

-- ---------- 7. Apply approved leave when the class happens ----------
-- Runs when a session is created (Start Class, or the auto card from
-- create_auto_sessions) and when "Class not held" is undone.
-- Same rule as the approval: only students who are ABSENT or NOT MARKED
-- that day become 'excused'; present / late / excused rows stay.
create or replace function public.apply_approved_leaves()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  v_day date := (new.started_at at time zone 'Asia/Karachi')::date;
begin
  if new.not_held then
    return new;
  end if;
  if tg_op = 'UPDATE' and not (old.not_held and not new.not_held) then
    return new;   -- only the "undo not held" change matters
  end if;

  -- a) Absent rows of that course + day -> excused
  update attendance a
     set status      = 'excused',
         edited_by   = l.reviewed_by,
         edited_at   = now(),
         edit_reason = 'Leave approved'
    from leave_requests l, sessions s
   where s.id = a.session_id
     and s.course_id = new.course_id
     and (s.started_at at time zone 'Asia/Karachi')::date = v_day
     and a.status = 'absent'
     and l.course_id = new.course_id
     and l.date = v_day
     and l.status = 'approved'
     and l.student_id = a.student_id
     -- skip if the student also has an attended row that day
     and not exists (select 1 from attendance a2
                     join sessions s2 on s2.id = a2.session_id
                     where a2.student_id = a.student_id
                       and s2.course_id = new.course_id
                       and (s2.started_at at time zone 'Asia/Karachi')::date = v_day
                       and a2.status in ('present', 'late', 'excused'));

  -- b) Not marked (no row at all that day) -> new excused row
  insert into attendance (session_id, student_id, course_id, device_id, method,
                          status, edited_by, edited_at, edit_reason)
  select new.id, l.student_id, new.course_id, null, 'manual',
         'excused', l.reviewed_by, now(), 'Leave approved'
  from leave_requests l
  where l.course_id = new.course_id
    and l.date = v_day
    and l.status = 'approved'
    and exists (select 1 from enrollments e
                where e.course_id = new.course_id and e.student_id = l.student_id)
    and not exists (select 1 from attendance a
                    join sessions s on s.id = a.session_id
                    where a.student_id = l.student_id
                      and s.course_id = new.course_id
                      and (s.started_at at time zone 'Asia/Karachi')::date = v_day)
  on conflict (session_id, student_id) do nothing;

  return new;
end;
$$;

create trigger sessions_apply_approved_leaves
  after insert or update of not_held on public.sessions
  for each row execute function public.apply_approved_leaves();

-- ---------- 8. Who may call what ----------
revoke all on function public.submit_leave_request(uuid, date, text)      from public, anon;
revoke all on function public.cancel_leave_request(uuid)                  from public, anon;
revoke all on function public.review_leave_request(uuid, boolean, text)   from public, anon;
revoke all on function public.get_my_leave_requests()                     from public, anon;
revoke all on function public.get_leave_requests()                        from public, anon;
revoke all on function public.count_pending_leave_requests()              from public, anon;
revoke all on function public.apply_approved_leaves()                     from public, anon, authenticated;

grant execute on function public.submit_leave_request(uuid, date, text)    to authenticated;
grant execute on function public.cancel_leave_request(uuid)                to authenticated;
grant execute on function public.review_leave_request(uuid, boolean, text) to authenticated;
grant execute on function public.get_my_leave_requests()                   to authenticated;
grant execute on function public.get_leave_requests()                      to authenticated;
grant execute on function public.count_pending_leave_requests()            to authenticated;
