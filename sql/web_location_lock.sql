-- =====================================================================
-- WEB CLASSES WITH GEOFENCE: "location pending" + "Lock location"
-- Run ONCE in the Supabase SQL editor (after web_start_no_geofence.sql).
-- Test: sql/test_web_location_lock.sql (rolls back).
-- Nothing is dropped or removed.
--
-- Before: a class started from the web had no teacher location, so the
-- geofence was off (sql/web_start_no_geofence.sql).
-- Now:
--   - start_session: a TEACHER who sends no location (web app) gets a
--     session with location_pending = true (no geofence centre yet; the
--     QR still works for the teacher). If the session already has a saved
--     location (e.g. resumed phone class), it stays locked.
--     The admin without a location: unchanged (no geofence, not pending).
--     Phone start (location sent): unchanged; it also clears "pending".
--   - lock_session_location(p_session_id, p_lat, p_lng, p_accuracy,
--     p_is_mock): the teacher's PHONE saves its location as the geofence
--     centre of a running class. Only the course teacher or an admin;
--     refused when mocked (MOCK_LOCATION), missing (LOCATION_REQUIRED) or
--     worse than 100 m (LOCATION_INACCURATE). Clears "pending".
--   - mark_attendance: ONE new check right after the QR is accepted:
--     location_pending -> LOCATION_PENDING. Nothing is saved, no alert,
--     the phone is not bound. After the lock every normal check applies.
-- Not changed: QR refresh, device binding, one session per day, timetable
-- lock, CLASS_CLOSED / auto cards (never pending), admin sessions.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1. New column (nothing removed)
-- ---------------------------------------------------------------------
alter table public.sessions
  add column if not exists location_pending boolean not null default false;


-- ---------------------------------------------------------------------
-- 2. start_session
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

  -- A teacher who sends a location (phone app) must send a usable one.
  -- NO location at all (web app) is allowed: the session is then
  -- "location pending" until the phone locks it (see the end).
  if public.my_role() <> 'admin'
     and (p_lat is not null or p_lng is not null or p_accuracy is not null) then
    if not v_has_loc
       or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
      return jsonb_build_object('ok', false, 'code', 'LOCATION_REQUIRED');
    end if;
    if p_accuracy is null or p_accuracy > 100 then
      return jsonb_build_object('ok', false, 'code', 'LOCATION_INACCURATE');
    end if;
  end if;

  -- today's class was never started and is now an auto card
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
  -- resumed). Without a location (admin / web) the saved one is kept.
  if v_has_loc then
    update public.sessions
       set teacher_lat      = p_lat,
           teacher_lng      = p_lng,
           teacher_accuracy = p_accuracy,
           location_pending = false
     where id = v_session_id;
  elsif public.my_role() <> 'admin' then
    -- CHANGED: teacher from the web, no location saved yet -> pending
    -- (students get LOCATION_PENDING until the phone locks it)
    update public.sessions
       set location_pending = true
     where id = v_session_id and teacher_lat is null;
  end if;

  return jsonb_build_object('ok', true, 'code', 'STARTED',
    'session_id', v_session_id, 'token', v_token, 'expires_at', v_expires,
    'resumed', v_resumed);
end;
$$;
-- (create or replace keeps the existing permissions of start_session)


