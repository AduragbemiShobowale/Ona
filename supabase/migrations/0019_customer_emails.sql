-- 0019: e-mails to customers about their orders.
--
-- The Gmail account set up in Supabase Auth only sends sign-up and password e-mails; nothing sent
-- order e-mails. Now:
--   * order changes put an e-mail in email_outbox, addressed to the e-mail the business typed,
--     so a customer without an Ọ̀nà account hears about the order too;
--   * every minute, if anything is waiting, the database calls the send-emails edge function,
--     which sends through Gmail (secrets SMTP_USER and SMTP_PASS) and marks each one sent;
--   * the daily cap (setting email_daily_cap) stops a runaway; unsent e-mails wait, nothing is lost.
-- E-mails never contain a code: the delivery code is shown only inside the app (code_value()).
--
-- Which changes send an e-mail: order sent · out for delivery · delivered · couldn't deliver · cancelled.
-- Addresses on reserved test domains (.invalid, .test: the sample and demo accounts) are skipped.

create table email_outbox (
  id bigserial primary key,
  to_email text not null,
  kind text not null,
  subject text not null,
  body text not null,
  link text,
  order_id uuid references orders(id) on delete set null,
  created_at timestamptz not null default now(),
  attempts int not null default 0,
  last_error text,
  locked_until timestamptz,
  sent_at timestamptz
);
create index email_outbox_waiting_idx on email_outbox (created_at) where sent_at is null;
alter table email_outbox enable row level security;   -- no policies: only the functions below read it

insert into settings (key, value, description) values
  ('app_url', '"https://onairin.vercel.app"', 'Address of the app, used in e-mail links')
on conflict (key) do nothing;
update settings set value = '300', description = 'Most e-mails sent in 24 hours (Gmail allows about 500, and sign-in e-mails share it)'
 where key = 'email_daily_cap' and description like 'Resend%';
insert into private.secrets values ('email_hook_key', encode(extensions.gen_random_bytes(24), 'hex')) on conflict do nothing;

