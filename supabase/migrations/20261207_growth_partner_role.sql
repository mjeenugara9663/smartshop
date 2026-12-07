-- Growth Partner role: a promoter who owns a referral code (e.g. VFA2026).
-- A partner can see ONLY the shops that signed up with their code (and those shops'
-- products and offers), approve or reject those items, and delete shops they own.
-- They are NOT admins: no WhatsApp numbers, audit log, offer codes, plans or other shops.

create table if not exists public.partners (
  code       text primary key check (code = upper(code) and code ~ '^[A-Z0-9-]{4,30}$'),
  user_id    uuid unique references public.profiles(id) on delete set null,
  role_name  text not null default 'Growth Partner',
  active     boolean not null default true,
  note       text,
  created_at timestamptz not null default now()
);
alter table public.partners enable row level security;
revoke all on public.partners from anon, authenticated;
grant select on public.partners to authenticated;
drop policy if exists "partner or admin reads" on public.partners;
create policy "partner or admin reads" on public.partners for select
  using (user_id = (select auth.uid()) or (select public.is_admin()));

-- Which code a shop came in with. Set once when the shop is requested; owners cannot change it.
alter table public.shops add column if not exists referral_code text
  references public.partners(code) on update cascade on delete set null;
grant insert (referral_code) on public.shops to authenticated;
-- (no SELECT grant on referral_code: only partner/admin functions below can read it)

-- ===== helpers =====
create or replace function public.my_partner_code() returns text
language sql stable security definer set search_path = public as $$
  select code from partners where user_id = auth.uid() and active limit 1;
$$;

create or replace function public.referral_ok(p_code text) returns boolean
language sql stable security definer set search_path = public as $$
  select p_code is null or exists (
    select 1 from partners where code = p_code and active and user_id is distinct from auth.uid());
$$;

-- True when the item belongs to a shop referred by the caller's code (and not owned by the caller).
create or replace function public.partner_can(p_table text, p_id uuid) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare v_code text := public.my_partner_code(); v_shop uuid;
begin
  if v_code is null then return false; end if;
  if p_table = 'shops' then v_shop := p_id;
  elsif p_table = 'products' then select shop_id into v_shop from products where id = p_id;
  elsif p_table = 'offers' then select p.shop_id into v_shop from offers o join products p on p.id = o.product_id where o.id = p_id;
  else return false; end if;
  return exists (select 1 from shops s where s.id = v_shop and s.referral_code = v_code and s.owner_id <> auth.uid());
end; $$;

