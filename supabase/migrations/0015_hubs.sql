-- 0015: hubs (rider bases).
--
-- A hub is where riders and vehicles are based: an address and the zones it serves. Riders and
-- vehicles belong to one hub; a route records the hub its rider starts from; Dispatch can show
-- one hub's orders and offers that hub's riders first. Parcels still go straight from the shop to
-- the customer (no cross-docking).
--
-- Who does what: the super admin adds and edits hubs; Operations places riders and vehicles in them.
-- A rider can read their own hub only. Businesses and customers never see hubs.

create table hubs (
  id uuid primary key default gen_random_uuid(),
  name text not null unique check (length(trim(name)) between 2 and 60),
  address text not null check (length(trim(address)) >= 5),
  landmark text,
  phone text,
  lat numeric(9,6),
  lng numeric(9,6),
  zones text[] not null default '{}',
  active boolean not null default true,
  created_by uuid,
  created_at timestamptz not null default now()
);

alter table riders add column hub_id uuid references hubs(id);
alter table vehicles add column hub_id uuid references hubs(id);
alter table routes add column hub_id uuid references hubs(id);
create index riders_hub_idx on riders (hub_id);
create index vehicles_hub_idx on vehicles (hub_id);

create trigger audit_hubs after insert or update or delete on hubs for each row execute function audit_trigger();

alter table hubs enable row level security;
create policy hubs_staff on hubs for select using (has_role('super_admin','operations'));
create policy hubs_own on hubs for select
  using (exists (select 1 from riders r where r.hub_id = hubs.id and r.profile_id = auth.uid()));

