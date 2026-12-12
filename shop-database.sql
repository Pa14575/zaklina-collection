-- ============================================================
-- MAMA G'S FABRICS: run this ONCE in Supabase > SQL Editor
-- (All tables start with shop_ so they do not touch MINISAVE.)
-- ============================================================

create or replace function public.is_admin()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin');
$$;

-- Shop settings (one row)
create table if not exists public.shop_settings (
  id int primary key default 1 check (id = 1),
  shop_name text not null default 'Mama G''s Fabrics',
  tagline text default 'Fabrics made with love',
  whatsapp text not null default '233539030828',
  momo_number text not null default '0539030828',
  momo_name text not null default 'Gladys Nyarkoh',
  address text default 'Brakwa Junction, Agona Odoben (AOB), Central Region',
  today_location text default '',
  updated_at timestamptz default now()
);
insert into public.shop_settings (id) values (1) on conflict (id) do nothing;

-- Ways to receive an order (pickup / meet in the nearby town / delivery)
create table if not exists public.shop_zones (
  id bigint generated always as identity primary key,
  name text not null,
  kind text not null default 'delivery' check (kind in ('pickup','meetup','delivery')),
  fee numeric(12,2) not null default 0 check (fee >= 0),
  is_active boolean not null default true,
  sort int not null default 0
);
insert into public.shop_zones (name, kind, fee, sort)
select * from (values
  ('Pick up at the shop (Brakwa Junction)', 'pickup',   0::numeric,  1),
  ('Meet me in the nearby town (edit this name in Admin)', 'meetup', 0::numeric, 2),
  ('Delivery: Central Region',  'delivery', 15::numeric, 3),
  ('Delivery: Greater Accra',   'delivery', 30::numeric, 4),
  ('Delivery: Ashanti Region',  'delivery', 30::numeric, 5),
  ('Delivery: Other regions',   'delivery', 40::numeric, 6)
) as v(name, kind, fee, sort)
where not exists (select 1 from public.shop_zones);

