-- Deposit deadline moves to 3 days before the appointment (Melisa, Dec 11 2026).
-- Manicure only, all times Europe/Skopje. D = appointment day.
--   Booked before D-3: reminder at 00:01 on D-3 (approved + unpaid),
--                      rejection at 23:59 on D-3 (pending/approved + unpaid).
--   Booked on D-3 or later: no reminder; rejection 24h after booking. If those 24h
--                      end after the appointment starts, it is never auto-rejected.
-- Appointments before 2026-12-15 keep the old rule (01:00 on the appointment day),
-- because their clients already got the old reminder.
-- The job runs at :01 and :59 every hour; a missed run is caught up by the next one,
-- and the 24h rejection happens at the first run after the 24h are over.
-- The email function works out the same 24h deadline (depositDeadline in index.ts).

create or replace function public._deposit_sweep()
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_new_rule text      := '2026-12-15';   -- first appointment date on the new rule
  now_local  timestamp := now() at time zone 'Europe/Skopje';
  v_today    text      := to_char(now_local, 'YYYY-MM-DD');
  v_minute   text      := to_char(now_local, 'YYYY-MM-DD HH24:MI');
  v_remind   text      := to_char(now_local + interval '3 days', 'YYYY-MM-DD');
  -- latest appointment date whose D-3 23:59 has passed
  v_due      text      := to_char(now_local + interval '2 days 1 minute', 'YYYY-MM-DD');
  r          record;
  n_rejected int := 0;
  n_reminded int := 0;
begin
  -- 1. rejection
  for r in
    update public.bookings b
       set status = 'rejected', auto_rejected_at = now()
     where b.service = 'manicure'
       and b.status in ('pending', 'approved')
       and not b.deposit_paid
       and (
         -- old rule, appointments up to 14 Dec
         (b.date < v_new_rule and b.date = v_today
          and extract(hour from now_local) >= 1
          and to_char(b.created_at at time zone 'Europe/Skopje', 'YYYY-MM-DD') < v_today)
         or
         -- new rule, never once the appointment has started
         (b.date >= v_new_rule and b.date || ' ' || b.time > v_minute
          and case
                when to_char((b.created_at at time zone 'Europe/Skopje') + interval '3 days', 'YYYY-MM-DD') < b.date
                  then b.date <= v_due
                else b.created_at + interval '24 hours' <= now()
              end)
       )
    returning b.id
  loop
    perform public._queue_booking_email(jsonb_build_object('event', 'auto_rejected', 'id', r.id));
    n_rejected := n_rejected + 1;
  end loop;

  -- 2. reminder on D-3, only to clients who booked before D-3
  for r in
    update public.bookings b
       set deposit_reminder_sent_at = now()
     where b.service = 'manicure'
       and b.status = 'approved'
       and not b.deposit_paid
       and b.deposit_reminder_sent_at is null
       and b.date = v_remind
       and b.date >= v_new_rule
       and to_char(b.created_at at time zone 'Europe/Skopje', 'YYYY-MM-DD') < v_today
    returning b.id
  loop
    perform public._queue_booking_email(jsonb_build_object('event', 'deposit_reminder', 'id', r.id));
    n_reminded := n_reminded + 1;
  end loop;

  return jsonb_build_object('rejected', n_rejected, 'reminded', n_reminded);
end;
$$;

revoke all on function public._deposit_sweep() from public, anon, authenticated;

-- same job name, so this replaces the hourly schedule
select cron.schedule('melisa-deposit-sweep', '1,59 * * * *', $$select public._deposit_sweep()$$);
