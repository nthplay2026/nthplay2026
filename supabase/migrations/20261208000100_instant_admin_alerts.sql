-- =============================================================================
-- Instant phone alerts for admins.
-- * New-booking alerts read like a lock-screen preview: "New booking · Juan Dela
--   Cruz" / "Thu, Dec 10 7:00 PM – 8:00 PM … · ₱800 total · Receipt uploaded, tap
--   to verify". The total comes from the whole booking, so it is complete even
--   while a multi-hour receipt is still being recorded hour by hour.
-- * Every new in-app notification wakes the notification worker immediately (via
--   pg_net) instead of waiting for the once-a-minute run, so the phone alert
--   arrives within seconds. The minute job stays as the safety net.
-- =============================================================================
create or replace function public.add_user_notification(p_user uuid, p_type text, p_key text, p_booking uuid, p_payload jsonb)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_ref    text := coalesce(p_payload ->> 'booking_reference', '');
  v_amount text := '₱' || to_char(coalesce((p_payload ->> 'payment_amount')::numeric, (p_payload ->> 'total_amount')::numeric, 0), 'FM999,999,990.00');
  v_when   text := coalesce(p_payload ->> 'start_local', '');
  v_title  text;
  v_body   text;
  v_link   text := '/my-bookings/' || v_ref;
begin
  if p_user is null then return; end if;
  case p_type
    when 'admin_payment_submitted' then
      -- Lock-screen preview: who, when, the booking's full total (complete even while a
      -- multi-hour receipt is still being recorded hour by hour) and what to do.
      v_title := 'New booking · ' || coalesce(p_payload ->> 'customer_name', 'A customer');
      v_body  := format('%s · %s total · Receipt uploaded, tap to verify',
                        regexp_replace(replace(coalesce(nullif(p_payload ->> 'when_local', ''), v_when), '; ', ', '), ' \d{4} ', ' ', 'g'),
                        '₱' || to_char(coalesce((p_payload ->> 'total_amount')::numeric, 0), 'FM999,999,990.00'));
      v_link  := '/admin/bookings?ref=' || v_ref;
    when 'booking_confirmed' then
      v_title := 'Booking confirmed';
      v_body  := format('Your booking %s is confirmed. See you on the court!', v_ref);
    when 'payment_verified' then
      v_title := 'Payment verified';
      v_body  := format('We received your payment of %s for %s.', v_amount, v_ref);
    when 'payment_rejected' then
      v_title := 'Payment not verified';
      v_body  := format('We couldn''t verify your payment for %s.%s', v_ref,
                        coalesce(' ' || nullif(p_payload ->> 'review_note', ''), ''));
    when 'booking_rescheduled' then
      v_title := 'Booking rescheduled';
      v_body  := format('Your booking %s moved to %s.', v_ref, v_when);
    when 'booking_cancelled' then
      v_title := 'Booking cancelled';
      v_body  := format('Your booking %s (%s) was cancelled.%s', v_ref, v_when,
                        coalesce(' Reason: ' || nullif(p_payload ->> 'cancellation_reason', ''), ''));
    when 'admin_new_booking' then
      v_title := 'New booking · ' || coalesce(p_payload ->> 'customer_name', 'A customer');
      v_body  := format('%s · %s total',
                        regexp_replace(replace(coalesce(nullif(p_payload ->> 'when_local', ''), v_when), '; ', ', '), ' \d{4} ', ' ', 'g'),
                        '₱' || to_char(coalesce((p_payload ->> 'total_amount')::numeric, 0), 'FM999,999,990.00'));
      v_link  := '/admin/bookings?ref=' || v_ref;
    when 'backup_reminder' then
      v_title := 'Time to back up';
      v_body  := case when nullif(p_payload ->> 'last_backup_local', '') is null
                      then 'No backup has been downloaded yet. Download one from Settings > Backup.'
                      else format('The last backup was on %s. Download a new one from Settings > Backup.', p_payload ->> 'last_backup_local') end;
      v_link  := '/admin/settings?tab=backup';
    else
      return;   -- other types are email-only (or switched off)
  end case;

  insert into public.user_notifications (user_id, kind, title, body, link, booking_id, dedupe_key)
  values (p_user, p_type, v_title, v_body, v_link, p_booking, 'app:' || p_key)
  on conflict (dedupe_key) do update set title = excluded.title, body = excluded.body
    where user_notifications.read_at is null and user_notifications.pushed_at is null;
end $$;

revoke all on function public.add_user_notification(uuid, text, text, uuid, jsonb) from public, anon, authenticated;

create or replace function public.wake_notification_worker()
returns trigger language plpgsql security definer set search_path = public, extensions, pg_temp as $$
begin
  begin
    perform net.http_post(
      url     := (select decrypted_secret from vault.decrypted_secrets where name = 'nthplay_notify_url'),
      headers := jsonb_build_object('Content-Type', 'application/json',
                   'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'nthplay_cron_secret')),
      body    := '{}'::jsonb);
  exception when others then
    null;   -- best effort: the minute job still delivers it
  end;
  return null;
end $$;
revoke all on function public.wake_notification_worker() from public, anon, authenticated;

drop trigger if exists user_notifications_wake_worker on public.user_notifications;
create trigger user_notifications_wake_worker after insert on public.user_notifications
  for each statement execute function public.wake_notification_worker();