-- ---------------------------------------------------------------- what goes in the outbox
create or replace function queue_order_email() returns trigger
language plpgsql security definer set search_path = public as $$
declare biz text; url text := coalesce(setting('app_url') #>> '{}', '') || '/orders/' || new.id; win text; who text; k text; subj text; msg text;
begin
  if tg_op = 'UPDATE' and new.status is not distinct from old.status then return new; end if;
  -- reserved test domains (sample and demo accounts) cannot receive mail; sending would bounce
  if new.customer_email ~* '\.(invalid|test|example|localhost)$' then return new; end if;
  select name into biz from businesses where id = new.business_id;
  win := to_char(new.window_start at time zone 'Africa/Lagos', 'Dy DD Mon, HH24:MI') || '–' || to_char(new.window_end at time zone 'Africa/Lagos', 'HH24:MI');
  who := coalesce('Hello ' || nullif(split_part(trim(coalesce(new.customer_name,'')), ' ', 1), '') || ',', 'Hello,');
  if tg_op = 'INSERT' then
    k := 'order_sent';
    subj := biz || ' sent you an order (' || new.ref || ')';
    msg := who || E'\n\n' || biz || ' has sent you an order through Ọ̀nà. Order number: ' || new.ref || E'.\nDelivery window: ' || win || '.' ||
           case when new.drop_address is null then E'\n\nTell us where to deliver it: open the order and choose your address.' else '' end ||
           E'\n\nTrack it here: ' || url ||
           E'\n\nNo Ọ̀nà account yet? Sign up with this e-mail address (' || new.customer_email || ') and the order will be waiting for you.' ||
           E'\n\nYou pay ' || biz || ' for the goods directly. Ọ̀nà only delivers.';
  elsif new.status = 'out_for_delivery' and old.status = 'rider_at_shop' then
    k := 'out_for_delivery';
    subj := 'On its way: ' || new.ref;
    msg := who || E'\n\nYour order ' || new.ref || ' from ' || biz || ' has been picked up and is on its way. Delivery window: ' || win || '.' ||
           E'\n\nWhen the rider arrives, give them your delivery code. You will find it in the order (sign in with this e-mail address):\n' || url ||
           E'\n\nNever share the code before the rider is with you.';
  elsif new.status = 'delivered' and old.status <> 'claim_open' then
    k := 'delivered';
    subj := 'Delivered: ' || new.ref;
    msg := who || E'\n\nYour order ' || new.ref || ' from ' || biz || ' has been delivered. Thank you.' ||
           E'\n\nHow did it go? Rate the delivery or report a problem here:\n' || url;
  elsif new.status = 'failed_delivery' then
    k := 'failed_delivery';
    subj := 'We couldn''t deliver ' || new.ref;
    msg := who || E'\n\nOur rider could not deliver your order ' || new.ref || ' from ' || biz || '.' ||
           E'\nThe parcel goes back to the business, who will arrange another delivery with you.\n\nDetails: ' || url;
  elsif new.status = 'cancelled' then
    k := 'cancelled';
    subj := 'Cancelled: ' || new.ref;
    msg := who || E'\n\nYour order ' || new.ref || ' from ' || biz || ' was cancelled. Contact ' || biz || ' if you were not expecting this.' ||
           E'\n\nDetails: ' || url;
  else
    return new;
  end if;
  insert into email_outbox (to_email, kind, subject, body, link, order_id)
  values (lower(new.customer_email), k, subj, msg || E'\n\n— Ọ̀nà deliveries', url, new.id);
  return new;
end $$;
revoke all on function queue_order_email() from public, anon, authenticated;

create trigger orders_email_insert after insert on orders for each row execute function queue_order_email();
create trigger orders_email_status after update of status on orders for each row execute function queue_order_email();

-- ---------------------------------------------------------------- for the send-emails edge function (service role only)
create or replace function email_key_ok(p_key text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(p_key = (select value from private.secrets where key = 'email_hook_key'), false)
$$;

create or replace function email_waiting(p_key text) returns int
language plpgsql stable security definer set search_path = public as $$
begin
  if not email_key_ok(p_key) then raise exception 'Not allowed.'; end if;
  return (select count(*) from email_outbox where sent_at is null and attempts < 5);
end $$;

-- Takes up to p_limit e-mails for five minutes, within the 24-hour cap.
create or replace function email_claim(p_key text, p_limit int default 20)
returns table (id bigint, to_email text, subject text, body text, link text)
language plpgsql security definer set search_path = public as $$
declare room int;
begin
  if not email_key_ok(p_key) then raise exception 'Not allowed.'; end if;
  room := greatest(0, setting_num('email_daily_cap')::int - (select count(*) from email_outbox where sent_at > now() - interval '24 hours'));
  return query
  update email_outbox e set locked_until = now() + interval '5 minutes', attempts = e.attempts + 1
   where e.id in (select x.id from email_outbox x
                   where x.sent_at is null and x.attempts < 5 and (x.locked_until is null or x.locked_until < now())
                   order by x.created_at limit least(coalesce(p_limit, 20), room)
                   for update skip locked)
  returning e.id, e.to_email, e.subject, e.body, e.link;
end $$;

create or replace function email_done(p_key text, p_id bigint, p_error text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not email_key_ok(p_key) then raise exception 'Not allowed.'; end if;
  update email_outbox set sent_at = case when p_error is null then now() end, last_error = p_error, locked_until = null where id = p_id;
end $$;

-- Called every minute by pg_cron: wakes the edge function only when something is waiting.
create or replace function email_kick() returns void
language plpgsql security definer set search_path = public as $$
begin
  if to_regproc('net.http_post') is null then return; end if;
  if not exists (select 1 from email_outbox where sent_at is null and attempts < 5 and (locked_until is null or locked_until < now())) then return; end if;
  execute 'select net.http_post(url := $1, headers := $2, body := ''{}''::jsonb)'
    using coalesce(setting('functions_url') #>> '{}', '') || '/send-emails',
          jsonb_build_object('Content-Type', 'application/json', 'x-ona-key', (select value from private.secrets where key = 'email_hook_key'));
end $$;

-- What the super admin sees: counts only (no addresses, no contents).
create or replace function email_status() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when has_role('super_admin') then jsonb_build_object(
    'waiting', (select count(*) from email_outbox where sent_at is null and attempts < 5),
    'failed', (select count(*) from email_outbox where sent_at is null and attempts >= 5),
    'sent_24h', (select count(*) from email_outbox where sent_at > now() - interval '24 hours'),
    'cap', setting_num('email_daily_cap'),
    'last_error', (select last_error from email_outbox where last_error is not null order by id desc limit 1),
    'last_sent', (select max(sent_at) from email_outbox)) end
$$;

revoke all on function email_key_ok(text), email_waiting(text), email_claim(text,int), email_done(text,bigint,text), email_kick()
  from public, anon, authenticated;
do $g$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function email_waiting(text), email_claim(text,int), email_done(text,bigint,text) to service_role;
  end if;
end $g$;
revoke all on function email_status() from public, anon;
grant execute on function email_status() to authenticated;

-- On Supabase: pg_net for the call, and the every-minute job.
do $outer$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_net') then
    create extension if not exists pg_net;
    insert into settings (key, value, description) values
      ('functions_url', to_jsonb('https://sezjhdfmgjndnbsjtsjp.supabase.co/functions/v1'::text), 'Where the edge functions run')
    on conflict (key) do nothing;
  end if;
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('ona-send-emails', '* * * * *', 'select public.email_kick()');
  end if;
end $outer$;