create or replace function public.check_referral(p_code text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.referral_ok(nullif(upper(trim(p_code)), '')) and nullif(trim(p_code), '') is not null;
$$;

-- ===== shop requests may carry a valid referral code =====
drop policy if exists "owner requests shop" on public.shops;
create policy "owner requests shop" on public.shops for insert with check (
  owner_id = (select auth.uid()) and status = 'pending' and public.has_active_plan()
  and consent_at is not null and consent_at > now() - interval '1 hour' and consent_at <= now() + interval '5 minutes'
  and public.referral_ok(referral_code));

-- ===== approve / reject: admins everywhere, partners only on their referred items =====
create or replace function public.approve_item(p_table text, p_id uuid)
returns text language plpgsql security definer set search_path = public as $function$
declare v_owner uuid; v_today date := (now() at time zone 'Asia/Kolkata')::date; v_count int; v_rows int; v_owner_admin boolean;
begin
  if not (public.is_admin() or public.partner_can(p_table, p_id)) then raise exception 'Not allowed to approve this item'; end if;
  if p_table = 'shops' then select owner_id into v_owner from shops where id = p_id;
  elsif p_table = 'products' then select s.owner_id into v_owner from products p join shops s on s.id = p.shop_id where p.id = p_id;
  elsif p_table = 'offers' then select s.owner_id into v_owner from offers o join products p on p.id = o.product_id join shops s on s.id = p.shop_id where o.id = p_id;
  else raise exception 'Unknown table'; end if;
  if v_owner is null then raise exception 'Item not found'; end if;
  select coalesce(is_admin, false) into v_owner_admin from profiles where id = v_owner;
  if not v_owner_admin then
    insert into daily_publish(owner_id, ist_date, count) values (v_owner, v_today, 0) on conflict (owner_id, ist_date) do nothing;
    select count into v_count from daily_publish where owner_id = v_owner and ist_date = v_today for update;
    if v_count >= 20 then return 'blocked: daily limit reached'; end if;
  end if;
  execute format('update %I set status = ''approved'' where id = $1 and status = ''pending''', p_table) using p_id;
  get diagnostics v_rows = row_count;
  if v_rows = 0 then return 'nothing to approve'; end if;
  if not v_owner_admin then
    update daily_publish set count = count + 1 where owner_id = v_owner and ist_date = v_today;
  end if;
  insert into audit_log(actor_id, action, target_table, target_id)
    values (auth.uid(), case when public.is_admin() then 'approve' else 'partner_approve' end, p_table, p_id);
  return 'approved';
end; $function$;

create or replace function public.reject_item(p_table text, p_id uuid)
returns text language plpgsql security definer set search_path = public as $function$
declare v_rows int;
begin
  if p_table not in ('shops','products','offers') then raise exception 'Unknown table'; end if;
  if not (public.is_admin() or public.partner_can(p_table, p_id)) then raise exception 'Not allowed to reject this item'; end if;
  execute format('update %I set status = %L where id = $1 and status = ''pending''', p_table,
    case when p_table = 'shops' then 'suspended' else 'rejected' end) using p_id;
  get diagnostics v_rows = row_count;
  if v_rows = 0 then return 'nothing to reject'; end if;
  insert into audit_log(actor_id, action, target_table, target_id)
    values (auth.uid(), case when public.is_admin() then 'reject' else 'partner_reject' end, p_table, p_id);
  return 'rejected';
end; $function$;

-- ===== partner desk: everything a partner may see, in one call =====
create or replace function public.partner_dashboard() returns json
language plpgsql stable security definer set search_path = public as $$
declare v_code text := public.my_partner_code(); v_uid uuid := auth.uid();
begin
  if v_code is null then raise exception 'Not a partner'; end if;
  return json_build_object(
    'code', v_code,
    'role_name', (select role_name from partners where code = v_code),
    'shops', coalesce((select json_agg(x order by x.created_at desc) from (
        select s.id, s.name, s.slug, s.category, s.status, s.image_path, s.created_at
        from shops s where s.referral_code = v_code and s.owner_id <> v_uid) x), '[]'::json),
    'products', coalesce((select json_agg(x order by x.created_at desc) from (
        select p.id, p.shop_id, p.name, p.price, p.image_path, p.status, p.in_stock, p.created_at
        from products p join shops s on s.id = p.shop_id
        where s.referral_code = v_code and s.owner_id <> v_uid) x), '[]'::json),
    'offers', coalesce((select json_agg(x order by x.created_at desc) from (
        select o.id, o.product_id, o.discount_pct, o.expires_at, o.status, o.created_at
        from offers o join products p on p.id = o.product_id join shops s on s.id = p.shop_id
        where s.referral_code = v_code and s.owner_id <> v_uid) x), '[]'::json));
end; $$;

-- ===== a partner may delete a shop they OWN (with its products and offers) =====
create or replace function public.delete_my_shop(p_shop uuid) returns json
language plpgsql security definer set search_path = public as $$
declare v_imgs text[];
begin
  if not (public.my_partner_code() is not null or public.is_admin()) then raise exception 'Not allowed'; end if;
  select array_remove(array_agg(distinct i), null) into v_imgs from (
    select s.image_path i from shops s where s.id = p_shop and s.owner_id = auth.uid()
    union all select p.image_path from products p join shops s on s.id = p.shop_id where s.id = p_shop and s.owner_id = auth.uid()) t;
  delete from shops where id = p_shop and owner_id = auth.uid();
  if not found then return json_build_object('result', 'Shop not found.'); end if;
  insert into audit_log(actor_id, action, target_table, target_id) values (auth.uid(), 'shop_delete', 'shops', p_shop);
  return json_build_object('result', 'deleted', 'images', coalesce(v_imgs, '{}'));
end; $$;

-- ===== admin: manage partners =====
create or replace function public.admin_partners() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Only admin'; end if;
  return json_build_object(
    'partners', coalesce((select json_agg(x order by x.created_at) from (
      select pa.code, pa.role_name, pa.active, pa.note, pa.created_at, u.email,
        (select count(*) from shops s where s.referral_code = pa.code) as shops,
        (select count(*) from shops s where s.referral_code = pa.code and s.status = 'approved') as live
      from partners pa left join auth.users u on u.id = pa.user_id) x), '[]'::json),
    'referred', coalesce((select json_object_agg(s.id, s.referral_code) from shops s where s.referral_code is not null), '{}'::json));
end; $$;

create or replace function public.admin_set_partner(p_code text, p_email text, p_active boolean default true)
returns text language plpgsql security definer set search_path = public as $$
declare v_code text := upper(trim(p_code)); v_uid uuid;
begin
  if not public.is_admin() then raise exception 'Only admin'; end if;
  if v_code !~ '^[A-Z0-9-]{4,30}$' then return 'Code needs 4–30 letters, numbers or dashes.'; end if;
  if nullif(trim(p_email), '') is not null then
    select id into v_uid from auth.users where lower(email) = lower(trim(p_email));
    if v_uid is null then return 'No account with that email yet. Ask them to log in to SmartShop once, then try again.'; end if;
    if exists (select 1 from profiles where id = v_uid and is_admin) then return 'That account is an admin, use a separate account.'; end if;
    if exists (select 1 from partners where user_id = v_uid and code <> v_code) then return 'That account already has another partner code.'; end if;
  end if;
  insert into partners(code, user_id, active) values (v_code, v_uid, coalesce(p_active, true))
  on conflict (code) do update set user_id = excluded.user_id, active = excluded.active;
  insert into audit_log(actor_id, action, target_table, target_id) values (auth.uid(), 'partner_set:' || v_code, 'partners', coalesce(v_uid, auth.uid()));
  return 'saved';
end; $$;

-- Lock down: none of these are for signed-out visitors.
revoke execute on function public.partner_dashboard(), public.delete_my_shop(uuid), public.admin_partners(),
  public.admin_set_partner(text, text, boolean), public.check_referral(text), public.partner_can(text, uuid),
  public.my_partner_code() from public, anon;
grant execute on function public.partner_dashboard(), public.delete_my_shop(uuid), public.admin_partners(),
  public.admin_set_partner(text, text, boolean), public.check_referral(text), public.partner_can(text, uuid),
  public.my_partner_code() to authenticated;

-- The VFA2026 code (assign it to the promoter's account from Admin → Growth Partners).
insert into public.partners(code, role_name, note) values ('VFA2026', 'Growth Partner', 'Promoter')
on conflict (code) do nothing;

-- Admin: every login email with the shops it owns.
create or replace function public.admin_shop_owners() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Only admin'; end if;
  return coalesce((select json_agg(x order by x.joined desc) from (
    select u.id, u.email, u.created_at as joined, u.last_sign_in_at as last_login, pr.is_admin,
      (select pa.code from partners pa where pa.user_id = u.id) as partner_code,
      coalesce((select json_agg(json_build_object('name', s.name, 'slug', s.slug, 'status', s.status, 'referral', s.referral_code) order by s.created_at)
                from shops s where s.owner_id = u.id), '[]'::json) as shops
    from auth.users u join profiles pr on pr.id = u.id) x), '[]'::json);
end; $$;
revoke execute on function public.admin_shop_owners() from public, anon;
grant execute on function public.admin_shop_owners() to authenticated;
