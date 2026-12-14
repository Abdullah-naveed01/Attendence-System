-- =====================================================================
-- WEB CLASSES: laptop backup location + fallback after 3 minutes
-- Run ONCE in the Supabase SQL editor (after web_location_lock.sql).
-- Test: sql/test_web_location_fallback.sql (rolls back).
-- Nothing is dropped except get_course_day_records, which is re-created
-- at once with one extra column (its return type changes).
--
-- Before: a class started from the web stayed "location pending" until
-- the teacher's phone locked it; students got LOCATION_PENDING until then.
-- Now:
--   - save_laptop_location(p_session_id, p_lat, p_lng, p_accuracy): the
--     web app saves the laptop's browser location as a BACKUP of a pending
--     class. It is not used during the first 3 minutes.
--   - session_location(p_session_id) (internal): decides how a class is
--     checked right now. ONE place for the rule:
--       phone      - centre from the teacher's phone (phone start or
--                    "Lock location"); radius = course radius
--       none       - no centre, not pending (admin class): no geofence
--       pending    - web class, less than 3 minutes since it became
--                    pending: students get LOCATION_PENDING (as before)
--       laptop     - still pending after 3 minutes and the laptop backup
--                    accuracy is 500 m or better: centre = laptop,
--                    radius = course radius + laptop accuracy
--       unverified - still pending after 3 minutes, no usable laptop
--                    backup: no distance check; the attendance row is
--                    saved with location_unverified = true
--   - mark_attendance uses session_location(). QR, enrolment, duplicate
--     and phone-binding checks are unchanged and come first. Fake GPS
--     (p_is_mock) is refused in every mode except "none" (admin class).
--   - get_session_location(p_session_id): the teacher's session screen
--     reads the mode ("Locked from phone", "Using laptop location",
--     "Location not verified").
--   - get_course_day_records: + location_unverified (the "unverified"
--     tag in Attendance Records).
-- The phone can still lock a class at any time, also after the fallback:
-- from then on the phone centre and the normal radius are used.
-- Not changed: phone start, admin sessions, lock_session_location, QR
-- refresh, one session per day, timetable lock, auto cards.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1. New columns (nothing removed)
-- ---------------------------------------------------------------------
alter table public.sessions
  add column if not exists location_pending_since timestamptz,  -- start of the 3 minutes
  add column if not exists laptop_lat      double precision,    -- laptop backup (web)
  add column if not exists laptop_lng      double precision,
  add column if not exists laptop_accuracy double precision;    -- metres

alter table public.attendance
  add column if not exists location_unverified boolean not null default false;


-- ---------------------------------------------------------------------
-- 2. start_session: ONE change in the web branch (marked CHANGED):
--    remember when the class became "location pending".
--    Phone start and admin start are exactly as before.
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
    -- teacher from the web, no location saved yet -> pending
    -- (students get LOCATION_PENDING until the phone locks it)
    -- CHANGED: the 3-minute clock starts when the class FIRST becomes
    -- pending; restarting a class that is already pending keeps it.
    update public.sessions
       set location_pending       = true,
           location_pending_since = case when location_pending
                                         then coalesce(location_pending_since, now())
                                         else now() end
     where id = v_session_id and teacher_lat is null;
  end if;

  return jsonb_build_object('ok', true, 'code', 'STARTED',
    'session_id', v_session_id, 'token', v_token, 'expires_at', v_expires,
    'resumed', v_resumed);
end;
$$;
-- (create or replace keeps the existing permissions of start_session)


-- ---------------------------------------------------------------------
-- 3. session_location (NEW, internal): how a class is checked right now
-- ---------------------------------------------------------------------
create or replace function public.session_location(p_session_id uuid)
returns table (
  location_mode text,              -- phone | none | pending | laptop | unverified
  center_lat    double precision,  -- null = no distance check
  center_lng    double precision,
  radius_m      integer,
  accuracy_m    double precision,  -- accuracy of the centre
  fallback_at   timestamptz)       -- pending only: when the fallback starts
