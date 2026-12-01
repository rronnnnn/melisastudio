-- Manicure deposit rule (Melisa, Nov 26 + Dec 1 2026).
--   Reminder: 3 days before the appointment, to APPROVED manicure bookings whose
--             deposit is not paid (email to the client, sent from 10:00 local).
--   Rejection: at 00:00 on the appointment day, PENDING or APPROVED manicure bookings
--             whose deposit is not paid become 'rejected' (row kept, auto_rejected_at
--             set); the client and the studio both get an email.
--   Bookings made on the appointment day itself are never auto-rejected.
--   Short-notice bookings (made < 3 days ahead) get no reminder; the admin panel
--   tints them red in the last 24h instead (index.html: isDepositDue).
-- Runs hourly, so a missed run catches up and summer/winter time needs no handling.
-- Applies only to appointments on or after v_go_live, so older bookings whose
-- deposit switch was never used are left alone.

alter table public.bookings
  add column if not exists auto_rejected_at timestamptz,
  add column if not exists deposit_reminder_sent_at timestamptz;

create extension if not exists pg_cron;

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
  -- 1. 00:00 rejection: unpaid manicure bookings for today, booked before today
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

  -- 2. reminder, 3 days before, not at night
  if extract(hour from now_local) >= 10 then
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

revoke all on function public._deposit_sweep() from public, anon, authenticated;

-- every hour on the hour (UTC); 00:00 Skopje is covered by the 22:00/23:00 UTC run
select cron.schedule('melisa-deposit-sweep', '0 * * * *', $$select public._deposit_sweep()$$);
