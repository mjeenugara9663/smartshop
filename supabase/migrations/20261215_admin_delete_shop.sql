-- Admin can delete any shop (products cascade); photos are removed by the admin page.
create or replace function public.admin_delete_shop(p_shop uuid)
returns json
language plpgsql
security definer
set search_path to 'public'
as $$
declare v_imgs text[]; v_name text;
begin
  if not public.is_admin() then raise exception 'Only admin can delete shops'; end if;
  select name into v_name from shops where id = p_shop;
  if v_name is null then return json_build_object('result', 'Shop not found.'); end if;
  select array_remove(array_agg(distinct i), null) into v_imgs from (
    select s.image_path i from shops s where s.id = p_shop
    union all select p.image_path from products p where p.shop_id = p_shop) t;
  delete from shops where id = p_shop;  -- products cascade
  insert into audit_log(actor_id, action, target_table, target_id)
    values (auth.uid(), 'shop_admin_delete', 'shops', p_shop);
  return json_build_object('result', 'deleted', 'name', v_name, 'images', coalesce(v_imgs, '{}'));
end; $$;
revoke all on function public.admin_delete_shop(uuid) from public, anon;
grant execute on function public.admin_delete_shop(uuid) to authenticated;

create policy "shop images: admin delete" on storage.objects for delete to authenticated
using (bucket_id = 'shop-images' and (select public.is_admin()));