language sql stable
set search_path = public
as $$
  select m.location_mode,
         case m.location_mode when 'phone'  then s.teacher_lat
                              when 'laptop' then s.laptop_lat end,
         case m.location_mode when 'phone'  then s.teacher_lng
                              when 'laptop' then s.laptop_lng end,
         case m.location_mode when 'phone'  then c.geofence_radius_m
                              when 'laptop' then c.geofence_radius_m
                                                 + ceil(s.laptop_accuracy)::integer end,
         case m.location_mode when 'phone'  then s.teacher_accuracy
                              when 'laptop' then s.laptop_accuracy end,
         case when s.location_pending
              then coalesce(s.location_pending_since, s.started_at)
                   + interval '3 minutes' end
  from public.sessions s
  join public.courses  c on c.id = s.course_id
  cross join lateral (
    select case
      when not s.location_pending and s.teacher_lat is not null then 'phone'
      when not s.location_pending then 'none'
      when now() < coalesce(s.location_pending_since, s.started_at)
                   + interval '3 minutes' then 'pending'
      when s.laptop_accuracy is not null and s.laptop_accuracy <= 500
           and s.laptop_lat is not null and s.laptop_lng is not null then 'laptop'
      else 'unverified'
    end as location_mode
  ) m
  where s.id = p_session_id;
$$;

-- Internal like geo_distance_m: the app cannot call it.
revoke execute on function public.session_location(uuid) from public, anon, authenticated;
grant  execute on function public.session_location(uuid) to service_role;


-- ---------------------------------------------------------------------
-- 4. save_laptop_location (NEW): the web app's backup location
-- ---------------------------------------------------------------------
create or replace function public.save_laptop_location(
  p_session_id uuid,
  p_lat        double precision,
  p_lng        double precision,
  p_accuracy   double precision)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_course  uuid;
  v_active  boolean;
  v_pending boolean;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;

  select course_id, is_active, location_pending
    into v_course, v_active, v_pending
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

  -- Only a class that waits for its location needs a backup
  if not v_pending then
    return jsonb_build_object('ok', false, 'code', 'NOT_PENDING');
  end if;

  if p_lat is null or p_lng is null
     or p_lat not between -90 and 90 or p_lng not between -180 and 180
     or p_accuracy is null or p_accuracy <= 0 then
    return jsonb_build_object('ok', false, 'code', 'LOCATION_REQUIRED');
  end if;

  -- Saved whatever the accuracy; session_location() decides if it is used
  update public.sessions
     set laptop_lat      = p_lat,
         laptop_lng      = p_lng,
         laptop_accuracy = p_accuracy
   where id = p_session_id;

  return jsonb_build_object('ok', true, 'code', 'SAVED', 'accuracy', p_accuracy);
end;
$$;

revoke execute on function public.save_laptop_location(uuid, double precision,
  double precision, double precision) from public, anon;
grant  execute on function public.save_laptop_location(uuid, double precision,
  double precision, double precision) to authenticated;