-- Add (p_id null) or edit a hub. Without a pin, the hub sits on its first zone's centre point.
create or replace function save_hub(p_id uuid, p_name text, p_address text, p_zones text[],
                                    p_landmark text default null, p_phone text default null,
                                    p_lat numeric default null, p_lng numeric default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid; z text[]; bad text; la numeric := p_lat; ln numeric := p_lng;
begin
  if not has_role('super_admin') then raise exception 'Only the super admin can add or change hubs.'; end if;
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Give the hub a name.'; end if;
  if length(trim(coalesce(p_address,''))) < 5 then raise exception 'Enter the hub''s address.'; end if;
  select coalesce(array_agg(distinct trim(x)) filter (where length(trim(x)) > 0), '{}') into z from unnest(coalesce(p_zones, '{}')) x;
  if cardinality(z) = 0 then raise exception 'Choose at least one zone the hub serves.'; end if;
  select string_agg(x, ', ') into bad from unnest(z) x where not (setting('zone_points') ? x);
  if bad is not null then raise exception 'Unknown zone: %.', bad; end if;
  if la is null then
    la := (setting('zone_points') -> z[1] ->> 0)::numeric; ln := (setting('zone_points') -> z[1] ->> 1)::numeric;
  end if;
  if p_id is null then
    insert into hubs (name, address, landmark, phone, lat, lng, zones, created_by)
    values (trim(p_name), trim(p_address), nullif(trim(coalesce(p_landmark,'')),''), nullif(trim(coalesce(p_phone,'')),''), la, ln, z, auth.uid())
    returning id into v;
  else
    update hubs set name = trim(p_name), address = trim(p_address), landmark = nullif(trim(coalesce(p_landmark,'')),''),
                    phone = nullif(trim(coalesce(p_phone,'')),''), lat = la, lng = ln, zones = z
     where id = p_id returning id into v;
    if v is null then raise exception 'Hub not found.'; end if;
  end if;
  return v;
exception when unique_violation then raise exception 'There is already a hub called %.', trim(p_name);
end $$;

-- Close or reopen a hub. A hub with riders or vehicles still in it cannot close.
create or replace function set_hub_active(p_id uuid, p_active boolean, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
declare nr int; nv int;
begin
  if not has_role('super_admin') then raise exception 'Only the super admin can close or reopen hubs.'; end if;
  if length(trim(coalesce(p_reason,''))) < 5 then raise exception 'Give a reason.'; end if;
  if not p_active then
    select count(*) into nr from riders where hub_id = p_id;
    select count(*) into nv from vehicles where hub_id = p_id and status <> 'retired';
    if nr + nv > 0 then
      raise exception 'Move its % rider(s) and % vehicle(s) to another hub first.', nr, nv;
    end if;
  end if;
  update hubs set active = p_active where id = p_id;
  if not found then raise exception 'Hub not found.'; end if;
  perform audit('hub', p_id::text, case when p_active then 'reopened' else 'closed' end, p_reason, null, null);
end $$;

-- Operations places a rider or a vehicle in a hub (null = no hub).
create or replace function set_rider_hub(p_rider uuid, p_hub uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not has_role('operations') then raise exception 'Only Operations can move riders between hubs.'; end if;
  if p_hub is not null and not exists (select 1 from hubs where id = p_hub and active) then raise exception 'That hub is closed.'; end if;
  update riders set hub_id = p_hub where profile_id = p_rider;
  if not found then raise exception 'Rider not found.'; end if;
end $$;

create or replace function set_vehicle_hub(p_vehicle uuid, p_hub uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not has_role('operations') then raise exception 'Only Operations can move vehicles between hubs.'; end if;
  if p_hub is not null and not exists (select 1 from hubs where id = p_hub and active) then raise exception 'That hub is closed.'; end if;
  update vehicles set hub_id = p_hub where id = p_vehicle;
  if not found then raise exception 'Vehicle not found.'; end if;
end $$;

-- The hub that serves a pickup zone (first open hub by name), for Dispatch and route records.
create or replace function hub_for_zone(p_zone text) returns uuid
language sql stable security definer set search_path = public as $$
  select id from hubs where active and p_zone = any(zones) order by name limit 1
$$;

-- Hubs with their counts, for the super admin and Operations.
create or replace function hub_list() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when has_role('super_admin','operations') then coalesce(jsonb_agg(jsonb_build_object(
    'id', h.id, 'name', h.name, 'address', h.address, 'landmark', h.landmark, 'phone', h.phone, 'lat', h.lat, 'lng', h.lng,
    'zones', to_jsonb(h.zones), 'active', h.active, 'created_at', h.created_at,
    'riders', (select count(*) from riders r join profiles p on p.id = r.profile_id where r.hub_id = h.id and p.status = 'active'),
    'riders_available', (select count(*) from riders r join profiles p on p.id = r.profile_id where r.hub_id = h.id and p.status = 'active' and r.availability = 'available'),
    'vehicles', (select count(*) from vehicles v where v.hub_id = h.id and v.status <> 'retired'),
    'routes_today', (select count(*) from routes rt where rt.hub_id = h.id and rt.created_at::date = current_date),
    'waiting', (select count(*) from orders o join businesses b on b.id = o.business_id
                where o.status = 'ready_for_pickup' and b.zone = any(h.zones))
  ) order by h.active desc, h.name), '[]'::jsonb) end
  from hubs h
$$;

-- available_riders gains the rider's hub; riders from p_hub are listed first.
drop function available_riders(vehicle_type, int);
create or replace function available_riders(p_vehicle vehicle_type default 'bike', p_bags int default 1, p_hub uuid default null)
returns table (rider_id uuid, full_name text, phone text, zone text, vehicle_type vehicle_type, plate text, capacity_bags int,
               licence_expiry date, trips_today int, hub_id uuid, hub text)
language sql stable security definer set search_path = public as $$
  select p.id, p.full_name, p.phone, r.zone, v.type, v.plate, v.capacity_bags, r.licence_expiry,
         (select count(*)::int from routes x where x.rider_id = p.id and x.created_at::date = current_date),
         r.hub_id, h.name
  from riders r join profiles p on p.id = r.profile_id join vehicles v on v.id = r.vehicle_id
  left join hubs h on h.id = r.hub_id
  where has_role('operations') and p.status = 'active' and r.availability = 'available'
    and v.status in ('assigned','available') and vehicle_rank(v.type) >= vehicle_rank(p_vehicle) and v.capacity_bags >= p_bags
    and (r.licence_expiry is null or r.licence_expiry >= current_date)
  order by (p_hub is not null and r.hub_id is not distinct from p_hub) desc, vehicle_rank(v.type), p.full_name
$$;

revoke all on function save_hub(uuid,text,text,text[],text,text,numeric,numeric), set_hub_active(uuid,boolean,text),
  set_rider_hub(uuid,uuid), set_vehicle_hub(uuid,uuid), hub_for_zone(text), hub_list(),
  available_riders(vehicle_type,int,uuid) from public, anon;
grant execute on function save_hub(uuid,text,text,text[],text,text,numeric,numeric), set_hub_active(uuid,boolean,text),
  set_rider_hub(uuid,uuid), set_vehicle_hub(uuid,uuid), hub_for_zone(text), hub_list(),
  available_riders(vehicle_type,int,uuid) to authenticated;
