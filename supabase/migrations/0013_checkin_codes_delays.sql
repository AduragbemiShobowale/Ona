-- 0013: rider check-in, locked codes, route delays, clearer payment message.
--
-- 1. arrive_stop: until now a rider could check in from anywhere when the phone gave no location
--    (permission off, no signal) or the shop had no map pin. Now: within 150 m of a shop / 300 m of a
--    drop-off, check in as before; further away or with no location, the rider must give a reason,
--    which Operations sees as a rider problem. (Owner's choice: warn and allow with a reason.)
-- 2. reissue_delivery_code: after five wrong tries the delivery code locks. Operations can now send
--    the customer a new code instead of only overriding by phone.
-- 3. notify_route_delay: Operations tells every customer and shop on a route about a delay in minutes.
-- 4. The owner's "payment confirmed" message says what happens next.

drop function if exists arrive_stop(uuid, numeric, numeric);
create or replace function arrive_stop(p_stop uuid, p_lat numeric default null, p_lng numeric default null, p_reason text default null) returns void
language plpgsql security definer set search_path = public as $$
declare st route_stops; rt routes; b businesses; o orders; d numeric; far text;
begin
  select * into st from route_stops where id = p_stop for update;
  select * into rt from routes where id = st.route_id;
  if rt.id is null or rt.rider_id <> auth.uid() or rt.status <> 'active' then raise exception 'Accept the route first.'; end if;
  if st.arrived_at is not null then return; end if;
  if st.kind = 'pickup' then
    select * into b from businesses where id = st.business_id;
    d := distance_km(b.pickup_lat, b.pickup_lng, p_lat, p_lng);
    far := case when d is null then 'we could not check your location' when d > 0.15 then 'you are about ' || round(d * 1000) || ' m from the shop' end;
    if far is not null and length(trim(coalesce(p_reason,''))) < 3 then raise exception 'FAR: %. Say why you are checking in, or check in when you get there.', far; end if;
    if far is not null then perform raise_issue('rider_problem', (select id from orders where route_id = rt.id and business_id = st.business_id limit 1),
         'Checked in at the shop although ' || far || ': ' || trim(p_reason), rt.id); end if;
    update route_stops set arrived_at = now() where id = st.id;
    for o in select * from orders where route_id = rt.id and business_id = st.business_id and status = 'rider_assigned' loop
      perform move_order(o.id, 'rider_at_shop', 'Rider checked in');
    end loop;
    perform notify_business(st.business_id, 'rider_at_shop', (select full_name from profiles where id = auth.uid()) || ' is at your door',
      'The 10 free minutes have started. Hand over the bags and read out the pickup code.', '/');
  else
    select * into o from orders where id = coalesce(st.order_id, (select order_id from route_stops where id = st.id));
    d := distance_km(o.drop_lat, o.drop_lng, p_lat, p_lng);
    far := case when d is null then 'we could not check your location' when d > 0.3 then 'you are about ' || round(d * 1000) || ' m from the drop-off' end;
    if far is not null and length(trim(coalesce(p_reason,''))) < 3 then raise exception 'FAR: %. Say why you are checking in, or check in when you get there.', far; end if;
    if far is not null then perform raise_issue('rider_problem', o.id, 'Checked in at the customer although ' || far || ': ' || trim(p_reason), rt.id); end if;
    update route_stops set arrived_at = now() where id = st.id;
    if o.id is not null then perform notify(o.customer_id, 'rider_arrived', 'Your rider is outside', 'Check the items, then give your delivery code.', '/orders/' || o.id); end if;
  end if;
end $$;

create or replace function review_payment(p_payment uuid, p_approve boolean, p_reason text default null) returns void
language plpgsql security definer set search_path = public as $$
declare pay payments; q dispatch_requests; o uuid;
begin
  if not has_role('super_admin') then raise exception 'Only the super admin confirms payments.'; end if;
  select * into pay from payments where id = p_payment for update;
  if pay.id is null or pay.status <> 'pending' then raise exception 'This receipt has already been handled.'; end if;
  select * into q from dispatch_requests where id = pay.request_id for update;
  if p_approve then
    update payments set status = 'confirmed', decided_by = auth.uid(), decided_at = now() where id = pay.id;
    update dispatch_requests set status = 'confirmed', confirmed_at = now() where id = q.id;
    perform release_to_dispatch(q.id);
    perform notify_business(q.business_id, 'payment_confirmed', 'Payment confirmed: ' || q.ref, 'Ọ̀nà is now finding a rider. The rider''s name and your pickup code appear on Home as soon as one is assigned.', '/');
  else
    if length(trim(coalesce(p_reason,''))) < 3 then raise exception 'Say why the receipt is rejected.'; end if;
    update payments set status = 'rejected', reject_reason = p_reason, decided_by = auth.uid(), decided_at = now() where id = pay.id;
    for o in select id from orders where request_id = q.id loop perform move_order(o, 'payment_rejected', p_reason); end loop;
    if q.attempts >= setting_num('max_receipt_attempts') then
      update dispatch_requests set status = 'closed' where id = q.id;
      update business_adjustments set request_id = null where request_id = q.id;
      for o in select id from orders where request_id = q.id loop perform move_order(o, 'packed', 'Request closed after 3 rejected receipts'); end loop;
      update orders set request_id = null where request_id = q.id;
      perform notify_business(q.business_id, 'request_closed', q.ref || ' closed', 'Three receipts were rejected. Your orders are back to Packed; request dispatch again.', '/payments');
    else
      -- the payment clock restarts for the re-upload
      update dispatch_requests set status = 'awaiting_payment', due_at = now() + make_interval(hours => setting_num('payment_window_hours')::int) where id = q.id;
      perform notify_business(q.business_id, 'payment_rejected', 'Receipt rejected: ' || q.ref, p_reason || '. Upload a new receipt.', '/payments');
    end if;
  end if;
  perform audit('payment', pay.id::text, case when p_approve then 'confirmed' else 'rejected' end, p_reason, null, null);
end $$;

-- ---------------------------------------------------------------- a new delivery code after a lock
create or replace function reissue_delivery_code(p_order uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
declare o orders;
begin
  if not has_role('operations') then raise exception 'Only Operations can send a new code.'; end if;
  if length(trim(coalesce(p_reason,''))) < 5 then raise exception 'Say why (e.g. how you confirmed it is the customer).'; end if;
  select * into o from orders where id = p_order for update;
  if o.id is null or o.status <> 'out_for_delivery' then raise exception 'The order is not out for delivery.'; end if;
  if not exists (select 1 from codes where order_id = o.id and kind = 'delivery' and used_at is null and locked_at is not null) then
    raise exception 'The delivery code is not locked.';
  end if;
  update codes set used_at = now() where order_id = o.id and kind = 'delivery' and used_at is null;   -- the locked code is retired
  perform make_code('delivery', o.id, null);
  update issues set status = 'resolved', resolution = 'New code sent: ' || trim(p_reason), resolved_by = auth.uid(), resolved_at = now()
   where order_id = o.id and kind = 'code_locked' and status = 'open';
  perform audit('order', o.id::text, 'delivery_code_reissued', p_reason, null, null);
  perform notify(o.customer_id, 'new_code', 'New delivery code for ' || o.ref, 'Ọ̀nà sent you a new code. Check the items, then read it to the rider.', '/orders/' || o.id);
  perform notify(o.rider_id, 'new_code', 'New code for ' || o.ref, 'The customer has a new delivery code. Ask them to read it to you.', '/');
end $$;

-- ---------------------------------------------------------------- tell everyone on a route about a delay
create or replace function notify_route_delay(p_route uuid, p_minutes int, p_reason text) returns int
language plpgsql security definer set search_path = public as $$
declare rt routes; o orders; n int := 0; why text := coalesce(nullif(trim(p_reason),''), 'a short delay');
begin
  if not has_role('operations') then raise exception 'Only Operations can do this.'; end if;
  if p_minutes is null or p_minutes < 5 or p_minutes > 180 then raise exception 'Give the delay in minutes (5 to 180).'; end if;
  select * into rt from routes where id = p_route;
  if rt.id is null or rt.status not in ('offered','active') then raise exception 'The route is not on the road.'; end if;
  for o in select * from orders where route_id = rt.id and status in ('rider_assigned','rider_at_shop','out_for_delivery','rider_changing') loop
    update orders set eta = greatest(coalesce(eta, now()), now()) + make_interval(mins => p_minutes) where id = o.id;
    perform notify(o.customer_id, 'delay', 'Your delivery is running about ' || p_minutes || ' minutes late', initcap(why) || '. Sorry for the wait.', '/orders/' || o.id);
    perform notify_business(o.business_id, 'delay', o.ref || ' about ' || p_minutes || ' minutes late', initcap(why) || '.', '/');
    n := n + 1;
  end loop;
  perform audit('route', rt.id::text, 'delay_notified', p_minutes || ' min: ' || why, null, null);
  return n;
end $$;