-- ---------------------------------------------------------------------
-- 5. get_session_location (NEW): the session screen's status line
-- ---------------------------------------------------------------------
create or replace function public.get_session_location(p_session_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  v_course uuid;
  v_laptop double precision;
  v_loc    record;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_AUTHENTICATED');
  end if;

  select course_id, laptop_accuracy into v_course, v_laptop
  from public.sessions where id = p_session_id;
  if v_course is null then
    return jsonb_build_object('ok', false, 'code', 'NOT_FOUND');
  end if;

  if not (public.my_role() = 'admin' or public.teaches_course(v_course)) then
    return jsonb_build_object('ok', false, 'code', 'NOT_ALLOWED');
  end if;

  select * into v_loc from public.session_location(p_session_id);

  return jsonb_build_object('ok', true, 'code', 'OK',
    'mode',              v_loc.location_mode,
    'accuracy_m',        v_loc.accuracy_m,
    'radius_m',          v_loc.radius_m,
    'laptop_accuracy_m', v_laptop,
    -- pending only: seconds until the fallback starts
    'fallback_in_s',     case when v_loc.location_mode = 'pending'
                              then greatest(0, ceil(extract(epoch from
                                     v_loc.fallback_at - now())))::integer end);
end;
$$;

revoke execute on function public.get_session_location(uuid) from public, anon;
grant  execute on function public.get_session_location(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- 6. mark_attendance: the location part uses session_location()
--    (marked CHANGED). Everything before it is exactly as before.
-- ---------------------------------------------------------------------
create or replace function public.mark_attendance(
  p_token     text,
  p_device_id text,
  p_lat       double precision default null,
  p_lng       double precision default null,
  p_accuracy  double precision default null,
  p_is_mock   boolean          default false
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
  v_loc          record;                    -- CHANGED: from session_location()
  v_distance     double precision;          -- null = no distance check
  v_unverified   boolean := false;          -- CHANGED: fallback without a centre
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

  -- CHANGED: how this class is checked right now. A web class waits at
  -- most 3 minutes for the phone; nothing is saved, no alert, the phone
  -- is not bound. After 3 minutes the laptop backup or "unverified" is used.
  select * into v_loc from public.session_location(v_session.id);
  if v_loc.location_mode = 'pending' then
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

  -- Fake GPS is refused whenever the class has a geofence or is unverified
  -- (admin classes, mode 'none', have no location rules at all)
  if v_loc.location_mode in ('phone', 'laptop', 'unverified')
     and coalesce(p_is_mock, false) then
    perform public.log_event('MOCK_LOCATION', 'high', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id,
                             jsonb_build_object('centre', v_loc.location_mode));
    return jsonb_build_object('ok', false, 'code', 'MOCK_LOCATION');
  end if;

  -- Distance check: centre from the phone, or from the laptop (fallback)
  if v_loc.location_mode in ('phone', 'laptop') then
    if p_lat is null or p_lng is null
       or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
      return jsonb_build_object('ok', false, 'code', 'LOCATION_REQUIRED');
    end if;

    if p_accuracy is null or p_accuracy > 100 then
      return jsonb_build_object('ok', false, 'code', 'LOCATION_INACCURATE');
    end if;

    v_distance := round(public.geo_distance_m(v_loc.center_lat, v_loc.center_lng,
                                              p_lat, p_lng)::numeric, 1);

    if v_distance > v_loc.radius_m then
      perform public.log_event('OUT_OF_RANGE', 'low', v_session.id, v_session.course_id, v_uid, v_owner, p_device_id,
                               jsonb_build_object('distance_m', v_distance, 'radius_m', v_loc.radius_m,
                                                  'accuracy_m', p_accuracy,
                                                  'centre', v_loc.location_mode));
      return jsonb_build_object('ok', false, 'code', 'OUT_OF_RANGE',
                                'distance_m', v_distance, 'radius_m', v_loc.radius_m);
    end if;
  elsif v_loc.location_mode = 'unverified' then
    -- No usable centre after 3 minutes: no distance check, flag the row
    v_unverified := true;
  end if;

  -- Save the scan (+ distance_m, + CHANGED: location_unverified)
  begin
    if v_status is null then
      insert into public.attendance (session_id, student_id, course_id, device_id, method,
                                     distance_m, location_unverified)
      values (v_session.id, v_uid, v_session.course_id, p_device_id, 'qr',
              v_distance, v_unverified);
    else
      update public.attendance
         set status = 'present', method = 'qr', device_id = p_device_id, marked_at = now(),
             edited_by = null, edited_at = null, edit_reason = null,
             distance_m = v_distance, location_unverified = v_unverified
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
           distance_m = v_distance, location_unverified = v_unverified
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

  return jsonb_build_object('ok', true, 'code', 'MARKED', 'distance_m', v_distance,
                            'location_unverified', v_unverified);
end;
$$;
-- (create or replace keeps the existing permissions of mark_attendance)


-- ---------------------------------------------------------------------
-- 7. get_course_day_records: + location_unverified
--    true = the student's present / late scan that day was saved
--    without a location check. Same rows and rules as before.
-- ---------------------------------------------------------------------
drop function public.get_course_day_records(uuid, date);

create function public.get_course_day_records(p_course_id uuid, p_class_date date)
returns table (student_id uuid, full_name text, email text, status text,
               method text, marked_at timestamptz, edited_by_name text,
               edited_at timestamptz, edit_reason text, session_id uuid,
               location_unverified boolean)
language sql stable security definer
set search_path = public
as $$
  select d.student_id,
         coalesce(p.full_name, '')::text,
         coalesce(p.email, '')::text,
         d.status, d.method, d.marked_at,
         ed.full_name::text, d.edited_at, d.edit_reason,
         d.first_session_id,
         coalesce((select bool_or(a.location_unverified)
                   from attendance a
                   join sessions s on s.id = a.session_id
                   where a.student_id = d.student_id
                     and s.course_id  = p_course_id
                     and (s.started_at at time zone 'Asia/Karachi')::date = p_class_date
                     and a.status in ('present', 'late')), false)
  from student_daily_attendance d
  join profiles p       on p.id = d.student_id
  left join profiles ed on ed.id = d.edited_by
  where d.course_id  = p_course_id
    and d.class_date = p_class_date
    and (public.my_role() = 'admin' or public.teaches_course(p_course_id))
  order by p.full_name;
$$;

revoke execute on function public.get_course_day_records(uuid, date) from public, anon;
grant  execute on function public.get_course_day_records(uuid, date) to authenticated;

commit;
