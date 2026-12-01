-- 0017: cleared for dispatch.
--
-- Before Operations can put an order on a route, it must pass a checklist worked out by the
-- database. Blocking checks stop create_route(); warnings are shown but do not stop it. The
-- result is written to the audit log with the route, so it is on record that each order was
-- cleared and by whom.
--
--   blocking: business active · pickup address on file · packed by the business · delivery fee confirmed
--             · delivery address set · delivery code ready (not locked)
--   warning:  customer phone on file · delivery window not over
--
-- create_route() also records the hub the rider starts from (0015).

create or replace function dispatch_checks(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare o orders; b businesses; ph text; chk jsonb := '[]'::jsonb;
begin
  select * into o from orders where id = p_order;
  if o.id is null then return null; end if;
  select * into b from businesses where id = o.business_id;
  ph := coalesce(nullif(o.drop_phone,''), (select nullif(phone,'') from profiles where id = o.customer_id),
                 (select nullif(a.phone,'') from customer_addresses a where a.customer_id = o.customer_id order by a.is_default desc, a.created_at limit 1));
  chk := jsonb_build_array(
    jsonb_build_object('key','business','label','Business is active','blocking',true,'ok',coalesce(b.active,false)),
    jsonb_build_object('key','pickup','label','Pickup address on file','blocking',true,'ok',length(trim(coalesce(b.pickup_address,''))) >= 5),
    jsonb_build_object('key','packed','label','Packed by the business','blocking',true,
                       'ok',exists (select 1 from order_events e where e.order_id = o.id and e.to_status = 'packed')),
    jsonb_build_object('key','paid','label','Delivery fee confirmed','blocking',true,
                       'ok',o.status = 'ready_for_pickup' and exists (select 1 from dispatch_requests q where q.id = o.request_id and q.status = 'confirmed')),
    jsonb_build_object('key','address','label','Delivery address set','blocking',true,'ok',length(trim(coalesce(o.drop_address,''))) >= 5),
    jsonb_build_object('key','code','label','Delivery code ready','blocking',true,
                       'ok',exists (select 1 from codes c where c.order_id = o.id and c.kind = 'delivery' and c.used_at is null and c.locked_at is null)),
    jsonb_build_object('key','phone','label','Customer phone on file','blocking',false,'ok',ph is not null),
    jsonb_build_object('key','window','label','Delivery window not over','blocking',false,'ok',o.window_end > now())
  );
  return jsonb_build_object('order_id', o.id, 'ref', o.ref, 'checks', chk,
    'cleared', not exists (select 1 from jsonb_array_elements(chk) x where (x->>'blocking')::boolean and not (x->>'ok')::boolean),
    'warnings', (select count(*) from jsonb_array_elements(chk) x where not (x->>'blocking')::boolean and not (x->>'ok')::boolean));
end $$;

-- Operations: the checklist for a set of orders (the Dispatch queue).
create or replace function dispatch_checklist(p_orders uuid[]) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when has_role('operations') then coalesce(jsonb_agg(dispatch_checks(x) order by x), '[]'::jsonb) end
  from unnest(p_orders) x
$$;

create or replace function create_route(p_rider uuid, p_orders uuid[], p_suggested boolean default false, p_note text default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare rt uuid; rref text; veh vehicles; rider profiles; need int; maxv int; bz uuid; s uuid; i int := 0; o orders; bad text;
        hub uuid; checks jsonb;
begin
  if not has_role('operations') then raise exception 'Only Operations assigns riders.'; end if;
  if coalesce(array_length(p_orders,1),0) = 0 then raise exception 'Choose the orders for this route.'; end if;
  select string_agg(ref, ', ') into bad from orders where id = any(p_orders) and status <> 'ready_for_pickup';
  if bad is not null then raise exception 'These orders are not ready for pickup: %.', bad; end if;

  -- cleared for dispatch: every blocking check must pass
  select jsonb_agg(dispatch_checks(x)) into checks from unnest(p_orders) x;
  select string_agg((c->>'ref') || ' (' || (select string_agg(lower(k->>'label'), ', ') from jsonb_array_elements(c->'checks') k
                                            where (k->>'blocking')::boolean and not (k->>'ok')::boolean) || ')', '; ')
    into bad from jsonb_array_elements(checks) c where not (c->>'cleared')::boolean;
  if bad is not null then raise exception 'Not cleared for dispatch: %.', bad; end if;

  select * into rider from profiles where id = p_rider and role = 'rider' and status = 'active';
  if rider.id is null then raise exception 'Rider not found.'; end if;
  select v.* into veh from riders r join vehicles v on v.id = r.vehicle_id where r.profile_id = p_rider
    and r.availability = 'available' and (r.licence_expiry is null or r.licence_expiry >= current_date);
  if veh.id is null then raise exception '% is not available (off, paused, on a trip, no vehicle, or licence expired).', rider.full_name; end if;
  select hub_id into hub from riders where profile_id = p_rider;
  select sum(bags), max(vehicle_rank(vehicle_type)) into need, maxv from orders where id = any(p_orders);
  if need > veh.capacity_bags then raise exception 'That is % bags; % (%) carries %.', need, rider.full_name, veh.plate, veh.capacity_bags; end if;
  if vehicle_rank(veh.type) < maxv then raise exception 'These orders need a bigger vehicle than a %.', veh.type; end if;

  insert into routes (rider_id, vehicle_id, suggested, note, created_by, hub_id)
  values (p_rider, veh.id, p_suggested, p_note, auth.uid(), hub) returning id, ref into rt, rref;
  perform audit('route', rt::text, 'cleared_for_dispatch', rref || ' to ' || rider.full_name, null,
                jsonb_build_object('orders', checks, 'hub', hub));
  -- one pickup stop (and one pickup code) per business on the route
  for bz in select business_id from orders where id = any(p_orders) group by business_id order by min(created_at) loop
    i := i + 1;
    insert into route_stops (route_id, seq, kind, business_id) values (rt, i, 'pickup', bz) returning id into s;
    perform make_code('pickup', null, s);
  end loop;
  for o in select * from orders where id = any(p_orders) order by window_end, created_at loop
    i := i + 1;
    insert into route_stops (route_id, seq, kind, order_id) values (rt, i, 'drop', o.id);
    update orders set route_id = rt, rider_id = p_rider where id = o.id;
    perform move_order(o.id, 'rider_assigned', 'Cleared for dispatch · route ' || rref || ' to ' || rider.full_name);
    perform notify(o.customer_id, 'rider_assigned', 'Rider assigned for ' || o.ref,
      rider.full_name || ' · ' || initcap(veh.type::text) || ' ' || veh.plate, '/orders/' || o.id);
  end loop;
  for bz in select distinct business_id from orders where id = any(p_orders) loop
    perform notify_business(bz, 'rider_assigned', 'Rider on the way: ' || rider.full_name,
      initcap(veh.type::text) || ' ' || veh.plate || '. Have the bags ready and the pickup code to hand.', '/');
  end loop;
  update riders set availability = 'on_trip' where profile_id = p_rider;
  perform notify(p_rider, 'route_offered', 'New route ' || rref, i || ' stops. Open My route to accept.', '/');
  return rt;
end $$;

revoke all on function dispatch_checks(uuid) from public, anon, authenticated;
revoke all on function dispatch_checklist(uuid[]) from public, anon;
grant execute on function dispatch_checklist(uuid[]) to authenticated;
