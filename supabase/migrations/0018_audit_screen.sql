-- 0018: the audit log, readable on screen by the super admin.
--
-- admin_audit() returns audit entries newest first, with the person's name and role, a readable
-- name for the record (business name, plate, order number…) and, for edits, only the fields that
-- changed. Entries about customer accounts are left out (the super admin never lists customers),
-- and no entry carries goods value: the audited tables hold no prices.
-- Paging: pass the smallest id you have as p_before to get older entries.

create or replace function admin_audit(p_entity text default null, p_search text default null,
                                       p_from timestamptz default null, p_to timestamptz default null,
                                       p_before bigint default null, p_limit int default 100)
returns jsonb language sql stable security definer set search_path = public as $$
  select case when has_role('super_admin') then coalesce((
    select jsonb_agg(row_to_json(x)::jsonb order by x.id desc) from (
      select a.id, a.at, a.entity, a.entity_id, a.action, a.reason,
             coalesce(nullif(u.full_name,''), u.email, case when a.user_id is null then 'System' end) as who,
             u.role as who_role,
             coalesce(
               case when a.entity in ('businesses','business') then (select name from businesses where id::text = a.entity_id) end,
               case when a.entity in ('vehicles') then (select type || ' ' || plate from vehicles where id::text = a.entity_id) end,
               case when a.entity in ('riders','profiles','account') then (select coalesce(nullif(full_name,''), email) from profiles where id::text = a.entity_id) end,
               case when a.entity in ('hubs','hub') then (select name from hubs where id::text = a.entity_id) end,
               case when a.entity = 'settings' then a.entity_id end,
               case when a.entity = 'payment' then (select q.ref from payments p join dispatch_requests q on q.id = p.request_id where p.id::text = a.entity_id) end,
               case when a.entity = 'order' then (select ref from orders where id::text = a.entity_id) end,
               case when a.entity = 'route' then (select ref from routes where id::text = a.entity_id) end,
               a.new_value->>'name', a.old_value->>'name', a.new_value->>'email', a.new_value->>'plate'
             ) as subject,
             case when a.old_value is not null and a.new_value is not null then (
               select jsonb_agg(jsonb_build_object('field', k, 'from', a.old_value->k, 'to', a.new_value->k) order by k)
               from jsonb_object_keys(a.new_value) k
               where k not in ('last_login','created_at','created_by') and a.old_value->k is distinct from a.new_value->k)
             end as changes,
             case when a.entity = 'route' and a.action = 'cleared_for_dispatch' then (
               select jsonb_agg(jsonb_build_object('ref', c->>'ref', 'cleared', (c->>'cleared')::boolean, 'warnings', (c->>'warnings')::int))
               from jsonb_array_elements(a.new_value->'orders') c)
             end as orders
      from audit_log a left join profiles u on u.id = a.user_id
      where (p_before is null or a.id < p_before)
        and (p_from is null or a.at >= p_from) and (p_to is null or a.at < p_to)
        and (p_entity is null or a.entity = any(case p_entity
               when 'businesses' then array['businesses','business']
               when 'people' then array['profiles','riders','account']
               when 'fleet' then array['vehicles','riders']
               when 'hubs' then array['hubs','hub']
               when 'settings' then array['settings']
               when 'payments' then array['payment']
               when 'dispatch' then array['route','order']
               else array[p_entity] end))
        -- customer accounts are never listed for the super admin
        and not (a.entity = 'profiles' and coalesce(a.new_value->>'role', a.old_value->>'role') = 'customer')
        and (p_search is null or length(trim(p_search)) = 0
             or a.action ilike '%' || trim(p_search) || '%' or a.reason ilike '%' || trim(p_search) || '%'
             or u.full_name ilike '%' || trim(p_search) || '%' or a.entity_id ilike '%' || trim(p_search) || '%')
      order by a.id desc
      limit least(greatest(coalesce(p_limit, 100), 1), 500)
    ) x), '[]'::jsonb) end
$$;

revoke all on function admin_audit(text,text,timestamptz,timestamptz,bigint,int) from public, anon;
grant execute on function admin_audit(text,text,timestamptz,timestamptz,bigint,int) to authenticated;