-- ---------------------------------------------------------------------
-- 3. lock_session_location (NEW)
-- ---------------------------------------------------------------------
create or replace function public.lock_session_location(
  p_session_id uuid,
  p_lat        double precision,
  p_lng        double precision,
  p_accuracy   double precision,
  p_is_mock    boolean default false)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_course uuid;
  v_active boolean;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;

  select course_id, is_active into v_course, v_active
  from public.sessions where id = p_session_id;
  if v_course is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_FOUND');
  end if;

  -- Only this course's teacher or an admin
  if not (public.my_role() = 'admin' or public.teaches_course(v_course)) then
    return jsonb_build_object('ok', false, 'code', 'NOT_ALLOWED');
  end if;

  if not v_active then
    return jsonb_build_object('ok', false, 'code', 'SESSION_NOT_ACTIVE');
  end if;

  -- Same location rules as a phone start, plus no fake GPS
  if coalesce(p_is_mock, false) then
    return jsonb_build_object('ok', false, 'code', 'MOCK_LOCATION');
  end if;
  if p_lat is null or p_lng is null
     or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
    return jsonb_build_object('ok', false, 'code', 'LOCATION_REQUIRED');
  end if;
  if p_accuracy is null or p_accuracy > 100 then
    return jsonb_build_object('ok', false, 'code', 'LOCATION_INACCURATE');
  end if;

  update public.sessions
     set teacher_lat      = p_lat,
         teacher_lng      = p_lng,
         teacher_accuracy = p_accuracy,
         location_pending = false
   where id = p_session_id;

  return jsonb_build_object('ok', true, 'code', 'LOCKED', 'accuracy', p_accuracy);
end;
$$;

revoke execute on function public.lock_session_location(uuid, double precision,
  double precision, double precision, boolean) from public, anon;
grant  execute on function public.lock_session_location(uuid, double precision,
  double precision, double precision, boolean) to authenticated;


