-- Deposit rule timing change (Melisa, Dec 1 2026):
--   rejection moves from 00:00 to 01:00 on the appointment day,
--   reminder email goes out from 09:00 instead of 10:00 (3 days before).
-- Same function otherwise; the hourly cron job is unchanged.

create or replace function public._deposit_sweep()
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_go_live  date      := date '2026-12-05';   -- first appointment date the rule applies to
  now_local  timestamp := now() at time zone 'Europe/Skopje';
  v_today    date      := now_local::date;
  r          record;
  n_rejected int := 0;
  n_reminded int := 0;
begin
  -- 1. 01:00 rejection: unpaid manicure bookings for today, booked before today
  if extract(hour from now_local) >= 1 then
  for r in
    update public.bookings b
       set status = 'rejected', auto_rejected_at = now()
     where b.service = 'manicure'
       and b.status in ('pending', 'approved')
       and not b.deposit_paid
       and b.date = to_char(v_today, 'YYYY-MM-DD')
       and v_today >= v_go_live
       and (b.created_at at time zone 'Europe/Skopje') < v_today::timestamp
    returning b.id
  loop
    perform public._queue_booking_email(jsonb_build_object('event', 'auto_rejected', 'id', r.id));
    n_rejected := n_rejected + 1;
  end loop;
  end if;

  -- 2. reminder, 3 days before, from 09:00
  if extract(hour from now_local) >= 9 then
    for r in
      update public.bookings b
         set deposit_reminder_sent_at = now()
       where b.service = 'manicure'
         and b.status = 'approved'
         and not b.deposit_paid
         and b.deposit_reminder_sent_at is null
         and b.date = to_char(v_today + 3, 'YYYY-MM-DD')
         and v_today + 3 >= v_go_live
      returning b.id
    loop
      perform public._queue_booking_email(jsonb_build_object('event', 'deposit_reminder', 'id', r.id));
      n_reminded := n_reminded + 1;
    end loop;
  end if;

  return jsonb_build_object('rejected', n_rejected, 'reminded', n_reminded);
end;
$$;

