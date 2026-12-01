-- Manicure durations for the Dec 2026 price/option update (index.html: buildServiceTypeOpts / buildStyleOpts).
--   29 = Gel "Cleaning only (Gel Removal)" (30 min)
--   59 = One Color (1h)
--   89 = Design, Multidesign, and Gel + New Set with any style (1h30)
-- 90 stays accepted for a while so a page cached from before this change can still book.
-- Only the manicure duration list changed; the rest is create_booking as in 20261031120000.

create or replace function public.create_booking(
  p_service text, p_date text, p_time text, p_name text, p_phone text,
  p_email text, p_options text, p_channel text, p_lang text,
  p_nail_type text, p_service_type text, p_duration_minutes int
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  now_local timestamp := now() at time zone 'Europe/Skopje';
  v_date    date;
  v_start   int;
  v_step    int;
  v_scope   text[];
  v_name    text := btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
  v_phone   text := public._normalize_phone(p_phone);
  v_email   text := nullif(lower(btrim(coalesce(p_email, ''))), '');
  v_id      uuid;
begin
  -- ---- input ----
  if p_service is null or p_service not in ('manicure', 'pedicure', 'eyebrows', 'lipblush') then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'service');
  end if;
  if p_date is null or p_date !~ '^\d{4}-\d{2}-\d{2}$' then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'date');
  end if;
  begin
    v_date := p_date::date;
  exception when others then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'date');
  end;
  if v_date < now_local::date or v_date > now_local::date + 730 then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'date');
  end if;
  -- slot grid, as in the wizard: 08:00–22:00, every 15 min (eyebrows) or 30 min (others)
  if p_time is null or p_time !~ '^([01]\d|2[0-3]):[0-5]\d$' then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'time');
  end if;
  v_start := public._to_min(p_time);
  v_step  := case when p_service = 'eyebrows' then 15 else 30 end;
  if v_start < 480 or v_start > 1320 or (v_start - 480) % v_step <> 0 then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'time');
  end if;
  -- durations the wizard can produce for each service
  if p_duration_minutes is null or not (p_duration_minutes = any (case p_service
       when 'manicure' then array[29, 59, 89, 90]
       when 'pedicure' then array[59]
       when 'eyebrows' then array[14, 44]
       when 'lipblush' then array[119] end)) then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'duration');
  end if;
  if char_length(v_name) < 2 or char_length(v_name) > 100 then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'name');
  end if;
  if v_phone !~ '^\d{8,15}$' then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'phone');
  end if;
  if p_channel is null or p_channel not in ('email', 'whatsapp') then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'channel');
  end if;
  if v_email is not null and (char_length(v_email) > 254 or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$') then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'email');
  end if;
  if p_channel = 'email' and v_email is null then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'email');
  end if;
  if p_lang is null or p_lang not in ('sq', 'en', 'mk') then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'lang');
  end if;
  if char_length(coalesce(p_options, '')) > 300
     or char_length(coalesce(p_nail_type, '')) > 100
     or char_length(coalesce(p_service_type, '')) > 100 then
    return jsonb_build_object('ok', false, 'reason', 'invalid', 'field', 'options');
  end if;

  -- One booking at a time per day and chair, so two people can't take the same slot.
  perform pg_advisory_xact_lock(hashtext('booking:' || p_date || ':' ||
    case when p_service = 'pedicure' then 'pedicure' else 'main' end));

  -- ---- slot, with the wizard's rules ----
  -- past (today: slots up to now are unavailable)
  if v_date + make_interval(mins => v_start) <= now_local then
    return jsonb_build_object('ok', false, 'reason', 'slot_taken');
  end if;
  -- blocked day: pedicure honours only pedicure blocks; others only "all services" (NULL) blocks
  if exists (
    select 1 from public.blocked_days d
    where d.date = p_date
      and (case when p_service = 'pedicure' then d.service = 'pedicure' else d.service is null end)
  ) then
    return jsonb_build_object('ok', false, 'reason', 'slot_taken');
  end if;
  -- blocked hour at the start time: pedicure → pedicure blocks; others → NULL or own service
  if exists (
    select 1 from public.blocked_hours h
    where h.date = v_date and h.time = p_time
      and (case when p_service = 'pedicure' then h.service = 'pedicure'
                else (h.service is null or h.service = p_service) end)
  ) then
    return jsonb_build_object('ok', false, 'reason', 'slot_taken');
  end if;
  -- overlap with any pending or approved booking of the same chair
  -- (manicure, eyebrows and lip blush share Melisa; pedicure is separate)
  v_scope := case when p_service = 'pedicure' then array['pedicure']
                  else array['manicure', 'eyebrows', 'lipblush'] end;
  if exists (
    select 1 from public.bookings b
    where b.date = p_date
      and b.service = any (v_scope)
      and b.status in ('pending', 'approved')
      and b.time ~ '^\d{1,2}:\d{2}$'
      and public._to_min(b.time) < v_start + p_duration_minutes
      and public._to_min(b.time) + coalesce(nullif(b.duration_minutes, 0),
            case b.service when 'manicure' then 59 when 'pedicure' then 59
                           when 'eyebrows' then 15 when 'lipblush' then 119 else 60 end) > v_start
  ) then
    return jsonb_build_object('ok', false, 'reason', 'slot_taken');
  end if;

  -- ---- at most 3 upcoming pending bookings per phone ----
  if (
    select count(*) from public.bookings b
    where b.status = 'pending'
      and b.date >= to_char(now_local::date, 'YYYY-MM-DD')
      and public._normalize_phone(b.phone) = v_phone
  ) >= 3 then
    return jsonb_build_object('ok', false, 'reason', 'too_many_pending');
  end if;

  insert into public.bookings
    (service, date, time, name, phone, email, options, status, channel, lang,
     nail_type, service_type, duration_minutes)
  values
    (p_service, p_date, p_time, v_name, v_phone, v_email, nullif(p_options, ''), 'pending', p_channel, p_lang,
     nullif(p_nail_type, ''), nullif(p_service_type, ''), p_duration_minutes)
  returning id into v_id;

  -- studio "new request" email (+ customer "awaiting confirmation" for email bookings)
  perform public._queue_booking_email(jsonb_build_object('event', 'new_booking', 'id', v_id));

  return jsonb_build_object('ok', true, 'id', v_id);
end;
$$;
