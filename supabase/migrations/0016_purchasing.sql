-- 0016: purchasing for each business: suppliers, purchase orders, and receiving goods into stock.
--
-- Owner only. Costs and quantities are goods value, so neither the super admin nor Operations can
-- read any of it (same rule as products and order_items). Suppliers have no registration or tax
-- fields (dissertation 3.12). Receiving writes ordinary stock_in movements, so stock history shows
-- which purchase order each delivery came from.

create type po_status as enum ('draft','ordered','part_received','received','cancelled');

create table suppliers (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses(id),
  name text not null check (length(trim(name)) between 2 and 80),
  contact_name text,
  phone text,
  email text,
  address text,
  note text,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (business_id, name)
);

create sequence po_no_seq start 1001;
create table purchase_orders (
  id uuid primary key default gen_random_uuid(),
  ref text not null unique default ('PO-' || nextval('po_no_seq')),
  business_id uuid not null references businesses(id),
  supplier_id uuid not null references suppliers(id),
  status po_status not null default 'draft',
  expected_on date,
  note text,
  created_by uuid,
  created_at timestamptz not null default now(),
  ordered_at timestamptz,
  received_at timestamptz,
  cancelled_reason text
);
create index purchase_orders_business_idx on purchase_orders (business_id, created_at desc);

create table purchase_order_items (
  id bigserial primary key,
  po_id uuid not null references purchase_orders(id) on delete cascade,
  product_id uuid not null references products(id),
  qty_ordered int not null check (qty_ordered > 0),
  qty_received int not null default 0 check (qty_received >= 0),
  unit_cost numeric(12,2) not null default 0 check (unit_cost >= 0),
  unique (po_id, product_id)
);

alter table stock_movements add column po_id uuid references purchase_orders(id);

alter table suppliers enable row level security;
alter table purchase_orders enable row level security;
alter table purchase_order_items enable row level security;
create policy suppliers_own on suppliers for select using (business_id = my_business_id());
create policy po_own on purchase_orders for select using (business_id = my_business_id());
create policy po_items_own on purchase_order_items for select
  using (exists (select 1 from purchase_orders p where p.id = po_id and p.business_id = my_business_id()));

-- ---------------------------------------------------------------- suppliers
create or replace function save_supplier(p_id uuid, p_name text, p_contact text default null, p_phone text default null,
                                         p_email text default null, p_address text default null, p_note text default null,
                                         p_active boolean default true) returns uuid
language plpgsql security definer set search_path = public as $$
declare b uuid := my_business_id(); v uuid; e text := nullif(lower(trim(coalesce(p_email,''))),'');
begin
  if b is null then raise exception 'Only a business owner can manage suppliers.'; end if;
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Enter the supplier''s name.'; end if;
  if e is not null and e !~ '^[^@\s]+@[^@\s]+\.[a-z]{2,}$' then raise exception 'That e-mail does not look right.'; end if;
  if p_id is null then
    insert into suppliers (business_id, name, contact_name, phone, email, address, note)
    values (b, trim(p_name), nullif(trim(coalesce(p_contact,'')),''), nullif(trim(coalesce(p_phone,'')),''), e,
            nullif(trim(coalesce(p_address,'')),''), nullif(trim(coalesce(p_note,'')),''))
    returning id into v;
  else
    update suppliers set name = trim(p_name), contact_name = nullif(trim(coalesce(p_contact,'')),''), phone = nullif(trim(coalesce(p_phone,'')),''),
                         email = e, address = nullif(trim(coalesce(p_address,'')),''), note = nullif(trim(coalesce(p_note,'')),''),
                         active = coalesce(p_active, active)
     where id = p_id and business_id = b returning id into v;
    if v is null then raise exception 'Supplier not found.'; end if;
  end if;
  return v;
exception when unique_violation then raise exception 'You already have a supplier called %.', trim(p_name);
end $$;

