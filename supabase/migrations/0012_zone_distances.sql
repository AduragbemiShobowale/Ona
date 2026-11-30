-- 0012: delivery distance from Ọ̀nà's zone table, not typed by the business.
--
-- The fee depends on the distance band, and until now the business typed the distance, so it
-- could understate it and pay less. The distance now comes from (in order):
--   1. the exact pin, when the drop point has coordinates (straight line × road factor);
--   2. a super-admin override for the pair of zones (setting zone_km, e.g. {"Lekki|Yaba": 18});
--   3. the zones' centre points (setting zone_points), straight line × road factor (1.4),
--      never less than 3 km.
-- The shop's own pin is used as its starting point when it has one.

insert into settings (key, value, description) values
  ('zone_points', '{"Lekki":[6.4474,3.4721],"Ikoyi":[6.4520,3.4350],"Victoria Island":[6.4281,3.4219],"Ajah":[6.4672,3.5752],"Yaba":[6.5095,3.3711],"Surulere":[6.4969,3.3550],"Ikeja":[6.6018,3.3515],"Maryland":[6.5713,3.3667],"Gbagada":[6.5550,3.3890],"Festac":[6.4667,3.2833],"Apapa":[6.4489,3.3590],"Ikorodu":[6.6194,3.5105],"Magodo":[6.6200,3.3800],"Ogba":[6.6280,3.3400],"Oshodi":[6.5550,3.3430],"Mainland":[6.4900,3.3800]}',
   'Centre point of each delivery zone (latitude, longitude), used to estimate distances'),
  ('zone_km', '{}', 'Distances set by the super admin for particular pairs of zones, e.g. {"Lekki|Yaba": 18}'),
  ('road_factor', '1.4', 'Lagos roads are longer than a straight line: straight-line distance is multiplied by this')
on conflict (key) do nothing;

-- km between two zones: the super admin's figure if set (either direction), else centre to centre
create or replace function zone_km(p_from text, p_to text) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(
    (setting('zone_km') ->> (p_from || '|' || p_to))::numeric,
    (setting('zone_km') ->> (p_to || '|' || p_from))::numeric,
    greatest(3, round(distance_km((setting('zone_points') -> p_from ->> 0)::numeric, (setting('zone_points') -> p_from ->> 1)::numeric,
                                  (setting('zone_points') -> p_to ->> 0)::numeric, (setting('zone_points') -> p_to ->> 1)::numeric)
                      * setting_num('road_factor') * 2) / 2))::numeric(6,1);
$$;

-- km for an order: exact pin if known, else the zone table; the shop's pin if it has one
create or replace function order_km(biz businesses, p_drop_zone text, p_lat numeric, p_lng numeric) returns numeric
language plpgsql stable security definer set search_path = public as $$
declare from_lat numeric := biz.pickup_lat; from_lng numeric := biz.pickup_lng; k numeric;
begin
  if from_lat is null then
    from_lat := (setting('zone_points') -> biz.zone ->> 0)::numeric; from_lng := (setting('zone_points') -> biz.zone ->> 1)::numeric;
  end if;
  if p_lat is not null and from_lat is not null then
    return (greatest(1, round(distance_km(from_lat, from_lng, p_lat, p_lng) * setting_num('road_factor') * 2) / 2))::numeric(6,1);
  end if;
  k := coalesce((setting('zone_km') ->> (biz.zone || '|' || p_drop_zone))::numeric, (setting('zone_km') ->> (p_drop_zone || '|' || biz.zone))::numeric);
  if k is not null then return k; end if;
  if from_lat is not null and setting('zone_points') ? p_drop_zone then
    return greatest(3, round(distance_km(from_lat, from_lng, (setting('zone_points') -> p_drop_zone ->> 0)::numeric,
                                         (setting('zone_points') -> p_drop_zone ->> 1)::numeric) * setting_num('road_factor') * 2) / 2)::numeric(6,1);
  end if;
  return 5;   -- unknown zones: middle of the first band boundary, never zero
end $$;
revoke all on function order_km(businesses, text, numeric, numeric) from public, anon, authenticated;

-- the price a business sees before it creates an order (same rule as send_order)
create or replace function quote_delivery(p_zone text, p_vehicle vehicle_type) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare biz businesses; k numeric;
begin
  select * into biz from businesses where id = my_business_id();
  if biz.id is null then raise exception 'Only a business owner can get a quote.'; end if;
  k := order_km(biz, trim(p_zone), null, null);
  return jsonb_build_object('km', k, 'fee', fee_for(p_vehicle, k), 'from', biz.zone, 'to', trim(p_zone));
end $$;

create or replace function send_order(p_email text, p_customer_name text, p_items jsonb, p_window_start timestamptz,
                                      p_zone text, p_address jsonb default null, p_bags int default null,
                                      p_vehicle vehicle_type default null, p_distance_km numeric default null, p_note text default null)
returns text language plpgsql security definer set search_path = public as $$
declare
  b uuid := my_business_id(); biz businesses; e text := lower(trim(coalesce(p_email,'')));
  o uuid; r text; it jsonb; p products; maxsize size_class := 'small'; nitems int := 0; w record;
  cust uuid; v_km numeric; v_veh vehicle_type; v_bags int; used int;
