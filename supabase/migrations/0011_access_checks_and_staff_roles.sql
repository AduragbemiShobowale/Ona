-- 0011: fixes from the 30 November acceptance test.
--
-- 1. Access checks that compared with an empty value (NULL) quietly let the caller through:
--    "is this the caller's shop?" is unknown, not false, for anyone without a shop, and NOT(unknown)
--    never triggers the refusal. A customer or rider could therefore change any shop's details
--    (update_business), any order's delivery address (set_order_address), and read another
--    customer's order status, shop and rider (order_tracking). Every such comparison now counts
--    unknown as "no".
-- 2. Accounts made from the admin screens became customers: Supabase's account service now saves
--    the role (app metadata) after inserting the user, so the insert trigger never saw it. A second
--    trigger now applies the role when the metadata arrives, and existing affected accounts are repaired.
--    Only the service key can write app metadata, so users cannot use this to change their own role.

-- ---------------------------------------------------------------- access checks
create or replace function update_business(p_id uuid, p jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  -- the super admin edits any business; an owner edits their own pickup details
  if not (has_role('super_admin') or coalesce(p_id = my_business_id(), false)) then raise exception 'You cannot change this business.'; end if;
  update businesses set
    name = coalesce(nullif(trim(p->>'name'),''), name),
    sector = coalesce(p->>'sector', sector),
    phone = coalesce(p->>'phone', phone),
    pickup_address = coalesce(p->>'pickup_address', pickup_address),
    pickup_landmark = coalesce(p->>'pickup_landmark', pickup_landmark),
    pickup_lat = coalesce((p->>'pickup_lat')::numeric, pickup_lat),
    pickup_lng = coalesce((p->>'pickup_lng')::numeric, pickup_lng),
    zone = coalesce(p->>'zone', zone),
    hours = coalesce(p->>'hours', hours)
  where id = p_id;
end $$;

create or replace function set_order_address(p_order uuid, p_address jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare o orders; km numeric; biz businesses;
begin
  select * into o from orders where id = p_order for update;
  if o.id is null or not (coalesce(o.business_id = my_business_id(), false) or coalesce(o.customer_id = auth.uid() and has_role('customer'), false)) then
    raise exception 'Order not found.';
  end if;
  if o.status not in ('awaiting_address','received','waiting_restock','packed') then raise exception 'The address can no longer be changed.'; end if;
  if length(trim(coalesce(p_address->>'address',''))) < 5 then raise exception 'Enter the delivery address.'; end if;
  select * into biz from businesses where id = o.business_id;
  km := coalesce(distance_km(biz.pickup_lat, biz.pickup_lng, (p_address->>'lat')::numeric, (p_address->>'lng')::numeric), o.distance_km);
  update orders set drop_address = trim(p_address->>'address'), drop_landmark = p_address->>'landmark',
         drop_phone = coalesce(nullif(p_address->>'phone',''), drop_phone), drop_lat = (p_address->>'lat')::numeric,
         drop_lng = (p_address->>'lng')::numeric, zone = coalesce(nullif(p_address->>'zone',''), zone), distance_km = km
  where id = o.id;
  update order_charges set fee = fee_for(o.vehicle_type, km) where order_id = o.id;
  if o.status = 'awaiting_address' then
    perform move_order(o.id, 'received', case when has_role('customer') then 'Customer chose the address' else 'Business added the address' end);
    perform notify_business(o.business_id, 'address_chosen', 'Address chosen for ' || o.ref, 'You can pack it now.', '/orders?o=' || o.id);
  end if;
end $$;

create or replace function order_tracking(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare o orders; is_owner boolean; is_customer boolean; res jsonb;
begin
  select * into o from orders where id = p_order;
  is_owner := coalesce(o.business_id = my_business_id(), false);
  is_customer := coalesce(o.customer_id = auth.uid() and has_role('customer'), false);
  if o.id is null or not (is_owner or is_customer or has_role('operations')) then return null; end if;
  select jsonb_build_object(
    'status', o.status, 'eta', o.eta, 'late_reason', o.late_reason, 'window_start', o.window_start, 'window_end', o.window_end,
    'rider', (select jsonb_build_object('name', p.full_name, 'phone', case when is_customer or has_role('operations') then p.phone end,
                     'vehicle', v.type, 'plate', v.plate)
              from profiles p left join routes rt on rt.id = o.route_id left join vehicles v on v.id = rt.vehicle_id where p.id = o.rider_id),
    'location', case when o.status in ('rider_assigned','rider_at_shop','out_for_delivery','rider_changing') then
                  (select jsonb_build_object('lat', l.lat, 'lng', l.lng, 'at', l.at) from rider_locations l where l.route_id = o.route_id order by l.at desc limit 1) end,
    'pickup', (select jsonb_build_object('lat', b.pickup_lat, 'lng', b.pickup_lng, 'name', b.name) from businesses b where b.id = o.business_id),
    'drop', jsonb_build_object('lat', o.drop_lat, 'lng', o.drop_lng),
    'delivery_code', case when is_customer and o.status in ('ready_for_pickup','rider_assigned','rider_at_shop','out_for_delivery','rider_changing')
                       then (select code_value(c.id) from codes c where c.order_id = o.id and c.kind = 'delivery' and c.used_at is null order by c.created_at desc limit 1) end,
    'code_locked', exists (select 1 from codes c where c.order_id = o.id and c.kind = 'delivery' and c.locked_at is not null and c.used_at is null),
    'pickup_code', case when is_owner and o.status in ('rider_assigned','rider_at_shop')
                     then (select code_value(c.id) from route_stops s join codes c on c.stop_id = s.id and c.kind = 'pickup' and c.used_at is null
                           where s.route_id = o.route_id and s.business_id = o.business_id limit 1) end,
    'pickup_stop', case when is_owner then (select jsonb_build_object('id', s.id, 'arrived_at', s.arrived_at, 'extra_time', s.extra_time)
                     from route_stops s where s.route_id = o.route_id and s.business_id = o.business_id and s.kind = 'pickup' limit 1) end,
    'pickup_photo', case when is_owner or has_role('operations') then (select s.photo_path from route_stops s where s.route_id is not null and s.business_id = o.business_id and s.kind = 'pickup' and s.route_id in (select route_id from route_stops where order_id = o.id) order by s.done_at desc nulls last limit 1) end,
    'drop_photo', case when is_owner or has_role('operations') then (select s.photo_path from route_stops s where s.order_id = o.id and s.photo_path is not null order by s.done_at desc limit 1) end,
    'feedback', (select to_jsonb(f) from order_feedback f where f.order_id = o.id)
  ) into res;
  return res;
end $$;

create or replace function report_delay(p_order uuid, p_eta timestamptz, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
declare o orders;
begin
  select * into o from orders where id = p_order;
  if o.id is null or not (has_role('operations') or coalesce(o.rider_id = auth.uid(), false)) then raise exception 'Order not found.'; end if;
  if o.status not in ('rider_assigned','rider_at_shop','out_for_delivery','rider_changing') then raise exception 'The order is not on the road.'; end if;
  update orders set eta = p_eta, late_reason = case when p_eta > window_end then coalesce(nullif(trim(p_reason),''), 'traffic') else late_reason end where id = o.id;
  if p_eta > o.window_end then
    perform notify(o.customer_id, 'delay', coalesce(nullif(trim(p_reason),''), 'Heavy traffic'),
      'New estimate ' || to_char(p_eta at time zone 'Africa/Lagos', 'HH12:MIam') || ' for ' || o.ref || '.', '/orders/' || o.id);
    perform notify_business(o.business_id, 'delay', 'Late: ' || o.ref, coalesce(p_reason, 'traffic') || '. New estimate ' || to_char(p_eta at time zone 'Africa/Lagos', 'HH12:MIam'), '/');
    perform raise_issue('delay', o.id, coalesce(p_reason, 'traffic') || ' · new estimate ' || to_char(p_eta at time zone 'Africa/Lagos', 'HH24:MI'), o.route_id);
  end if;
end $$;

-- ---------------------------------------------------------------- role arrives after the insert
create or replace function apply_staff_role() returns trigger
language plpgsql security definer set search_path = public as $$
declare m jsonb := coalesce(new.raw_app_meta_data, '{}'::jsonb);
        r app_role := nullif(m->>'ona_role','')::app_role;
begin
  if r is null or r = 'customer' then return new; end if;
  -- only an account still at the default (customer) role is upgraded; nothing is ever downgraded here
  update profiles set role = r,
         business_id = case when r = 'owner' then nullif(m->>'business_id','')::uuid end,
         ops_lead = coalesce((m->>'ops_lead')::boolean, false),
         must_change_password = coalesce((m->>'must_change_password')::boolean, must_change_password),
         phone = coalesce(nullif(m->>'phone',''), phone)
   where id = new.id and role = 'customer';
  if r = 'rider' then
    insert into riders (profile_id, zone, licence_expiry)
    values (new.id, nullif(m->>'zone',''), nullif(m->>'licence_expiry','')::date)
    on conflict (profile_id) do nothing;
  end if;
  return new;
end $$;
revoke all on function apply_staff_role() from public, anon, authenticated;
drop trigger if exists on_auth_user_role_set on auth.users;
create trigger on_auth_user_role_set after update of raw_app_meta_data on auth.users
  for each row when (old.raw_app_meta_data->>'ona_role' is distinct from new.raw_app_meta_data->>'ona_role')
  execute function apply_staff_role();

-- repair the accounts already created this way (e.g. 30 November): same rule, applied once
update profiles p set role = (u.raw_app_meta_data->>'ona_role')::app_role,
       business_id = case when u.raw_app_meta_data->>'ona_role' = 'owner' then nullif(u.raw_app_meta_data->>'business_id','')::uuid end,
       ops_lead = coalesce((u.raw_app_meta_data->>'ops_lead')::boolean, false),
       must_change_password = coalesce((u.raw_app_meta_data->>'must_change_password')::boolean, p.must_change_password),
       phone = coalesce(nullif(u.raw_app_meta_data->>'phone',''), p.phone)
  from auth.users u
 where u.id = p.id and p.role = 'customer' and u.raw_app_meta_data->>'ona_role' in ('owner','rider','operations');
insert into riders (profile_id, zone, licence_expiry)
select u.id, nullif(u.raw_app_meta_data->>'zone',''), nullif(u.raw_app_meta_data->>'licence_expiry','')::date
  from auth.users u join profiles p on p.id = u.id
 where p.role = 'rider' and not exists (select 1 from riders r where r.profile_id = u.id);
