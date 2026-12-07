-- =====================================================================
-- geofencing.sql   (one transaction - all or nothing)
-- A student can mark attendance only near the teacher (inside the
-- classroom area). The distance is calculated on the SERVER.
--
-- PART 1  New columns (all nullable / with default; no data changes):
--           sessions.teacher_lat, teacher_lng, teacher_accuracy
--           courses.geofence_radius_m   (default 100, allowed 50-300)
--           attendance.distance_m       (student's distance, for records)
-- PART 2  geo_distance_m(): haversine distance in metres (internal).
-- PART 3  start_session(course, lat, lng, accuracy)
--           - teachers MUST send a location (else LOCATION_REQUIRED),
--             accuracy must be 100 m or better (else LOCATION_INACCURATE)
--           - the admin may start without a location
--           - the location is saved on the session (new, running or
--             resumed the same day)
-- PART 4  mark_attendance(token, device, lat, lng, accuracy, is_mock)
--           all existing checks unchanged; the location checks run
--           after them, just before saving.
--
-- ONE version of each function: the old start_session(uuid) and
-- mark_attendance(text, text) are DROPPED and replaced, so there are no
-- duplicate overloads. The new parameters have defaults, so a call with
-- only the old parameters still works (that session simply has no
-- geofence if it has no teacher location).
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- PART 1. Columns
-- ---------------------------------------------------------------------
alter table public.sessions
  add column teacher_lat      double precision,
  add column teacher_lng      double precision,
  add column teacher_accuracy double precision;

alter table public.courses
  add column geofence_radius_m integer not null default 100
    constraint courses_geofence_radius_check
    check (geofence_radius_m between 50 and 300);

alter table public.attendance
  add column distance_m double precision;


-- ---------------------------------------------------------------------
-- PART 2. Distance in metres between two GPS points (haversine formula,
-- Earth radius 6 371 000 m). Internal: the app cannot call it.
-- ---------------------------------------------------------------------
create function public.geo_distance_m(
  p_lat1 double precision, p_lng1 double precision,
  p_lat2 double precision, p_lng2 double precision
) returns double precision
language sql
immutable
set search_path = public
as $$
  select 2 * 6371000 * asin(sqrt(
           power(sin(radians(p_lat2 - p_lat1) / 2), 2)
         + cos(radians(p_lat1)) * cos(radians(p_lat2))
           * power(sin(radians(p_lng2 - p_lng1) / 2), 2)));
$$;

revoke execute on function public.geo_distance_m(double precision, double precision,
                                                 double precision, double precision)
  from public, anon, authenticated;


-- ---------------------------------------------------------------------
-- PART 3. start_session: the deployed version + the parts marked NEW.
-- ---------------------------------------------------------------------
drop function public.start_session(uuid);

create function public.start_session(
  p_course_id uuid,
  p_lat       double precision default null,   -- NEW
  p_lng       double precision default null,   -- NEW
  p_accuracy  double precision default null    -- NEW
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_session_id uuid;
  v_resumed    boolean     := false;
  v_token      text        := replace(gen_random_uuid()::text, '-', '');
  v_expires    timestamptz := now() + interval '30 seconds';
  v_pk_now     timestamp   := now() at time zone 'Asia/Karachi';
  v_has_loc    boolean     := p_lat is not null and p_lng is not null;   -- NEW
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

  -- NEW: a teacher must send a usable location (the admin may skip it)
  if public.my_role() <> 'admin' then
    if not v_has_loc
       or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
      return jsonb_build_object('ok', false, 'code', 'LOCATION_REQUIRED');
    end if;
    if p_accuracy is null or p_accuracy > 100 then
      return jsonb_build_object('ok', false, 'code', 'LOCATION_INACCURATE');
    end if;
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

  -- NEW: save the teacher's location on the session (new, running or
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

revoke execute on function public.start_session(uuid, double precision, double precision, double precision)
  from public, anon;
grant execute on function public.start_session(uuid, double precision, double precision, double precision)
  to authenticated, service_role;


-- ---------------------------------------------------------------------
-- PART 4. mark_attendance: the deployed version + the parts marked NEW.
-- Order: login, device id, QR/session (today), enrolled, already marked,
-- device / proxy checks (all unchanged) -> NEW location checks -> save.
-- ---------------------------------------------------------------------
drop function public.mark_attendance(text, text);

create function public.mark_attendance(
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

revoke execute on function public.mark_attendance(text, text, double precision, double precision,
                                                  double precision, boolean)
  from public, anon;
grant execute on function public.mark_attendance(text, text, double precision, double precision,
                                                 double precision, boolean)
  to authenticated, service_role;

commit;

-- =====================================================================
-- CHECK (read-only) after running: exactly ONE row per function.
-- select oid::regprocedure from pg_proc
--  where proname in ('start_session', 'mark_attendance', 'geo_distance_m');
-- =====================================================================