-- Fabrics
create table if not exists public.shop_products (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  category text not null default 'Other',
  description text default '',
  price numeric(12,2) not null check (price > 0),
  unit text not null default 'yard',
  stock int not null default 0 check (stock >= 0),
  images text[] not null default '{}',
  is_new boolean not null default false,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

-- Orders
create sequence if not exists public.shop_order_seq start 1001;

create table if not exists public.shop_orders (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  customer_name text not null,
  phone text not null,
  zone_id bigint references public.shop_zones(id) on delete set null,
  zone_name text not null,
  delivery_fee numeric(12,2) not null default 0,
  address text,
  notes text,
  pay_network text not null,
  pay_name text not null,
  pay_number text not null,
  pay_ref text,
  subtotal numeric(12,2) not null default 0,
  total numeric(12,2) not null default 0,
  payment_status text not null default 'pending' check (payment_status in ('pending','confirmed','rejected')),
  order_status text not null default 'new' check (order_status in ('new','packed','sent','delivered','cancelled')),
  stock_restored boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.shop_order_items (
  id bigint generated always as identity primary key,
  order_id uuid not null references public.shop_orders(id) on delete cascade,
  product_id uuid references public.shop_products(id) on delete set null,
  name text not null,
  unit text not null,
  price numeric(12,2) not null,
  qty int not null check (qty > 0),
  line_total numeric(12,2) not null
);
create index if not exists shop_order_items_order on public.shop_order_items (order_id);
create index if not exists shop_orders_created on public.shop_orders (created_at desc);

-- Security: everyone can read the shop, only admin can change it.
alter table public.shop_settings    enable row level security;
alter table public.shop_zones       enable row level security;
alter table public.shop_products    enable row level security;
alter table public.shop_orders      enable row level security;
alter table public.shop_order_items enable row level security;

drop policy if exists "shop settings read" on public.shop_settings;
create policy "shop settings read" on public.shop_settings for select to anon, authenticated using (true);
drop policy if exists "shop settings admin" on public.shop_settings;
create policy "shop settings admin" on public.shop_settings for all to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists "shop zones read" on public.shop_zones;
create policy "shop zones read" on public.shop_zones for select to anon, authenticated using (true);
drop policy if exists "shop zones admin" on public.shop_zones;
create policy "shop zones admin" on public.shop_zones for all to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists "shop products read" on public.shop_products;
create policy "shop products read" on public.shop_products for select to anon, authenticated using (is_active or public.is_admin());
drop policy if exists "shop products admin" on public.shop_products;
create policy "shop products admin" on public.shop_products for all to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists "shop orders admin read" on public.shop_orders;
create policy "shop orders admin read" on public.shop_orders for select to authenticated using (public.is_admin());
drop policy if exists "shop items admin read" on public.shop_order_items;
create policy "shop items admin read" on public.shop_order_items for select to authenticated using (public.is_admin());

-- Photos bucket
insert into storage.buckets (id, name, public) values ('shop-fabrics', 'shop-fabrics', true)
on conflict (id) do nothing;
drop policy if exists "shop fabrics admin write" on storage.objects;
create policy "shop fabrics admin write" on storage.objects for all to authenticated
  using (bucket_id = 'shop-fabrics' and public.is_admin())
  with check (bucket_id = 'shop-fabrics' and public.is_admin());

-- CUSTOMER: place an order (prices and stock are checked on the server)
create or replace function public.shop_place_order(
  p_name text, p_phone text, p_zone_id bigint, p_address text, p_notes text,
  p_network text, p_pay_name text, p_pay_number text, p_ref text, p_items jsonb
)
returns json
language plpgsql security definer
set search_path = public
as $$
declare
  z public.shop_zones;
  it jsonb;
  p public.shop_products;
  q int;
  sub numeric(12,2) := 0;
  fee numeric(12,2);
  tot numeric(12,2);
  oid uuid := gen_random_uuid();
  ocode text;
  digits text;
  pending int;
begin
  p_name := btrim(coalesce(p_name, ''));
  digits := regexp_replace(coalesce(p_phone, ''), '\D', '', 'g');
  if length(p_name) < 2 then raise exception 'Please enter your name.'; end if;
  if length(digits) < 9 or length(digits) > 13 then raise exception 'Please enter a valid phone number.'; end if;
  if p_network is null or p_network not in ('MTN MoMo', 'Telecel Cash', 'AT Money') then
    raise exception 'Please choose the network you paid with.';
  end if;
  if length(btrim(coalesce(p_pay_name, ''))) < 2 or length(regexp_replace(coalesce(p_pay_number, ''), '\D', '', 'g')) < 9 then
    raise exception 'Please enter the name and number you paid from.';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Your cart is empty.';
  end if;
  if jsonb_array_length(p_items) > 30 then raise exception 'Too many items in one order.'; end if;

  select * into z from public.shop_zones where id = p_zone_id and is_active;
  if z.id is null then raise exception 'Please choose how you want to receive your order.'; end if;
  if z.kind = 'delivery' and length(btrim(coalesce(p_address, ''))) < 5 then
    raise exception 'Please enter your delivery address.';
  end if;

  select count(*) into pending from public.shop_orders
  where right(regexp_replace(phone, '\D', '', 'g'), 9) = right(digits, 9) and payment_status = 'pending';
  if pending >= 3 then
    raise exception 'You already have pending orders. Please wait for them to be confirmed, or chat with us on WhatsApp.';
  end if;

  ocode := 'MG-' || nextval('public.shop_order_seq');
  fee := z.fee;

  insert into public.shop_orders (id, code, customer_name, phone, zone_id, zone_name, delivery_fee, address, notes,
                                  pay_network, pay_name, pay_number, pay_ref)
  values (oid, ocode, p_name, btrim(p_phone), z.id, z.name, fee,
          nullif(btrim(coalesce(p_address, '')), ''), nullif(btrim(coalesce(p_notes, '')), ''),
          p_network, btrim(p_pay_name), btrim(p_pay_number), nullif(btrim(coalesce(p_ref, '')), ''));

  for it in select * from jsonb_array_elements(p_items) loop
    begin
      q := (it->>'qty')::int;
      select * into p from public.shop_products where id = (it->>'id')::uuid and is_active for update;
    exception when others then
      raise exception 'One of the items in your cart is no longer available.';
    end;
    if q is null or q < 1 or q > 50 then raise exception 'Invalid quantity.'; end if;
    if p.id is null then raise exception 'One of the items in your cart is no longer available.'; end if;
    if p.stock < q then raise exception 'Sorry, only % left of %.', p.stock, p.name; end if;

    update public.shop_products set stock = stock - q where id = p.id;
    insert into public.shop_order_items (order_id, product_id, name, unit, price, qty, line_total)
    values (oid, p.id, p.name, p.unit, p.price, q, p.price * q);
    sub := sub + p.price * q;
  end loop;

  tot := sub + fee;
  update public.shop_orders set subtotal = sub, total = tot where id = oid;
  return json_build_object('code', ocode, 'subtotal', sub, 'delivery_fee', fee, 'total', tot);
end;
$$;

-- CUSTOMER: track an order with its code + phone number
create or replace function public.shop_track_order(p_code text, p_phone text)
returns json
language plpgsql security definer
set search_path = public
as $$
declare
  o public.shop_orders;
  digits text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 9);
  items json;
begin
  select * into o from public.shop_orders
  where upper(code) = upper(btrim(coalesce(p_code, '')))
    and length(digits) = 9
    and right(regexp_replace(phone, '\D', '', 'g'), 9) = digits;
  if o.id is null then raise exception 'Order not found. Check the order code and phone number.'; end if;

  select coalesce(json_agg(json_build_object('name', name, 'unit', unit, 'qty', qty, 'line_total', line_total)), '[]'::json)
  into items from public.shop_order_items where order_id = o.id;

  return json_build_object('code', o.code, 'created_at', o.created_at, 'payment_status', o.payment_status,
    'order_status', o.order_status, 'zone_name', o.zone_name, 'subtotal', o.subtotal,
    'delivery_fee', o.delivery_fee, 'total', o.total, 'items', items);
end;
$$;

-- ADMIN: confirm / reject payment and move the order along
create or replace function public.shop_admin_update_order(
  p_order_id uuid, p_payment text default null, p_status text default null
)
returns text
language plpgsql security definer
set search_path = public
as $$
declare
  o public.shop_orders;
  do_restore boolean := false;
begin
  if not public.is_admin() then raise exception 'Admins only.'; end if;
  select * into o from public.shop_orders where id = p_order_id for update;
  if o.id is null then raise exception 'Order not found.'; end if;
  if o.order_status = 'cancelled' then raise exception 'This order is already cancelled.'; end if;
  if p_payment is not null and p_payment not in ('confirmed', 'rejected') then raise exception 'Invalid payment action.'; end if;
  if p_status is not null and p_status not in ('packed', 'sent', 'delivered', 'cancelled') then raise exception 'Invalid order status.'; end if;

  if p_payment = 'rejected' then
    if o.payment_status = 'confirmed' then raise exception 'Payment is already confirmed. Use Cancel order instead.'; end if;
    update public.shop_orders set payment_status = 'rejected', order_status = 'cancelled' where id = o.id;
    do_restore := true;
  elsif p_payment = 'confirmed' then
    update public.shop_orders set payment_status = 'confirmed' where id = o.id;
    o.payment_status := 'confirmed';
  end if;

  if p_status is not null and not do_restore then
    if p_status = 'cancelled' then
      update public.shop_orders set order_status = 'cancelled' where id = o.id;
      do_restore := true;
    else
      if o.payment_status <> 'confirmed' then raise exception 'Confirm the payment first.'; end if;
      update public.shop_orders set order_status = p_status where id = o.id;
    end if;
  end if;

  if do_restore and not o.stock_restored then
    update public.shop_products pr set stock = pr.stock + i.qty
    from public.shop_order_items i
    where i.order_id = o.id and i.product_id = pr.id;
    update public.shop_orders set stock_restored = true where id = o.id;
  end if;

  return 'Order updated.';
end;
$$;

revoke all on function public.shop_place_order(text, text, bigint, text, text, text, text, text, text, jsonb) from public;
revoke all on function public.shop_track_order(text, text) from public;
revoke all on function public.shop_admin_update_order(uuid, text, text) from public, anon;
grant execute on function public.shop_place_order(text, text, bigint, text, text, text, text, text, text, jsonb) to anon, authenticated;
grant execute on function public.shop_track_order(text, text) to anon, authenticated;
grant execute on function public.shop_admin_update_order(uuid, text, text) to authenticated;
