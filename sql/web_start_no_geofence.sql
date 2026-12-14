-- =====================================================================
-- WEB START WITHOUT LOCATION
-- Run ONCE in the Supabase SQL editor (after bulk_attendance.sql).
-- Test: sql/test_web_start_no_geofence.sql (rolls back).
--
-- Problem: a laptop's location is not accurate (LOCATION_INACCURATE),
-- so a teacher could not start a class from the web app.
--
-- Change (start_session only; same parameters, still ONE version):
--   A teacher who sends NO location at all (p_lat, p_lng and p_accuracy
--   all null) may now start the class. The session then has no teacher
--   location, so mark_attendance skips the geofence for it - exactly
--   like an admin session already works. The web app sends no location.
--   A teacher who sends a location (the phone app always does) is
--   checked exactly as before: LOCATION_REQUIRED for a bad / partial
--   location, LOCATION_INACCURATE above 100 m.
--
-- Not changed: timetable lock (NOT_SCHEDULED), one session per day,
-- CLASS_CLOSED for auto cards, QR refresh every 30 s, device binding,
-- fake GPS check, mark_attendance.
--
-- NOTE: the server cannot know if a call really comes from the web.
-- "Phone = location required" is enforced by the phone app; on the
-- server any teacher may now start without a location (geofence off for
-- that class). Such sessions are visible: sessions.teacher_lat is null.
-- =====================================================================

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
  -- CHANGED: NO location at all (web app) is allowed, like the admin:
  -- the session then has no teacher location -> geofence off.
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
           teacher_accuracy = p_accuracy
     where id = v_session_id;
  end if;

  return jsonb_build_object('ok', true, 'code', 'STARTED',
    'session_id', v_session_id, 'token', v_token, 'expires_at', v_expires,
    'resumed', v_resumed);
end;
$$;
-- (create or replace keeps the existing permissions of start_session)