-- ---------------------------------------------------------------- purchase orders
-- Create or edit a draft. p_items: [{"product_id": "...", "qty": 10, "unit_cost": 2500}]
create or replace function save_purchase_order(p_id uuid, p_supplier uuid, p_items jsonb, p_expected date default null, p_note text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare b uuid := my_business_id(); v uuid; it jsonb; st po_status;
begin
  if b is null then raise exception 'Only a business owner can make purchase orders.'; end if;
  if not exists (select 1 from suppliers where id = p_supplier and business_id = b and active) then raise exception 'Choose one of your suppliers.'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'Add at least one product.'; end if;
  if p_id is null then
    insert into purchase_orders (business_id, supplier_id, expected_on, note, created_by)
    values (b, p_supplier, p_expected, nullif(trim(coalesce(p_note,'')),''), auth.uid()) returning id into v;
  else
    select status into st from purchase_orders where id = p_id and business_id = b for update;
    if st is null then raise exception 'Purchase order not found.'; end if;
    if st <> 'draft' then raise exception 'Only a draft can be changed. This one is %.', replace(st::text, '_', ' '); end if;
    update purchase_orders set supplier_id = p_supplier, expected_on = p_expected, note = nullif(trim(coalesce(p_note,'')),'') where id = p_id;
    delete from purchase_order_items where po_id = p_id;
    v := p_id;
  end if;
  for it in select * from jsonb_array_elements(p_items) loop
    if coalesce((it->>'qty')::int, 0) <= 0 then raise exception 'Each product needs a quantity.'; end if;
    if coalesce((it->>'unit_cost')::numeric, 0) < 0 then raise exception 'A cost cannot be negative.'; end if;
    if not exists (select 1 from products where id = (it->>'product_id')::uuid and business_id = b) then
      raise exception 'One of the products is not in your stock list. Add it under Stock first.';
    end if;
    insert into purchase_order_items (po_id, product_id, qty_ordered, unit_cost)
    values (v, (it->>'product_id')::uuid, (it->>'qty')::int, coalesce((it->>'unit_cost')::numeric, 0))
    on conflict (po_id, product_id) do update set qty_ordered = purchase_order_items.qty_ordered + excluded.qty_ordered;
  end loop;
  return v;
end $$;

-- Mark a draft as sent to the supplier, or cancel a purchase order that has not been received.
create or replace function set_purchase_order_status(p_id uuid, p_status po_status, p_reason text default null) returns void
language plpgsql security definer set search_path = public as $$
declare b uuid := my_business_id(); po purchase_orders;
begin
  if b is null then raise exception 'Only a business owner can change purchase orders.'; end if;
  select * into po from purchase_orders where id = p_id and business_id = b for update;
  if po.id is null then raise exception 'Purchase order not found.'; end if;
  if p_status = 'ordered' and po.status = 'draft' then
    update purchase_orders set status = 'ordered', ordered_at = now() where id = po.id;
  elsif p_status = 'cancelled' and po.status in ('draft','ordered') then
    if length(trim(coalesce(p_reason,''))) < 3 then raise exception 'Say why you are cancelling it.'; end if;
    update purchase_orders set status = 'cancelled', cancelled_reason = trim(p_reason) where id = po.id;
  elsif p_status = 'cancelled' and po.status = 'part_received' then
    raise exception 'Part of this order has arrived. Close it by receiving what came, or adjust stock.';
  else
    raise exception 'A % purchase order cannot become %.', replace(po.status::text, '_', ' '), replace(p_status::text, '_', ' ');
  end if;
end $$;

-- Receive goods: p_lines [{"item_id": 12, "qty": 5}]. Adds to stock (stock_in, linked to the PO).
-- p_close: true marks the order received even if less arrived than ordered.
create or replace function receive_purchase_order(p_id uuid, p_lines jsonb, p_close boolean default false, p_note text default null)
returns text language plpgsql security definer set search_path = public as $$
declare b uuid := my_business_id(); po purchase_orders; ln jsonb; it purchase_order_items; n int; got int := 0; sup text;
begin
  if b is null then raise exception 'Only a business owner can receive goods.'; end if;
  select * into po from purchase_orders where id = p_id and business_id = b for update;
  if po.id is null then raise exception 'Purchase order not found.'; end if;
  if po.status not in ('ordered','part_received') then
    raise exception 'Only an order sent to the supplier can be received. This one is %.', replace(po.status::text, '_', ' ');
  end if;
  select name into sup from suppliers where id = po.supplier_id;
  for ln in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    n := coalesce((ln->>'qty')::int, 0);
    if n = 0 then continue; end if;
    if n < 0 then raise exception 'Received quantities cannot be negative.'; end if;
    select * into it from purchase_order_items where id = (ln->>'item_id')::bigint and po_id = po.id for update;
    if it.id is null then raise exception 'That line is not on this purchase order.'; end if;
    update purchase_order_items set qty_received = qty_received + n where id = it.id;
    update products set on_hand = on_hand + n where id = it.product_id and business_id = b;
    insert into stock_movements (business_id, product_id, kind, qty, reason, by_user, po_id)
    values (b, it.product_id, 'stock_in', n, 'Received on ' || po.ref || ' from ' || sup || coalesce(' · ' || nullif(trim(p_note),''), ''), auth.uid(), po.id);
    got := got + n;
  end loop;
  if got = 0 and not p_close then raise exception 'Enter how many of each product arrived.'; end if;
  if p_close or not exists (select 1 from purchase_order_items where po_id = po.id and qty_received < qty_ordered) then
    update purchase_orders set status = 'received', received_at = now() where id = po.id;
    return 'received';
  end if;
  update purchase_orders set status = 'part_received' where id = po.id;
  return 'part_received';
end $$;

revoke all on function save_supplier(uuid,text,text,text,text,text,text,boolean),
  save_purchase_order(uuid,uuid,jsonb,date,text), set_purchase_order_status(uuid,po_status,text),
  receive_purchase_order(uuid,jsonb,boolean,text) from public, anon;
grant execute on function save_supplier(uuid,text,text,text,text,text,text,boolean),
  save_purchase_order(uuid,uuid,jsonb,date,text), set_purchase_order_status(uuid,po_status,text),
  receive_purchase_order(uuid,jsonb,boolean,text) to authenticated;