begin
  if b is null then raise exception 'Only a business owner can send orders.'; end if;
  select * into biz from businesses where id = b;
  if not biz.active then raise exception 'Your business is not active. Contact Ọ̀nà.'; end if;
  if e !~ '^[^@\s]+@[^@\s]+\.[a-z]{2,}$' then raise exception 'Enter the customer''s e-mail address.'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'Add at least one item.'; end if;
  if length(trim(coalesce(p_zone,''))) < 2 then raise exception 'Choose the delivery zone.'; end if;

  -- the window must be one of Ọ̀nà's slots, open, and not full
  select * into w from slot_windows((p_window_start at time zone 'Africa/Lagos')::date) s where s.w_start = p_window_start;
  if w.w_start is null then raise exception 'Choose one of the delivery windows.'; end if;
  if w.w_start - make_interval(mins => setting_num('payment_cutoff_minutes')::int) <= now() then
    raise exception 'That window is too soon: the fee must be paid an hour before it starts. Pick a later one.';
  end if;
  perform pg_advisory_xact_lock(hashtext(coalesce(p_zone,'') || p_window_start::text));
  select count(*) into used from orders where zone = trim(p_zone) and window_start = p_window_start and status <> 'cancelled';
  if used >= setting_num('slot_capacity') then raise exception 'That window is full for %. Pick another.', trim(p_zone); end if;

  select id into cust from profiles where lower(email) = e and role = 'customer' and status = 'active'
     and exists (select 1 from auth.users u where u.id = profiles.id and u.email_confirmed_at is not null);

  insert into orders (business_id, customer_email, customer_id, customer_name, status, window_start, window_end, zone, note, created_by,
                      drop_address, drop_landmark, drop_phone, drop_lat, drop_lng)
  values (b, e, cust, nullif(trim(coalesce(p_customer_name,'')),''), 'awaiting_address', w.w_start, w.w_end, trim(p_zone), p_note, auth.uid(),
          nullif(trim(coalesce(p_address->>'address','')),''), p_address->>'landmark', p_address->>'phone',
          (p_address->>'lat')::numeric, (p_address->>'lng')::numeric)
  returning id, ref into o, r;
  insert into order_events (order_id, to_status, reason, by_user, by_role) values (o, 'awaiting_address', 'Order created', auth.uid(), 'owner');

  for it in select * from jsonb_array_elements(p_items) loop
    if coalesce((it->>'qty')::int, 0) <= 0 then raise exception 'Each item needs a quantity.'; end if;
    select * into p from products where id = (it->>'product_id')::uuid and business_id = b and active for update;
    if p.id is null then raise exception 'One of the items is not in your stock.'; end if;
    if p.on_hand - p.reserved < (it->>'qty')::int then
      raise exception 'Only % of % available.', p.on_hand - p.reserved, p.name;
    end if;
    update products set reserved = reserved + (it->>'qty')::int where id = p.id;
    insert into stock_movements (business_id, product_id, kind, qty, reason, order_id, by_user)
    values (b, p.id, 'reserve', (it->>'qty')::int, 'Order ' || r, o, auth.uid());
    insert into order_items (order_id, product_id, name, qty, unit_price) values (o, p.id, p.name, (it->>'qty')::int, p.price);
    if p.size_class > maxsize then maxsize := p.size_class; end if;
    nitems := nitems + (it->>'qty')::int;
  end loop;

  v_bags := coalesce(p_bags, greatest(1, ceil(nitems / 3.0)::int));
  v_veh := coalesce(p_vehicle, suggest_vehicle(maxsize, v_bags));
  -- distance comes from Ọ̀nà, never from the business (a typed distance could understate the fee)
  v_km := order_km(biz, trim(p_zone), (p_address->>'lat')::numeric, (p_address->>'lng')::numeric);
  update orders set bags = v_bags, vehicle_type = v_veh, distance_km = v_km where id = o;
  insert into order_charges (order_id, business_id, fee) values (o, b, fee_for(v_veh, v_km));

  insert into business_customers (business_id, email, customer_id, display_name, orders_count)
  values (b, e, cust, nullif(trim(coalesce(p_customer_name,'')),''), 1)
  on conflict (business_id, email) do update set last_order_at = now(), orders_count = business_customers.orders_count + 1,
    customer_id = coalesce(excluded.customer_id, business_customers.customer_id),
    display_name = coalesce(excluded.display_name, business_customers.display_name);

  if (select drop_address from orders where id = o) is not null then
    perform move_order(o, 'received', 'Address given by the business');
  end if;
  perform notify(cust, 'order_sent', biz.name || ' sent you an order', 'Order ' || r || '. Open it to see the delivery window' ||
                 case when (select drop_address from orders where id = o) is null then ' and choose your address.' else '.' end, '/orders/' || o, true);
  return r;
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
  km := order_km(biz, coalesce(nullif(trim(p_address->>'zone'),''), o.zone), (p_address->>'lat')::numeric, (p_address->>'lng')::numeric);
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
