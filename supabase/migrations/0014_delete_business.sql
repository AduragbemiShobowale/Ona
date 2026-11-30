-- 0014: the super admin can delete a deactivated business that was never used.
--
-- A business with orders, payments or claims keeps its records (spec: every change is kept with who,
-- when and why) and stays deactivated. One that never sent an order (a test or a mistake) is removed
-- for good: its products and stock, its customer list and its owner's login.
create or replace function delete_business(p_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
declare b businesses; n_orders int; n_money int;
begin
  if not has_role('super_admin') then raise exception 'Only the super admin can delete a business.'; end if;
  if length(trim(coalesce(p_reason,''))) < 5 then raise exception 'Give a reason.'; end if;
  select * into b from businesses where id = p_id for update;
  if b.id is null then raise exception 'Business not found.'; end if;
  if b.active then raise exception 'Deactivate the business first.'; end if;
  select count(*) into n_orders from orders where business_id = b.id;
  select (select count(*) from payments where business_id = b.id) + (select count(*) from dispatch_requests where business_id = b.id)
       + (select count(*) from claims where business_id = b.id) into n_money;
  if n_orders > 0 or n_money > 0 then
    raise exception '% has % order(s) on record, so it is kept for the records and stays deactivated. Its owner cannot send orders.', b.name, n_orders;
  end if;
  perform audit('business', b.id::text, 'deleted', p_reason, to_jsonb(b), null);
  delete from business_customers where business_id = b.id;
  delete from business_adjustments where business_id = b.id;
  delete from issues where business_id = b.id;
  delete from stock_movements where business_id = b.id;
  delete from products where business_id = b.id;
  delete from auth.users where id in (select id from profiles where business_id = b.id);   -- owner logins (profiles go with them)
  delete from businesses where id = b.id;
end $$;
revoke all on function delete_business(uuid, text) from public, anon;
grant execute on function delete_business(uuid, text) to authenticated;