-- ---------------------------------------------------------------------
-- 4. mark_attendance
-- ---------------------------------------------------------------------
create or replace function public.mark_attendance(
  p_token     text,
  p_device_id text,
  p_lat       double precision default null,   -- NEW
  p_lng       double precision default null,   -- NEW
  p_accuracy  double precision default null,   -- NEW
  p_is_mock   boolean          default false   -- NEW
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid          uuid := auth.uid();
  v_session      public.sessions%rowtype;
  v_my_device    text;
  v_owner        uuid;
  v_status       text;
  v_radius       integer;            -- NEW
  v_distance     double precision;   -- NEW (null = no geofence for this session)
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;
  if p_device_id is null or length(trim(p_device_id)) = 0 then
    return jsonb_build_object('ok', false, 'code', 'NO_DEVICE_ID');
  end if;

  select * into v_session from public.sessions
   where qr_token = p_token and is_active and qr_expires_at > now()
     and (started_at at time zone 'Asia/Karachi')::date
         = (now() at time zone 'Asia/Karachi')::date;
  if not found then
    perform public.log_event('INVALID_QR', 'low', null, null, v_uid, null, p_device_id,
                             jsonb_build_object('reason', 'expired or unknown token'));
    return jsonb_build_object('ok', false, 'code', 'INVALID_QR');
  end if;

  -- CHANGED (web_location_lock.sql): the class was started from the web
  -- and the teacher has not locked the location yet. Nothing is saved,
  -- no alert, the phone is not bound. The student scans again later.
  if v_session.location_pending then
    return jsonb_build_object('ok', false, 'code', 'LOCATION_PENDING');
  end if;

  select device_id into v_my_device from public.profiles where id = v_uid;
  select id into v_owner from public.profiles where device_id = p_device_id;

  if not public.is_enrolled(v_session.course_id) then
    perform public.log_event('NOT_ENROLLED', 'low', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id);
    return jsonb_build_object('ok', false, 'code', 'NOT_ENROLLED');
  end if;

  select status into v_status from public.attendance
   where session_id = v_session.id and student_id = v_uid;
  if v_status in ('present', 'late') then
    perform public.log_event('DUPLICATE_ATTEMPT', 'low', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id);
    return jsonb_build_object('ok', false, 'code', 'ALREADY_MARKED');
  end if;

  if exists (select 1 from public.attendance
              where session_id = v_session.id and device_id = p_device_id and student_id <> v_uid
                and status in ('present', 'late')) then
    perform public.log_event('DEVICE_MULTI_STUDENT', 'high', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id);
    return jsonb_build_object('ok', false, 'code', 'DEVICE_MULTI_STUDENT');
  end if;

  if v_my_device is not null and v_my_device <> p_device_id then
    perform public.log_event('DEVICE_MISMATCH', 'high', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id,
                             jsonb_build_object('registered_device', v_my_device));
    return jsonb_build_object('ok', false, 'code', 'DEVICE_MISMATCH');
  end if;

  if v_my_device is null and v_owner is not null and v_owner <> v_uid then
    perform public.log_event('DEVICE_ALREADY_BOUND', 'high', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id);
    return jsonb_build_object('ok', false, 'code', 'DEVICE_ALREADY_BOUND');
  end if;

  -- NEW: location checks (only when the teacher's location is known)
  if v_session.teacher_lat is not null and v_session.teacher_lng is not null then
    if coalesce(p_is_mock, false) then
      perform public.log_event('MOCK_LOCATION', 'high', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id);
      return jsonb_build_object('ok', false, 'code', 'MOCK_LOCATION');
    end if;

    if p_lat is null or p_lng is null
       or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
      return jsonb_build_object('ok', false, 'code', 'LOCATION_REQUIRED');
    end if;

    if p_accuracy is null or p_accuracy > 100 then
      return jsonb_build_object('ok', false, 'code', 'LOCATION_INACCURATE');
    end if;

    v_distance := round(public.geo_distance_m(v_session.teacher_lat, v_session.teacher_lng,
                                              p_lat, p_lng)::numeric, 1);
    select geofence_radius_m into v_radius from public.courses where id = v_session.course_id;

    if v_distance > v_radius then
      perform public.log_event('OUT_OF_RANGE', 'low', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id,
                               jsonb_build_object('distance_m', v_distance, 'radius_m', v_radius,
                                                  'accuracy_m', p_accuracy));
      return jsonb_build_object('ok', false, 'code', 'OUT_OF_RANGE',
                                'distance_m', v_distance, 'radius_m', v_radius);
    end if;
  end if;

  -- Save the scan (+ NEW: distance_m)
  begin
    if v_status is null then
      insert into public.attendance (session_id, student_id, course_id, device_id, method, distance_m)
      values (v_session.id, v_uid, v_session.course_id, p_device_id, 'qr', v_distance);
    else
      update public.attendance
         set status = 'present', method = 'qr', device_id = p_device_id, marked_at = now(),
             edited_by = null, edited_at = null, edit_reason = null,
             distance_m = v_distance
       where session_id = v_session.id and student_id = v_uid
         and status not in ('present', 'late');
      if not found then
        perform public.log_event('DUPLICATE_ATTEMPT', 'low', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id);
        return jsonb_build_object('ok', false, 'code', 'ALREADY_MARKED');
      end if;
    end if;
  exception when unique_violation then
    if exists (select 1 from public.attendance
                where session_id = v_session.id and device_id = p_device_id and student_id <> v_uid
                  and status in ('present', 'late')) then
      perform public.log_event('DEVICE_MULTI_STUDENT', 'high', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id,
                               jsonb_build_object('reason', 'race condition'));
      return jsonb_build_object('ok', false, 'code', 'DEVICE_MULTI_STUDENT');
    end if;
    update public.attendance
       set status = 'present', method = 'qr', device_id = p_device_id, marked_at = now(),
           edited_by = null, edited_at = null, edit_reason = null,
           distance_m = v_distance
     where session_id = v_session.id and student_id = v_uid
       and status not in ('present', 'late');
    if not found then
      perform public.log_event('DUPLICATE_ATTEMPT', 'low', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id,
                               jsonb_build_object('reason', 'race condition'));
      return jsonb_build_object('ok', false, 'code', 'ALREADY_MARKED');
    end if;
  end;

  if v_my_device is null then
    update public.profiles set device_id = p_device_id where id = v_uid;
  end if;

  return jsonb_build_object('ok', true, 'code', 'MARKED', 'distance_m', v_distance);
end;
$$;
-- (create or replace keeps the existing permissions of mark_attendance)

commit;
