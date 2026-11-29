-- =====================================================================
-- Lavanderia Laundry Services — Supabase schema v1
-- Paste into Supabase → SQL Editor → Run (on a NEW, empty project).
--
-- Design rules enforced here, not just in the app:
--   1. A SALE is the order (recognised on order_date). A PAYMENT is money
--      received. A payment on a later date is a COLLECTION, never a new sale.
--   2. An ORDER/JOB ORDER is not production. Only a LOAD (start_load) marks
--      laundry as in a machine and deducts supplies.
--   3. A PURCHASE ORDER changes no stock. Only a GOODS RECEIPT adds stock.
--   4. Financial records are never deleted or edited. Corrections are new
--      rows: void/cancel, refund, adjustment — with reason and approver.
--   5. All writes to transactions go through the RPC functions below
--      (security definer). The app cannot insert/update those tables directly.
--   6. Every RPC takes a client_id (uuid made on the device) so a retried or
--      offline-queued request can never create a duplicate sale or payment.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- enums ----------
create type app_role        as enum ('owner','manager','cashier','staff','rider','investor');
create type method_kind     as enum ('cash','qr','card','other');
create type production_kind as enum ('machine','manual','none');
create type unit_kind       as enum ('kg','pc','load');
create type machine_type    as enum ('washer','dryer');
create type load_type       as enum ('wash','dry');
create type move_type       as enum ('goods_received','used_in_load','retail_sale','retail_return','adjustment','physical_count','transfer_out','transfer_in');
create type fulfil_kind     as enum ('pickup','delivery');
create type job_stage       as enum ('processing','ready');
create type expense_source  as enum ('drawer','bank','owner');
create type trip_type       as enum ('pickup','delivery');
create type trip_status     as enum ('scheduled','enroute','done','failed','cancelled');

-- Business date in the Philippines, regardless of server timezone.
create or replace function biz_today() returns date
language sql stable as $$ select (now() at time zone 'Asia/Manila')::date $$;

-- =====================================================================
-- MASTER DATA
-- =====================================================================
create table branches (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[A-Z]{2,3}$'),
  name text not null,
  address text,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table profiles (
  id uuid primary key references auth.users(id) on delete restrict,
  full_name text not null default '',
  username text unique,
  role app_role not null default 'staff',
  active boolean not null default false,
  pin_hash text,                       -- manager approval PIN (bcrypt)
  created_at timestamptz not null default now()
);

create table user_branches (
  user_id uuid not null references profiles(id),
  branch_id uuid not null references branches(id),
  primary key (user_id, branch_id)
);

create table settings (
  id int primary key default 1 check (id = 1),
  business_name text not null default 'Lavanderia Laundry Services',
  ar_days int not null default 7,
  cashier_discount_pct numeric(5,2) not null default 10,
  wash_minutes int not null default 35,
  dry_minutes int not null default 40,
  open_hours numeric(4,1) not null default 14,
  peso_per_point numeric(10,2) not null default 100,
  suki_visits int not null default 10,  suki_spend numeric(12,2) not null default 5000,
  vip_visits  int not null default 30,  vip_spend  numeric(12,2) not null default 20000,
  expense_categories text[] not null default array['Electricity','Water','Gas/LPG','Rent','Payroll','Supplies (non-inventory)','Repairs & maintenance','Delivery & fuel','Other'],
  discount_reasons  text[] not null default array['Promo','Loyalty / Suki','Senior / PWD','Manager discretion','Service recovery'],
  updated_at timestamptz not null default now()
);

-- Devices get a 2-character code used in OFFLINE order numbers
-- (e.g. SR-261129-AB001) so two offline devices never collide.
create table devices (
  code text primary key check (code ~ '^[A-Z0-9]{2}$'),
  branch_id uuid references branches(id),
  label text,
  registered_by uuid references profiles(id),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table doc_counters (
  key text primary key,
  last int not null
);

create table payment_methods (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  kind method_kind not null,
  needs_ref boolean not null default false,
  active boolean not null default true,
  sort int not null default 0
);

create table suppliers (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  contact text,
  active boolean not null default true
);

create table items (
  id uuid primary key default gen_random_uuid(),
  sku text not null unique,
  name text not null,
  category text not null default 'Supplies',
  unit text not null default 'pc',
  min_level numeric(12,3) not null default 0,
  reorder_level numeric(12,3) not null default 0,
  default_cost numeric(12,4) not null default 0,
  supplier_id uuid references suppliers(id),
  active boolean not null default true
);

create table services (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  category text not null,
  unit unit_kind not null,
  price numeric(12,2) not null check (price >= 0),
  min_qty numeric(10,2) not null default 0,
  production production_kind not null default 'none',
  kg_per_load numeric(10,2) not null default 0,
  retail_item_id uuid references items(id),
  active boolean not null default true,
  sort int not null default 0
);

-- Supplies used per FULL load, deducted when a load starts (stage = machine type).
create table service_recipes (
  service_id uuid not null references services(id),
  item_id uuid not null references items(id),
  stage load_type not null default 'wash',
  qty numeric(12,3) not null check (qty > 0),
  primary key (service_id, item_id, stage)
);

create table machines (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references branches(id),
  code text not null,
  type machine_type not null,
  capacity_kg numeric(6,1) not null default 8,
  active boolean not null default true,
  unique (branch_id, code)
);

create table customers (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  phone text,
  address text,
  home_branch_id uuid references branches(id),
  created_by uuid references profiles(id) default auth.uid(),
  created_at timestamptz not null default now()
);
create unique index customers_phone_uq on customers (regexp_replace(phone,'\D','','g')) where coalesce(phone,'') <> '';

-- =====================================================================
-- TRANSACTIONS
-- =====================================================================
create table shifts (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  branch_id uuid not null references branches(id),
  staff_id uuid not null references profiles(id),
  start_cash numeric(12,2) not null check (start_cash >= 0),
  opened_at timestamptz not null default now(),
  closed_at timestamptz,
  closed_by uuid references profiles(id),
  note text
);
create unique index shifts_one_open on shifts (staff_id, branch_id) where closed_at is null;

create table shift_counts (
  shift_id uuid not null references shifts(id),
  method_id uuid not null references payment_methods(id),
  expected numeric(12,2) not null,
  counted numeric(12,2) not null,
  variance numeric(12,2) generated always as (counted - expected) stored,
  primary key (shift_id, method_id)
);

create table orders (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  order_no text not null unique,
  order_date date not null,
  branch_id uuid not null references branches(id),
  customer_id uuid references customers(id),
  cashier_id uuid not null references profiles(id),
  subtotal numeric(12,2) not null check (subtotal >= 0),
  delivery_fee numeric(12,2) not null default 0 check (delivery_fee >= 0),
  other_charge numeric(12,2) not null default 0 check (other_charge >= 0),
  other_label text,
  charges numeric(12,2) generated always as (delivery_fee + other_charge) stored,
  discount numeric(12,2) not null default 0 check (discount >= 0),
  discount_reason text,
  discount_approved_by uuid references profiles(id),
  total numeric(12,2) not null check (total >= 0),
  fulfilment fulfil_kind not null default 'pickup',
  promised_date date,
  due_date date not null,
  notes text,
  invoice_ref text,                    -- BIR-registered invoice number, if any
  device_code text,
  created_at timestamptz not null default now(),
  check (total = subtotal + delivery_fee + other_charge - discount)
);
create index on orders (branch_id, order_date);
create index on orders (customer_id);

create table order_lines (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references orders(id),
  line_no int not null,
  service_id uuid not null references services(id),
  name text not null,
  category text not null,
  unit unit_kind not null,
  qty numeric(10,2) not null check (qty > 0),
  price numeric(12,2) not null check (price >= 0),
  amount numeric(12,2) not null,
  retail_item_id uuid references items(id),
  unique (order_id, line_no),
  check (amount = round(qty * price, 2))
);

create table job_orders (
  id uuid primary key default gen_random_uuid(),
  job_no text not null unique,
  order_id uuid not null references orders(id),
  kind production_kind not null check (kind <> 'none'),
  planned_loads int not null default 0,
  kg numeric(10,2) not null default 0,
  services_text text not null default '',
  instructions text,
  stage job_stage,
  stage_at timestamptz,
  stage_by uuid references profiles(id),
  created_at timestamptz not null default now()
);
create table job_lines (
  job_id uuid not null references job_orders(id),
  order_line_id uuid not null references order_lines(id),
  primary key (job_id, order_line_id)
);

create table order_adjustments (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  order_id uuid not null references orders(id),
  business_date date not null,
  amount numeric(12,2) not null check (amount <> 0),
  reason text not null,
  approved_by uuid not null references profiles(id),
  created_by uuid not null references profiles(id),
  created_at timestamptz not null default now()
);

create table order_cancellations (
  order_id uuid primary key references orders(id),
  kind text not null check (kind in ('void','cancel')),
  business_date date not null,
  reason text not null,
  approved_by uuid not null references profiles(id),
  created_by uuid not null references profiles(id),
  created_at timestamptz not null default now()
);

create table order_releases (
  order_id uuid primary key references orders(id),
  business_date date not null,
  mode fulfil_kind not null,
  rider text,
  reason text,
  approved_by uuid references profiles(id),
  balance_at_release numeric(12,2) not null default 0,
  created_by uuid not null references profiles(id),
  created_at timestamptz not null default now()
);

create table order_holds (
  id bigserial primary key,
  order_id uuid not null references orders(id),
  on_hold boolean not null,
  reason text,
  created_by uuid not null references profiles(id),
  created_at timestamptz not null default now()
);

-- Pickup & delivery runs. A delivery is tied to an order; a pickup becomes
-- linked to the order the shop creates after weighing the laundry.
create table trips (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  trip_no text not null unique,
  type trip_type not null,
  branch_id uuid not null references branches(id),
  customer_id uuid not null references customers(id),
  order_id uuid references orders(id),
  address text not null,
  landmark text,
  phone text,
  scheduled_date date not null,
  time_window text not null default 'Anytime',
  rider_id uuid references profiles(id),
  notes text,
  allow_balance boolean not null default false,     -- deliver even if not fully paid
  approved_by uuid references profiles(id),         -- manager who allowed that
  status trip_status not null default 'scheduled',
  status_reason text,
  details jsonb not null default '{}',              -- bags, est_kg, collected, received_by
  started_at timestamptz,
  completed_at timestamptz,
  created_by uuid not null references profiles(id),
  created_at timestamptz not null default now(),
  check (type = 'pickup' or order_id is not null)
);
create unique index trips_one_active_delivery on trips (order_id) where type = 'delivery' and status in ('scheduled','enroute');
create index on trips (branch_id, scheduled_date);
create index on trips (rider_id, scheduled_date);
alter table orders add column pickup_trip_id uuid references trips(id);
alter table order_releases add column trip_id uuid references trips(id);

create table trip_events (
  id bigserial primary key,
  trip_id uuid not null references trips(id),
  event text not null,
  status trip_status,
  rider_id uuid references profiles(id),
  reason text,
  details jsonb,
  created_by uuid references profiles(id),
  created_at timestamptz not null default now()
);

create table payments (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  order_id uuid not null references orders(id),
  branch_id uuid not null references branches(id),      -- branch whose drawer received it
  shift_id uuid not null references shifts(id),
  received_by uuid not null references profiles(id),
  business_date date not null,
  amount numeric(12,2) not null check (amount > 0),
  method_id uuid not null references payment_methods(id),
  reference text,
  tendered numeric(12,2),
  trip_id uuid references trips(id),              -- set when a rider collected it on delivery
  created_at timestamptz not null default now()
);
create unique index payments_ref_uq on payments (method_id, lower(btrim(reference))) where coalesce(btrim(reference),'') <> '';
create index on payments (branch_id, business_date);
create index on payments (order_id);

create table refunds (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  order_id uuid not null references orders(id),
  branch_id uuid not null references branches(id),
  shift_id uuid not null references shifts(id),
  staff_id uuid not null references profiles(id),
  business_date date not null,
  amount numeric(12,2) not null check (amount > 0),
  method_id uuid not null references payment_methods(id),
  reference text,
  reason text not null,
  approved_by uuid not null references profiles(id),
  created_at timestamptz not null default now()
);

create table loads (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  load_no text not null unique,
  job_id uuid not null references job_orders(id),
  order_id uuid not null references orders(id),
  branch_id uuid not null references branches(id),
  machine_id uuid not null references machines(id),
  type load_type not null,
  qty numeric(10,2) not null check (qty > 0),
  cycle text,
  staff_id uuid not null references profiles(id),
  business_date date not null,
  started_at timestamptz not null default now(),
  expected_end timestamptz not null,
  finished_at timestamptz,
  finished_by uuid references profiles(id)
);
create unique index loads_one_running_per_machine on loads (machine_id) where finished_at is null;

create table stock_movements (
  id uuid primary key default gen_random_uuid(),
  branch_id uuid not null references branches(id),
  item_id uuid not null references items(id),
  qty numeric(12,3) not null check (qty <> 0),
  unit_cost numeric(12,4),
  type move_type not null,
  ref_no text,
  source_table text,
  source_id uuid,
  business_date date not null,
  note text,
  created_by uuid references profiles(id),
  created_at timestamptz not null default now()
);
create index on stock_movements (branch_id, item_id, business_date);

create table expenses (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  branch_id uuid not null references branches(id),
  category text not null,
  amount numeric(12,2) not null check (amount > 0),
  business_date date not null,
  paid_from expense_source not null,
  shift_id uuid references shifts(id),
  reference text,
  period text,
  note text,
  staff_id uuid not null references profiles(id),
  created_at timestamptz not null default now(),
  voided_at timestamptz,
  voided_by uuid references profiles(id),
  void_reason text,
  void_approved_by uuid references profiles(id),
  check (paid_from <> 'drawer' or shift_id is not null)
);

create table purchase_orders (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  po_no text not null unique,
  branch_id uuid not null references branches(id),
  supplier_id uuid not null references suppliers(id),
  po_date date not null,
  created_by uuid not null references profiles(id),
  created_at timestamptz not null default now(),
  cancelled_at timestamptz,
  cancelled_by uuid references profiles(id),
  cancel_reason text
);
create table po_lines (
  id uuid primary key default gen_random_uuid(),
  po_id uuid not null references purchase_orders(id),
  item_id uuid not null references items(id),
  qty numeric(12,3) not null check (qty > 0),
  unit_cost numeric(12,4) not null check (unit_cost >= 0)
);
create table goods_receipts (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  gr_no text not null unique,
  po_id uuid not null references purchase_orders(id),
  business_date date not null,
  supplier_ref text,
  created_by uuid not null references profiles(id),
  created_at timestamptz not null default now()
);
create table gr_lines (
  id uuid primary key default gen_random_uuid(),
  gr_id uuid not null references goods_receipts(id),
  po_line_id uuid not null references po_lines(id),
  item_id uuid not null references items(id),
  qty numeric(12,3) not null check (qty > 0),
  unit_cost numeric(12,4) not null check (unit_cost >= 0)
);
create table supplier_payments (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  po_id uuid not null references purchase_orders(id),
  amount numeric(12,2) not null check (amount > 0),
  method text not null,
  reference text,
  business_date date not null,
  created_by uuid not null references profiles(id),
  created_at timestamptz not null default now()
);

create table stock_transfers (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null unique,
  transfer_no text not null unique,
  from_branch uuid not null references branches(id),
  to_branch uuid not null references branches(id),
  item_id uuid not null references items(id),
  qty numeric(12,3) not null check (qty > 0),
  business_date date not null,
  created_by uuid not null references profiles(id),
  created_at timestamptz not null default now(),
  check (from_branch <> to_branch)
);

create table audit_log (
  id bigserial primary key,
  at timestamptz not null default now(),
  actor uuid,
  table_name text not null,
  row_id text,
  action text not null,
  old_row jsonb,
  new_row jsonb
);
create index on audit_log (at desc);
create index on audit_log (table_name, row_id);

-- =====================================================================
-- IMMUTABILITY + AUDIT TRIGGERS
-- =====================================================================
create or replace function forbid_delete() returns trigger language plpgsql as $$
begin
  raise exception 'DELETE_NOT_ALLOWED: % records are permanent. Use void, cancel, refund, adjustment or set active = false.', TG_TABLE_NAME;
end $$;

-- guard_update('col1','col2'): only the listed columns may change.
create or replace function guard_update() returns trigger language plpgsql as $$
declare allowed text[] := coalesce(TG_ARGV::text[], '{}');
begin
  if (to_jsonb(old) - allowed) is distinct from (to_jsonb(new) - allowed) then
    raise exception 'UPDATE_NOT_ALLOWED: only % may change on %', allowed, TG_TABLE_NAME;
  end if;
  return new;
end $$;

create or replace function audit_row() returns trigger
language plpgsql security definer set search_path = public as $$
declare o jsonb := case when TG_OP <> 'INSERT' then to_jsonb(old) - 'pin_hash' end;
        n jsonb := case when TG_OP <> 'DELETE' then to_jsonb(new) - 'pin_hash' end;
begin
  insert into audit_log(actor, table_name, row_id, action, old_row, new_row)
  values (auth.uid(), TG_TABLE_NAME, coalesce(n->>'id', o->>'id', n->>'order_id', n->>'shift_id', n->>'key'), TG_OP, o, n);
  return coalesce(new, old);
end $$;

do $$
declare t text;
begin
  -- nothing is ever deleted
  foreach t in array array['branches','profiles','user_branches','payment_methods','suppliers','items','services','machines','customers',
    'shifts','shift_counts','orders','order_lines','job_orders','job_lines','order_adjustments','order_cancellations','order_releases','order_holds',
    'payments','refunds','loads','stock_movements','expenses','purchase_orders','po_lines','goods_receipts','gr_lines','supplier_payments',
    'stock_transfers','audit_log','devices','settings','trips','trip_events'] loop
    execute format('create trigger %I before delete on %I for each row execute function forbid_delete()', t||'_no_delete', t);
  end loop;
  -- fully immutable
  foreach t in array array['shift_counts','order_lines','job_lines','order_adjustments','order_cancellations','order_releases','order_holds',
    'payments','refunds','stock_movements','po_lines','goods_receipts','gr_lines','supplier_payments','stock_transfers','audit_log','trip_events'] loop
    execute format('create trigger %I before update on %I for each row execute function guard_update()', t||'_no_update', t);
  end loop;
  -- audit every change (except the audit log itself)
  foreach t in array array['branches','profiles','user_branches','settings','payment_methods','suppliers','items','services','service_recipes','machines','customers',
    'shifts','shift_counts','orders','order_lines','job_orders','order_adjustments','order_cancellations','order_releases','order_holds',
    'payments','refunds','loads','stock_movements','expenses','purchase_orders','po_lines','goods_receipts','gr_lines','supplier_payments','stock_transfers','devices','trips'] loop
    execute format('create trigger %I after insert or update or delete on %I for each row execute function audit_row()', t||'_audit', t);
  end loop;
end $$;

-- limited, one-way updates
create trigger orders_limited_update     before update on orders          for each row execute function guard_update('invoice_ref');
create trigger job_orders_limited_update before update on job_orders      for each row execute function guard_update('stage','stage_at','stage_by');
create trigger loads_limited_update      before update on loads           for each row execute function guard_update('finished_at','finished_by');
create trigger shifts_limited_update     before update on shifts          for each row execute function guard_update('closed_at','closed_by','note');
create trigger expenses_limited_update   before update on expenses        for each row execute function guard_update('voided_at','voided_by','void_reason','void_approved_by');
create trigger trips_limited_update     before update on trips           for each row execute function guard_update('status','status_reason','details','rider_id','scheduled_date','time_window','started_at','completed_at','order_id');
create trigger po_limited_update         before update on purchase_orders for each row execute function guard_update('cancelled_at','cancelled_by','cancel_reason');

-- =====================================================================
-- PERMISSION HELPERS
-- =====================================================================
create or replace function my_role() returns app_role
language sql stable security definer set search_path = public as $$
  select role from profiles where id = auth.uid() and active
$$;

create or replace function is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(my_role() in ('owner','manager','cashier','staff'), false)
$$;

create or replace function is_member() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(my_role() in ('owner','manager','cashier','staff','rider'), false)
$$;

create or replace function has_branch(b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from profiles p
    where p.id = auth.uid() and p.active
      and (p.role = 'owner' or exists (select 1 from user_branches ub where ub.user_id = p.id and ub.branch_id = b)))
$$;

create or replace function require_role(roles app_role[]) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'NOT_SIGNED_IN'; end if;
  if my_role() is null or not (my_role() = any(roles)) then raise exception 'ROLE_NOT_ALLOWED'; end if;
end $$;

-- Manager approval: a manager/owner approves themselves; anyone else needs
-- a manager's id + PIN, checked here on the server.
create or replace function check_approver(p_branch uuid, p_approver uuid, p_pin text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
begin
  if my_role() in ('owner','manager') and has_branch(p_branch) then return auth.uid(); end if;
  if p_approver is null or coalesce(p_pin,'') = '' then raise exception 'APPROVAL_REQUIRED'; end if;
  if not exists (
    select 1 from profiles p
    where p.id = p_approver and p.active and p.role in ('owner','manager') and p.pin_hash is not null
      and p.pin_hash = crypt(p_pin, p.pin_hash)
      and (p.role = 'owner' or exists (select 1 from user_branches ub where ub.user_id = p.id and ub.branch_id = p_branch))
  ) then raise exception 'APPROVAL_INVALID'; end if;
  return p_approver;
end $$;

create or replace function set_my_pin(p_pin text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_pin !~ '^\d{4,6}$' then raise exception 'PIN_FORMAT'; end if;
  update profiles set pin_hash = crypt(p_pin, gen_salt('bf')) where id = auth.uid();
end $$;

create or replace function set_user_pin(p_user uuid, p_pin text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform require_role(array['owner']::app_role[]);
  if p_pin !~ '^\d{4,6}$' then raise exception 'PIN_FORMAT'; end if;
  update profiles set pin_hash = crypt(p_pin, gen_salt('bf')) where id = p_user;
end $$;

-- New auth users get an INACTIVE profile. Role comes only from app_metadata
-- (set by the owner's create-staff Edge Function), never from user input.
create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles (id, full_name, username, role, active)
  values (new.id,
          coalesce(new.raw_app_meta_data->>'full_name', new.raw_user_meta_data->>'full_name', ''),
          new.raw_app_meta_data->>'username',
          coalesce((new.raw_app_meta_data->>'role')::app_role, 'staff'),
          coalesce((new.raw_app_meta_data->>'active')::boolean, false))
  on conflict (id) do nothing;
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users for each row execute function handle_new_user();

-- Run ONCE in the SQL editor after creating your own login in Authentication → Users:
--   select bootstrap_owner('you@example.com', 'Your Name', '123456');
create or replace function bootstrap_owner(p_email text, p_name text, p_pin text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v_id uuid;
begin
  select id into v_id from auth.users where lower(email) = lower(p_email);
  if v_id is null then raise exception 'No auth user with email %', p_email; end if;
  insert into profiles (id, full_name, role, active) values (v_id, p_name, 'owner', true)
  on conflict (id) do update set role = 'owner', active = true, full_name = excluded.full_name;
  update profiles set pin_hash = crypt(p_pin, gen_salt('bf')) where id = v_id;
  insert into user_branches (user_id, branch_id) select v_id, id from branches on conflict do nothing;
end $$;

-- =====================================================================
-- NUMBERING
-- =====================================================================
-- Online: SR-261129-0001 (server sequence per branch per day per document type).
-- Offline: SR-261129-AB001 (device code + device sequence), validated by pattern.
create or replace function next_doc_no(p_prefix text, p_date date) returns text
language plpgsql security definer set search_path = public as $$
declare k text := p_prefix || '-' || to_char(p_date, 'YYMMDD'); n int;
begin
  insert into doc_counters (key, last) values (k, 1)
  on conflict (key) do update set last = doc_counters.last + 1
  returning last into n;
  return k || '-' || lpad(n::text, 4, '0');
end $$;

create or replace function register_device(p_branch uuid, p_label text) returns text
language plpgsql security definer set search_path = public as $$
declare c text; chars text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; tries int := 0;
begin
  perform require_role(array['owner','manager','cashier','staff']::app_role[]);
  loop
    c := substr(chars, 1 + floor(random()*32)::int, 1) || substr(chars, 1 + floor(random()*32)::int, 1);
    begin
      insert into devices (code, branch_id, label, registered_by) values (c, p_branch, p_label, auth.uid());
      return c;
    exception when unique_violation then
      tries := tries + 1; if tries > 50 then raise exception 'NO_DEVICE_CODE_AVAILABLE'; end if;
    end;
  end loop;
end $$;

-- =====================================================================
-- MONEY HELPERS (single source of truth for balances)
-- =====================================================================
create or replace function order_net(o uuid) returns numeric
language sql stable security definer set search_path = public as $$
  select case when exists (select 1 from order_cancellations c where c.order_id = o) then 0
         else (select total from orders where id = o) + coalesce((select sum(amount) from order_adjustments where order_id = o), 0) end
$$;
create or replace function order_paid(o uuid) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce((select sum(amount) from payments where order_id = o), 0)
       - coalesce((select sum(amount) from refunds  where order_id = o), 0)
$$;
create or replace function order_balance(o uuid) returns numeric
language sql stable security definer set search_path = public as $$ select order_net(o) - order_paid(o) $$;

-- =====================================================================
-- RPC: SHIFTS
-- =====================================================================
create or replace function open_shift(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_branch uuid := (p->>'branch_id')::uuid;
begin
  select id into v_id from shifts where client_id = (p->>'client_id')::uuid;
  if found then return jsonb_build_object('id', v_id, 'duplicate', true); end if;
  perform require_role(array['owner','manager','cashier','rider']::app_role[]);
  if not has_branch(v_branch) then raise exception 'BRANCH_NOT_ALLOWED'; end if;
  if exists (select 1 from shifts where staff_id = auth.uid() and branch_id = v_branch and closed_at is null) then
    raise exception 'SHIFT_ALREADY_OPEN'; end if;
  insert into shifts (client_id, branch_id, staff_id, start_cash)
  values ((p->>'client_id')::uuid, v_branch, auth.uid(), round(coalesce((p->>'start_cash')::numeric, 0), 2))
  returning id into v_id;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function shift_expected(p_shift uuid)
returns table (method_id uuid, method_name text, start_cash numeric, paid_at_sale numeric, collections numeric, refunds numeric, drawer_expenses numeric, expected numeric)
language sql stable security definer set search_path = public as $$
  with s as (select * from shifts where id = p_shift),
  pay as (select p.method_id, sum(p.amount) filter (where p.business_date = o.order_date) at_sale,
                 sum(p.amount) filter (where p.business_date <> o.order_date) coll
          from payments p join orders o on o.id = p.order_id where p.shift_id = p_shift group by p.method_id),
  ref as (select r.method_id, sum(r.amount) amt from refunds r where r.shift_id = p_shift group by r.method_id),
  exp as (select coalesce(sum(amount), 0) amt from expenses where shift_id = p_shift and paid_from = 'drawer' and voided_at is null)
  select m.id, m.name,
         case when m.kind = 'cash' then s.start_cash else 0 end,
         coalesce(pay.at_sale, 0), coalesce(pay.coll, 0), coalesce(ref.amt, 0),
         case when m.kind = 'cash' then exp.amt else 0 end,
         round(case when m.kind = 'cash' then s.start_cash - exp.amt else 0 end + coalesce(pay.at_sale,0) + coalesce(pay.coll,0) - coalesce(ref.amt,0), 2)
  from payment_methods m cross join s cross join exp
  left join pay on pay.method_id = m.id left join ref on ref.method_id = m.id
  where m.active or pay.method_id is not null or ref.method_id is not null
  order by m.sort, m.name
$$;

create or replace function close_shift(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_s shifts%rowtype; r record; v_flag boolean := false;
begin
  select * into v_s from shifts where id = (p->>'shift_id')::uuid for update;
  if not found then raise exception 'SHIFT_NOT_FOUND'; end if;
  if v_s.closed_at is not null then return jsonb_build_object('id', v_s.id, 'duplicate', true); end if;
  if v_s.staff_id <> auth.uid() and not (my_role() in ('owner','manager') and has_branch(v_s.branch_id)) then raise exception 'NOT_YOUR_SHIFT'; end if;
  for r in select * from shift_expected(v_s.id) loop
    insert into shift_counts (shift_id, method_id, expected, counted)
    values (v_s.id, r.method_id, r.expected, round(coalesce((p->'counts'->>(r.method_id::text))::numeric, 0), 2));
    if abs(coalesce((p->'counts'->>(r.method_id::text))::numeric, 0) - r.expected) >= 0.01 then v_flag := true; end if;
  end loop;
  update shifts set closed_at = now(), closed_by = auth.uid(), note = p->>'note' where id = v_s.id;
  return jsonb_build_object('id', v_s.id, 'has_variance', v_flag);
end $$;

-- =====================================================================
-- RPC: PAYMENTS (sale-time payment and later collection use the same call)
-- =====================================================================
create or replace function record_payment(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_o orders%rowtype; v_s shifts%rowtype; v_m payment_methods%rowtype; v_id uuid;
        v_amt numeric := round((p->>'amount')::numeric, 2);
        v_ref text := nullif(btrim(coalesce(p->>'reference', '')), '');
        v_date date := coalesce((p->>'business_date')::date, biz_today());
begin
  select id into v_id from payments where client_id = (p->>'client_id')::uuid;
  if found then return jsonb_build_object('id', v_id, 'duplicate', true); end if;
  perform require_role(array['owner','manager','cashier']::app_role[]);
  select * into v_o from orders where id = (p->>'order_id')::uuid for update;
  if not found then raise exception 'ORDER_NOT_FOUND'; end if;
  if exists (select 1 from order_cancellations where order_id = v_o.id) then raise exception 'ORDER_CANCELLED'; end if;
  if v_amt is null or v_amt <= 0 then raise exception 'BAD_AMOUNT'; end if;
  if v_amt > order_balance(v_o.id) + 0.004 then raise exception 'AMOUNT_EXCEEDS_BALANCE'; end if;
  select * into v_m from payment_methods where id = (p->>'method_id')::uuid and active;
  if not found then raise exception 'METHOD_NOT_FOUND'; end if;
  if v_m.needs_ref and v_ref is null then raise exception 'REFERENCE_REQUIRED'; end if;
  select * into v_s from shifts where id = (p->>'shift_id')::uuid and closed_at is null and staff_id = auth.uid();
  if not found then raise exception 'OPEN_SHIFT_REQUIRED'; end if;
  if v_date > biz_today() or v_date < v_o.order_date then raise exception 'BAD_BUSINESS_DATE'; end if;
  begin
    insert into payments (client_id, order_id, branch_id, shift_id, received_by, business_date, amount, method_id, reference, tendered)
    values ((p->>'client_id')::uuid, v_o.id, v_s.branch_id, v_s.id, auth.uid(), v_date, v_amt, v_m.id, v_ref, (p->>'tendered')::numeric)
    returning id into v_id;
  exception when unique_violation then raise exception 'REFERENCE_ALREADY_USED';
  end;
  return jsonb_build_object('id', v_id, 'balance', order_balance(v_o.id), 'is_collection', v_date <> v_o.order_date);
end $$;

-- =====================================================================
-- RPC: CREATE ORDER  (order + lines + job orders + optional payment, atomically)
-- =====================================================================
create or replace function create_order(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_ex orders%rowtype; v_b branches%rowtype; v_set settings%rowtype; v_svc services%rowtype;
  v_id uuid := gen_random_uuid();
  v_no text := nullif(p->>'order_no', '');
  v_date date := coalesce((p->>'business_date')::date, biz_today());
  v_delivery numeric := round(coalesce((p->>'delivery_fee')::numeric, 0), 2);
  v_other numeric := round(coalesce((p->>'other_charge')::numeric, 0), 2);
  v_discount numeric := round(coalesce((p->>'discount')::numeric, 0), 2);
  v_pay jsonb := p->'payment'; v_pay_amt numeric := round(coalesce((p->'payment'->>'amount')::numeric, 0), 2);
  v_subtotal numeric := 0; v_total numeric; v_approver uuid; r record; v_qty numeric; v_price numeric; v_line_id uuid;
  v_machine boolean := false; v_manual boolean := false; v_job_m uuid; v_job_x uuid; v_jn int := 0;
  v_m_loads int := 0; v_m_kg numeric := 0; v_m_text text := ''; v_x_text text := ''; v_desc text;
begin
  select * into v_ex from orders where client_id = (p->>'client_id')::uuid;
  if found then return jsonb_build_object('id', v_ex.id, 'order_no', v_ex.order_no, 'duplicate', true); end if;
  perform require_role(array['owner','manager','cashier']::app_role[]);
  select * into v_b from branches where id = (p->>'branch_id')::uuid and active;
  if not found then raise exception 'BRANCH_NOT_FOUND'; end if;
  if not has_branch(v_b.id) then raise exception 'BRANCH_NOT_ALLOWED'; end if;
  if v_date > biz_today() or v_date < biz_today() - 7 then raise exception 'BAD_BUSINESS_DATE'; end if;
  if jsonb_array_length(coalesce(p->'lines', '[]'::jsonb)) = 0 then raise exception 'NO_LINES'; end if;
  select * into v_set from settings where id = 1;

  for r in select e.value v from jsonb_array_elements(p->'lines') e loop
    select * into v_svc from services where id = (r.v->>'service_id')::uuid and active;
    if not found then raise exception 'SERVICE_NOT_FOUND'; end if;
    v_qty := (r.v->>'qty')::numeric;
    if v_qty is null or v_qty <= 0 then raise exception 'BAD_QTY'; end if;
    v_price := coalesce((r.v->>'price')::numeric, v_svc.price);
    if v_price <> v_svc.price and my_role() not in ('owner','manager') then raise exception 'PRICE_OVERRIDE_NOT_ALLOWED'; end if;
    v_subtotal := v_subtotal + round(v_qty * v_price, 2);
    v_desc := v_svc.name || ' ' || trim(to_char(v_qty, 'FM999990.##')) || v_svc.unit;
    if v_svc.production = 'machine' then
      v_machine := true;
      v_m_loads := v_m_loads + case when v_svc.unit = 'kg' and v_svc.kg_per_load > 0 then ceil(v_qty / v_svc.kg_per_load) else ceil(v_qty) end;
      v_m_kg := v_m_kg + case when v_svc.unit = 'kg' then v_qty else 0 end;
      v_m_text := v_m_text || case when v_m_text = '' then '' else ', ' end || v_desc;
    elsif v_svc.production = 'manual' then
      v_manual := true;
      v_x_text := v_x_text || case when v_x_text = '' then '' else ', ' end || v_desc;
    end if;
  end loop;

  if v_discount > v_subtotal + v_delivery + v_other then raise exception 'BAD_DISCOUNT'; end if;
  if v_discount > 0 and coalesce(p->>'discount_reason', '') = '' then raise exception 'DISCOUNT_REASON_REQUIRED'; end if;
  if v_subtotal + v_delivery + v_other > 0
     and v_discount / (v_subtotal + v_delivery + v_other) * 100 > v_set.cashier_discount_pct + 0.001 then
    v_approver := check_approver(v_b.id, (p->>'approver_id')::uuid, p->>'approver_pin');
  end if;
  v_total := v_subtotal + v_delivery + v_other - v_discount;
  if (v_machine or v_manual or p->>'fulfilment' = 'delivery' or v_pay_amt < v_total) and (p->>'customer_id') is null then
    raise exception 'CUSTOMER_REQUIRED'; end if;

  if (p->>'pickup_trip_id') is not null and not exists (
       select 1 from trips t where t.id = (p->>'pickup_trip_id')::uuid and t.type = 'pickup' and t.status = 'done'
         and t.order_id is null and t.branch_id = v_b.id and t.customer_id = (p->>'customer_id')::uuid) then
    raise exception 'PICKUP_NOT_AVAILABLE'; end if;
  if v_no is null then v_no := next_doc_no(v_b.code, v_date);
  elsif v_no !~ ('^' || v_b.code || '-[0-9]{6}-[A-Z0-9]{2}[0-9]{3,}$') then raise exception 'BAD_ORDER_NO';
  end if;

  insert into orders (id, client_id, order_no, order_date, branch_id, customer_id, cashier_id, subtotal, delivery_fee, other_charge, other_label,
                      discount, discount_reason, discount_approved_by, total, fulfilment, promised_date, due_date, notes, invoice_ref, device_code, pickup_trip_id)
  values (v_id, (p->>'client_id')::uuid, v_no, v_date, v_b.id, (p->>'customer_id')::uuid, auth.uid(), v_subtotal, v_delivery, v_other, p->>'other_label',
          v_discount, nullif(p->>'discount_reason', ''), v_approver, v_total, coalesce((p->>'fulfilment')::fulfil_kind, 'pickup'),
          coalesce((p->>'promised_date')::date, v_date + 1), v_date + v_set.ar_days, p->>'notes', nullif(p->>'invoice_ref', ''), p->>'device_code', (p->>'pickup_trip_id')::uuid);

  if v_machine then v_jn := v_jn + 1;
    insert into job_orders (job_no, order_id, kind, planned_loads, kg, services_text, instructions)
    values (v_no || '-J' || v_jn, v_id, 'machine', v_m_loads, v_m_kg, v_m_text, p->>'notes') returning id into v_job_m; end if;
  if v_manual then v_jn := v_jn + 1;
    insert into job_orders (job_no, order_id, kind, services_text, instructions)
    values (v_no || '-J' || v_jn, v_id, 'manual', v_x_text, p->>'notes') returning id into v_job_x; end if;

  for r in select e.value v, e.ordinality n from jsonb_array_elements(p->'lines') with ordinality e loop
    select * into v_svc from services where id = (r.v->>'service_id')::uuid;
    v_qty := (r.v->>'qty')::numeric; v_price := coalesce((r.v->>'price')::numeric, v_svc.price);
    insert into order_lines (order_id, line_no, service_id, name, category, unit, qty, price, amount, retail_item_id)
    values (v_id, r.n, v_svc.id, v_svc.name, v_svc.category, v_svc.unit, v_qty, v_price, round(v_qty * v_price, 2), v_svc.retail_item_id)
    returning id into v_line_id;
    if v_svc.retail_item_id is not null then
      insert into stock_movements (branch_id, item_id, qty, type, ref_no, source_table, source_id, business_date, created_by)
      values (v_b.id, v_svc.retail_item_id, -v_qty, 'retail_sale', v_no, 'order_lines', v_line_id, v_date, auth.uid());
    end if;
    if v_svc.production = 'machine' then insert into job_lines values (v_job_m, v_line_id);
    elsif v_svc.production = 'manual' then insert into job_lines values (v_job_x, v_line_id);
    end if;
  end loop;

  if v_pay_amt > 0 then
    perform record_payment(v_pay || jsonb_build_object('order_id', v_id, 'business_date', v_date));
  end if;
  if (p->>'pickup_trip_id') is not null then
    update trips set order_id = v_id where id = (p->>'pickup_trip_id')::uuid;
    insert into trip_events (trip_id, event, created_by) values ((p->>'pickup_trip_id')::uuid, 'order_created', auth.uid());
  end if;
  if not v_machine and not v_manual then   -- retail / self-service: handed over at the counter
    insert into order_releases (order_id, business_date, mode, reason, created_by) values (v_id, v_date, 'pickup', 'No laundry processing', auth.uid());
  end if;

  return jsonb_build_object('id', v_id, 'order_no', v_no, 'total', v_total, 'balance', order_balance(v_id));
end $$;

-- =====================================================================
-- RPC: ORDER CORRECTIONS + RELEASE
-- =====================================================================
create or replace function adjust_order(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_o orders%rowtype; v_id uuid; v_ap uuid; v_new numeric := round((p->>'new_total')::numeric, 2); v_amt numeric;
begin
  select id into v_id from order_adjustments where client_id = (p->>'client_id')::uuid;
  if found then return jsonb_build_object('id', v_id, 'duplicate', true); end if;
  perform require_role(array['owner','manager','cashier']::app_role[]);
  select * into v_o from orders where id = (p->>'order_id')::uuid for update;
  if not found or not has_branch(v_o.branch_id) then raise exception 'ORDER_NOT_FOUND'; end if;
  if exists (select 1 from order_cancellations where order_id = v_o.id) then raise exception 'ORDER_CANCELLED'; end if;
  if coalesce(p->>'reason', '') = '' then raise exception 'REASON_REQUIRED'; end if;
  if v_new is null or v_new < 0 then raise exception 'BAD_AMOUNT'; end if;
  if v_new < order_paid(v_o.id) then raise exception 'BELOW_AMOUNT_PAID'; end if;
  v_amt := v_new - order_net(v_o.id);
  if v_amt = 0 then raise exception 'NO_CHANGE'; end if;
  v_ap := check_approver(v_o.branch_id, (p->>'approver_id')::uuid, p->>'approver_pin');
  insert into order_adjustments (client_id, order_id, business_date, amount, reason, approved_by, created_by)
  values ((p->>'client_id')::uuid, v_o.id, biz_today(), v_amt, p->>'reason', v_ap, auth.uid()) returning id into v_id;
  return jsonb_build_object('id', v_id, 'balance', order_balance(v_o.id));
end $$;

create or replace function cancel_order(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_o orders%rowtype; v_ap uuid; v_paid numeric; v_s shifts%rowtype; v_kind text;
begin
  perform require_role(array['owner','manager','cashier']::app_role[]);
  select * into v_o from orders where id = (p->>'order_id')::uuid for update;
  if not found or not has_branch(v_o.branch_id) then raise exception 'ORDER_NOT_FOUND'; end if;
  if exists (select 1 from order_cancellations where order_id = v_o.id) then return jsonb_build_object('id', v_o.id, 'duplicate', true); end if;
  if coalesce(p->>'reason', '') = '' then raise exception 'REASON_REQUIRED'; end if;
  v_ap := check_approver(v_o.branch_id, (p->>'approver_id')::uuid, p->>'approver_pin');
  v_kind := case when v_o.order_date = biz_today() then 'void' else 'cancel' end;
  v_paid := order_paid(v_o.id);
  if v_paid > 0 then
    select * into v_s from shifts where id = (p->>'shift_id')::uuid and closed_at is null and staff_id = auth.uid();
    if not found then raise exception 'OPEN_SHIFT_REQUIRED'; end if;
    if (p->>'refund_method_id') is null then raise exception 'REFUND_METHOD_REQUIRED'; end if;
    insert into refunds (client_id, order_id, branch_id, shift_id, staff_id, business_date, amount, method_id, reference, reason, approved_by)
    values (coalesce((p->>'refund_client_id')::uuid, gen_random_uuid()), v_o.id, v_s.branch_id, v_s.id, auth.uid(), biz_today(), v_paid,
            (p->>'refund_method_id')::uuid, p->>'refund_reference', initcap(v_kind) || ': ' || (p->>'reason'), v_ap);
  end if;
  insert into order_cancellations (order_id, kind, business_date, reason, approved_by, created_by)
  values (v_o.id, v_kind, biz_today(), p->>'reason', v_ap, auth.uid());
  insert into stock_movements (branch_id, item_id, qty, type, ref_no, source_table, source_id, business_date, created_by)
  select v_o.branch_id, l.retail_item_id, l.qty, 'retail_return', v_o.order_no, 'order_lines', l.id, biz_today(), auth.uid()
  from order_lines l where l.order_id = v_o.id and l.retail_item_id is not null;
  return jsonb_build_object('id', v_o.id, 'kind', v_kind, 'refunded', v_paid);
end $$;

create or replace function release_order(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_o orders%rowtype; v_bal numeric; v_ap uuid;
begin
  perform require_role(array['owner','manager','cashier']::app_role[]);
  select * into v_o from orders where id = (p->>'order_id')::uuid for update;
  if not found or not has_branch(v_o.branch_id) then raise exception 'ORDER_NOT_FOUND'; end if;
  if exists (select 1 from order_releases where order_id = v_o.id) then return jsonb_build_object('id', v_o.id, 'duplicate', true); end if;
  if exists (select 1 from order_cancellations where order_id = v_o.id) then raise exception 'ORDER_CANCELLED'; end if;
  v_bal := order_balance(v_o.id);
  if v_bal > 0.004 then
    if coalesce(p->>'reason', '') = '' then raise exception 'REASON_REQUIRED'; end if;
    v_ap := check_approver(v_o.branch_id, (p->>'approver_id')::uuid, p->>'approver_pin');
  end if;
  insert into order_releases (order_id, business_date, mode, rider, reason, approved_by, balance_at_release, created_by)
  values (v_o.id, biz_today(), coalesce((p->>'mode')::fulfil_kind, 'pickup'), p->>'rider', p->>'reason', v_ap, greatest(v_bal, 0), auth.uid());
  return jsonb_build_object('id', v_o.id, 'balance_at_release', greatest(v_bal, 0));
end $$;

create or replace function set_hold(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_o orders%rowtype;
begin
  perform require_role(array['owner','manager','cashier','staff']::app_role[]);
  select * into v_o from orders where id = (p->>'order_id')::uuid;
  if not found or not has_branch(v_o.branch_id) then raise exception 'ORDER_NOT_FOUND'; end if;
  if (p->>'on_hold')::boolean and coalesce(p->>'reason', '') = '' then raise exception 'REASON_REQUIRED'; end if;
  insert into order_holds (order_id, on_hold, reason, created_by) values (v_o.id, (p->>'on_hold')::boolean, p->>'reason', auth.uid());
end $$;

create or replace function set_invoice_ref(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_o orders%rowtype;
begin
  perform require_role(array['owner','manager','cashier']::app_role[]);
  select * into v_o from orders where id = (p->>'order_id')::uuid;
  if not found or not has_branch(v_o.branch_id) then raise exception 'ORDER_NOT_FOUND'; end if;
  update orders set invoice_ref = nullif(btrim(p->>'invoice_ref'), '') where id = v_o.id;
end $$;

-- =====================================================================
-- RPC: PRODUCTION  (the ONLY place supplies are consumed by laundry)
-- =====================================================================
create or replace function start_load(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_j job_orders%rowtype; v_o orders%rowtype; v_m machines%rowtype; v_id uuid; v_type load_type; v_n int; v_lines int;
        v_qty numeric := (p->>'qty')::numeric; v_load_no text; v_min int;
begin
  select id into v_id from loads where client_id = (p->>'client_id')::uuid;
  if found then return jsonb_build_object('id', v_id, 'duplicate', true); end if;
  perform require_role(array['owner','manager','cashier','staff']::app_role[]);
  select * into v_j from job_orders where id = (p->>'job_id')::uuid for update;
  if not found or v_j.kind <> 'machine' then raise exception 'JOB_NOT_FOUND'; end if;
  select * into v_o from orders where id = v_j.order_id;
  if not has_branch(v_o.branch_id) then raise exception 'BRANCH_NOT_ALLOWED'; end if;
  if exists (select 1 from order_cancellations where order_id = v_o.id) then raise exception 'ORDER_CANCELLED'; end if;
  if exists (select 1 from order_releases where order_id = v_o.id) then raise exception 'ORDER_RELEASED'; end if;
  select * into v_m from machines where id = (p->>'machine_id')::uuid and active and branch_id = v_o.branch_id;
  if not found then raise exception 'MACHINE_NOT_FOUND'; end if;
  if v_qty is null or v_qty <= 0 then raise exception 'BAD_QTY'; end if;
  v_type := case when v_m.type = 'dryer' then 'dry'::load_type else 'wash'::load_type end;
  v_min := coalesce((p->>'minutes')::int, case when v_type = 'dry' then (select dry_minutes from settings) else (select wash_minutes from settings) end);
  select count(*) + 1 into v_n from loads where job_id = v_j.id;
  v_load_no := v_j.job_no || '-L' || v_n;
  begin
    insert into loads (client_id, load_no, job_id, order_id, branch_id, machine_id, type, qty, cycle, staff_id, business_date, expected_end)
    values ((p->>'client_id')::uuid, v_load_no, v_j.id, v_o.id, v_o.branch_id, v_m.id, v_type, v_qty, p->>'cycle', auth.uid(), biz_today(), now() + make_interval(mins => v_min))
    returning id into v_id;
  exception when unique_violation then raise exception 'MACHINE_BUSY';
  end;
  -- consumption: recipe per full load, scaled by kg loaded (kg services), split across the job's lines
  select count(*) into v_lines from job_lines where job_id = v_j.id;
  insert into stock_movements (branch_id, item_id, qty, type, ref_no, source_table, source_id, business_date, created_by)
  select v_o.branch_id, sr.item_id,
         -round(sum(sr.qty * (case when s.unit = 'kg' and s.kg_per_load > 0 then least(1, v_qty / s.kg_per_load) else 1 end) / greatest(v_lines, 1)), 3),
         'used_in_load', v_load_no, 'loads', v_id, biz_today(), auth.uid()
  from job_lines jl join order_lines ol on ol.id = jl.order_line_id join services s on s.id = ol.service_id
  join service_recipes sr on sr.service_id = s.id and sr.stage = v_type
  where jl.job_id = v_j.id
  group by sr.item_id
  having round(sum(sr.qty * (case when s.unit = 'kg' and s.kg_per_load > 0 then least(1, v_qty / s.kg_per_load) else 1 end) / greatest(v_lines, 1)), 3) <> 0;
  return jsonb_build_object('id', v_id, 'load_no', v_load_no);
end $$;

create or replace function finish_load(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_l loads%rowtype;
begin
  perform require_role(array['owner','manager','cashier','staff']::app_role[]);
  select * into v_l from loads where id = (p->>'load_id')::uuid for update;
  if not found or not has_branch(v_l.branch_id) then raise exception 'LOAD_NOT_FOUND'; end if;
  if v_l.finished_at is null then update loads set finished_at = now(), finished_by = auth.uid() where id = v_l.id; end if;
end $$;

create or replace function set_job_stage(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_j job_orders%rowtype; v_branch uuid;
begin
  perform require_role(array['owner','manager','cashier','staff']::app_role[]);
  select * into v_j from job_orders where id = (p->>'job_id')::uuid for update;
  select branch_id into v_branch from orders where id = v_j.order_id;
  if not found or not has_branch(v_branch) then raise exception 'JOB_NOT_FOUND'; end if;
  if exists (select 1 from loads where job_id = v_j.id and finished_at is null) then raise exception 'LOAD_STILL_RUNNING'; end if;
  update job_orders set stage = (p->>'stage')::job_stage, stage_at = now(), stage_by = auth.uid() where id = v_j.id;
end $$;

-- =====================================================================
-- RPC: INVENTORY, PURCHASING, EXPENSES
-- =====================================================================
create or replace function adjust_stock(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_branch uuid := (p->>'branch_id')::uuid; v_item uuid := (p->>'item_id')::uuid; v_ap uuid; v_onhand numeric; v_diff numeric; v_kind move_type;
begin
  perform require_role(array['owner','manager','cashier','staff']::app_role[]);
  if not has_branch(v_branch) then raise exception 'BRANCH_NOT_ALLOWED'; end if;
  if coalesce(p->>'reason', '') = '' then raise exception 'REASON_REQUIRED'; end if;
  v_ap := check_approver(v_branch, (p->>'approver_id')::uuid, p->>'approver_pin');
  select coalesce(sum(qty), 0) into v_onhand from stock_movements where branch_id = v_branch and item_id = v_item;
  if (p->>'counted') is not null then v_kind := 'physical_count'; v_diff := (p->>'counted')::numeric - v_onhand;
  else v_kind := 'adjustment'; v_diff := (p->>'qty')::numeric; end if;
  if v_diff is null or v_diff = 0 then raise exception 'NO_CHANGE'; end if;
  insert into stock_movements (branch_id, item_id, qty, type, ref_no, business_date, note, created_by)
  values (v_branch, v_item, v_diff, v_kind, null, biz_today(),
          (p->>'reason') || case when v_kind = 'physical_count' then format(' (system %s, counted %s, approved by %s)', v_onhand, p->>'counted', v_ap) else format(' (approved by %s)', v_ap) end,
          auth.uid());
  return jsonb_build_object('diff', v_diff, 'on_hand', v_onhand + v_diff);
end $$;

create or replace function transfer_stock(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_from uuid := (p->>'from_branch')::uuid; v_to uuid := (p->>'to_branch')::uuid; v_item uuid := (p->>'item_id')::uuid;
        v_qty numeric := (p->>'qty')::numeric; v_no text; v_code text;
begin
  select id into v_id from stock_transfers where client_id = (p->>'client_id')::uuid;
  if found then return jsonb_build_object('id', v_id, 'duplicate', true); end if;
  perform require_role(array['owner','manager','cashier','staff']::app_role[]);
  if not has_branch(v_from) then raise exception 'BRANCH_NOT_ALLOWED'; end if;
  if v_qty is null or v_qty <= 0 then raise exception 'BAD_QTY'; end if;
  if v_qty > (select coalesce(sum(qty), 0) from stock_movements where branch_id = v_from and item_id = v_item) then raise exception 'NOT_ENOUGH_STOCK'; end if;
  select code into v_code from branches where id = v_from;
  v_no := next_doc_no('TR-' || v_code, biz_today());
  insert into stock_transfers (client_id, transfer_no, from_branch, to_branch, item_id, qty, business_date, created_by)
  values ((p->>'client_id')::uuid, v_no, v_from, v_to, v_item, v_qty, biz_today(), auth.uid()) returning id into v_id;
  insert into stock_movements (branch_id, item_id, qty, type, ref_no, source_table, source_id, business_date, created_by) values
    (v_from, v_item, -v_qty, 'transfer_out', v_no, 'stock_transfers', v_id, biz_today(), auth.uid()),
    (v_to,   v_item,  v_qty, 'transfer_in',  v_no, 'stock_transfers', v_id, biz_today(), auth.uid());
  return jsonb_build_object('id', v_id, 'transfer_no', v_no);
end $$;

create or replace function create_po(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_branch uuid := (p->>'branch_id')::uuid; v_no text; r record;
begin
  select id into v_id from purchase_orders where client_id = (p->>'client_id')::uuid;
  if found then return jsonb_build_object('id', v_id, 'duplicate', true); end if;
  perform require_role(array['owner','manager']::app_role[]);
  if not has_branch(v_branch) then raise exception 'BRANCH_NOT_ALLOWED'; end if;
  if jsonb_array_length(coalesce(p->'lines', '[]'::jsonb)) = 0 then raise exception 'NO_LINES'; end if;
  v_no := next_doc_no('PO-' || (select code from branches where id = v_branch), coalesce((p->>'po_date')::date, biz_today()));
  insert into purchase_orders (client_id, po_no, branch_id, supplier_id, po_date, created_by)
  values ((p->>'client_id')::uuid, v_no, v_branch, (p->>'supplier_id')::uuid, coalesce((p->>'po_date')::date, biz_today()), auth.uid()) returning id into v_id;
  for r in select e.value v from jsonb_array_elements(p->'lines') e loop
    insert into po_lines (po_id, item_id, qty, unit_cost) values (v_id, (r.v->>'item_id')::uuid, (r.v->>'qty')::numeric, coalesce((r.v->>'unit_cost')::numeric, 0));
  end loop;
  return jsonb_build_object('id', v_id, 'po_no', v_no);
end $$;

create or replace function receive_goods(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_po purchase_orders%rowtype; v_id uuid; v_no text; r record; v_pl po_lines%rowtype; v_recv numeric; v_qty numeric;
begin
  select id into v_id from goods_receipts where client_id = (p->>'client_id')::uuid;
  if found then return jsonb_build_object('id', v_id, 'duplicate', true); end if;
  perform require_role(array['owner','manager','cashier','staff']::app_role[]);
  select * into v_po from purchase_orders where id = (p->>'po_id')::uuid for update;
  if not found or not has_branch(v_po.branch_id) then raise exception 'PO_NOT_FOUND'; end if;
  if v_po.cancelled_at is not null then raise exception 'PO_CANCELLED'; end if;
  v_no := next_doc_no('GR-' || (select code from branches where id = v_po.branch_id), biz_today());
  insert into goods_receipts (client_id, gr_no, po_id, business_date, supplier_ref, created_by)
  values ((p->>'client_id')::uuid, v_no, v_po.id, biz_today(), p->>'supplier_ref', auth.uid()) returning id into v_id;
  for r in select e.value v from jsonb_array_elements(coalesce(p->'lines', '[]'::jsonb)) e loop
    v_qty := (r.v->>'qty')::numeric;
    continue when v_qty is null or v_qty <= 0;
    select * into v_pl from po_lines where id = (r.v->>'po_line_id')::uuid and po_id = v_po.id;
    if not found then raise exception 'PO_LINE_NOT_FOUND'; end if;
    select coalesce(sum(qty), 0) into v_recv from gr_lines where po_line_id = v_pl.id;
    if v_recv + v_qty > v_pl.qty then raise exception 'OVER_RECEIPT'; end if;
    insert into gr_lines (gr_id, po_line_id, item_id, qty, unit_cost) values (v_id, v_pl.id, v_pl.item_id, v_qty, coalesce((r.v->>'unit_cost')::numeric, v_pl.unit_cost));
    insert into stock_movements (branch_id, item_id, qty, unit_cost, type, ref_no, source_table, source_id, business_date, created_by)
    values (v_po.branch_id, v_pl.item_id, v_qty, coalesce((r.v->>'unit_cost')::numeric, v_pl.unit_cost), 'goods_received', v_no, 'goods_receipts', v_id, biz_today(), auth.uid());
  end loop;
  if not exists (select 1 from gr_lines where gr_id = v_id) then raise exception 'NOTHING_RECEIVED'; end if;
  return jsonb_build_object('id', v_id, 'gr_no', v_no);
end $$;

create or replace function pay_supplier(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_po purchase_orders%rowtype; v_id uuid; v_amt numeric := round((p->>'amount')::numeric, 2); v_total numeric; v_paid numeric;
begin
  select id into v_id from supplier_payments where client_id = (p->>'client_id')::uuid;
  if found then return jsonb_build_object('id', v_id, 'duplicate', true); end if;
  perform require_role(array['owner','manager']::app_role[]);
  select * into v_po from purchase_orders where id = (p->>'po_id')::uuid for update;
  if not found or not has_branch(v_po.branch_id) then raise exception 'PO_NOT_FOUND'; end if;
  select coalesce(sum(qty * unit_cost), 0) into v_total from po_lines where po_id = v_po.id;
  select coalesce(sum(amount), 0) into v_paid from supplier_payments where po_id = v_po.id;
  if v_amt is null or v_amt <= 0 or v_paid + v_amt > round(v_total, 2) + 0.004 then raise exception 'BAD_AMOUNT'; end if;
  insert into supplier_payments (client_id, po_id, amount, method, reference, business_date, created_by)
  values ((p->>'client_id')::uuid, v_po.id, v_amt, coalesce(p->>'method', 'Bank transfer'), p->>'reference', coalesce((p->>'business_date')::date, biz_today()), auth.uid())
  returning id into v_id;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function cancel_po(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_po purchase_orders%rowtype;
begin
  perform require_role(array['owner','manager']::app_role[]);
  select * into v_po from purchase_orders where id = (p->>'po_id')::uuid for update;
  if not found or not has_branch(v_po.branch_id) then raise exception 'PO_NOT_FOUND'; end if;
  if exists (select 1 from goods_receipts where po_id = v_po.id) then raise exception 'PO_HAS_RECEIPTS'; end if;
  if coalesce(p->>'reason', '') = '' then raise exception 'REASON_REQUIRED'; end if;
  update purchase_orders set cancelled_at = now(), cancelled_by = auth.uid(), cancel_reason = p->>'reason' where id = v_po.id and cancelled_at is null;
end $$;

create or replace function record_expense(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_branch uuid := (p->>'branch_id')::uuid; v_src expense_source := (p->>'paid_from')::expense_source; v_shift uuid;
begin
  select id into v_id from expenses where client_id = (p->>'client_id')::uuid;
  if found then return jsonb_build_object('id', v_id, 'duplicate', true); end if;
  perform require_role(array['owner','manager','cashier','rider']::app_role[]);
  if not has_branch(v_branch) then raise exception 'BRANCH_NOT_ALLOWED'; end if;
  if v_src = 'drawer' then
    select id into v_shift from shifts where id = (p->>'shift_id')::uuid and closed_at is null and staff_id = auth.uid() and branch_id = v_branch;
    if not found then raise exception 'OPEN_SHIFT_REQUIRED'; end if;
  elsif my_role() in ('cashier','rider') then raise exception 'ROLE_NOT_ALLOWED';
  end if;
  insert into expenses (client_id, branch_id, category, amount, business_date, paid_from, shift_id, reference, period, note, staff_id)
  values ((p->>'client_id')::uuid, v_branch, p->>'category', round((p->>'amount')::numeric, 2), coalesce((p->>'business_date')::date, biz_today()),
          v_src, v_shift, p->>'reference', p->>'period', p->>'note', auth.uid()) returning id into v_id;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function void_expense(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_e expenses%rowtype; v_ap uuid;
begin
  perform require_role(array['owner','manager','cashier']::app_role[]);
  select * into v_e from expenses where id = (p->>'expense_id')::uuid for update;
  if not found or not has_branch(v_e.branch_id) then raise exception 'EXPENSE_NOT_FOUND'; end if;
  if coalesce(p->>'reason', '') = '' then raise exception 'REASON_REQUIRED'; end if;
  v_ap := check_approver(v_e.branch_id, (p->>'approver_id')::uuid, p->>'approver_pin');
  update expenses set voided_at = now(), voided_by = auth.uid(), void_reason = p->>'reason', void_approved_by = v_ap where id = v_e.id and voided_at is null;
end $$;

-- =====================================================================
-- RPC: PICKUP & DELIVERY
-- =====================================================================
create or replace function _trip_event(p_trip uuid, p_event text, p_status trip_status, p_rider uuid, p_reason text, p_details jsonb) returns void
language sql security definer set search_path = public as $$
  insert into trip_events (trip_id, event, status, rider_id, reason, details, created_by) values (p_trip, p_event, p_status, p_rider, p_reason, p_details, auth.uid())
$$;

-- Riders can only act on runs assigned to them; staff and above on any run in their branch.
create or replace function _can_run_trip(t trips) returns boolean
language sql stable security definer set search_path = public as $$
  select has_branch(t.branch_id) and (my_role() in ('owner','manager','cashier','staff') or (my_role() = 'rider' and t.rider_id = auth.uid()))
$$;

create or replace function _check_rider(p_branch uuid, p_rider uuid) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if p_rider is null then return; end if;
  if not exists (select 1 from profiles p join user_branches ub on ub.user_id = p.id
                 where p.id = p_rider and p.active and p.role in ('rider','staff') and ub.branch_id = p_branch) then
    raise exception 'RIDER_NOT_IN_BRANCH'; end if;
end $$;

create or replace function schedule_trip(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_b branches%rowtype; v_type trip_type := (p->>'type')::trip_type; v_o orders%rowtype; v_cust uuid; v_ap uuid; v_no text;
begin
  select id into v_id from trips where client_id = (p->>'client_id')::uuid;
  if found then return jsonb_build_object('id', v_id, 'duplicate', true); end if;
  perform require_role(array['owner','manager','cashier']::app_role[]);
  select * into v_b from branches where id = (p->>'branch_id')::uuid and active;
  if not found or not has_branch(v_b.id) then raise exception 'BRANCH_NOT_ALLOWED'; end if;
  if coalesce(btrim(p->>'address'), '') = '' then raise exception 'ADDRESS_REQUIRED'; end if;
  perform _check_rider(v_b.id, (p->>'rider_id')::uuid);
  if v_type = 'delivery' then
    select * into v_o from orders where id = (p->>'order_id')::uuid and branch_id = v_b.id for update;
    if not found then raise exception 'ORDER_NOT_FOUND'; end if;
    if exists (select 1 from order_cancellations where order_id = v_o.id) then raise exception 'ORDER_CANCELLED'; end if;
    if exists (select 1 from order_releases where order_id = v_o.id) then raise exception 'ORDER_RELEASED'; end if;
    if v_o.customer_id is null then raise exception 'CUSTOMER_REQUIRED'; end if;
    v_cust := v_o.customer_id;
    if coalesce((p->>'allow_balance')::boolean, false) and order_balance(v_o.id) > 0.004 then
      v_ap := check_approver(v_b.id, (p->>'approver_id')::uuid, p->>'approver_pin'); end if;
  else
    v_cust := (p->>'customer_id')::uuid;
    if v_cust is null or not exists (select 1 from customers where id = v_cust) then raise exception 'CUSTOMER_REQUIRED'; end if;
  end if;
  v_no := next_doc_no(case when v_type = 'pickup' then 'PU-' else 'DL-' end || v_b.code, coalesce((p->>'scheduled_date')::date, biz_today()));
  begin
    insert into trips (client_id, trip_no, type, branch_id, customer_id, order_id, address, landmark, phone, scheduled_date, time_window, rider_id, notes, allow_balance, approved_by, created_by)
    values ((p->>'client_id')::uuid, v_no, v_type, v_b.id, v_cust, case when v_type = 'delivery' then v_o.id end, btrim(p->>'address'), p->>'landmark', p->>'phone',
            coalesce((p->>'scheduled_date')::date, biz_today()), coalesce(p->>'time_window', 'Anytime'), (p->>'rider_id')::uuid, p->>'notes', v_ap is not null, v_ap, auth.uid())
    returning id into v_id;
  exception when unique_violation then raise exception 'DELIVERY_ALREADY_SCHEDULED';
  end;
  perform _trip_event(v_id, 'scheduled', 'scheduled', (p->>'rider_id')::uuid, null, null);
  return jsonb_build_object('id', v_id, 'trip_no', v_no);
end $$;

create or replace function assign_trip(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_t trips%rowtype;
begin
  perform require_role(array['owner','manager','cashier']::app_role[]);
  select * into v_t from trips where id = (p->>'trip_id')::uuid for update;
  if not found or not has_branch(v_t.branch_id) then raise exception 'TRIP_NOT_FOUND'; end if;
  if v_t.status in ('done','cancelled') then raise exception 'TRIP_CLOSED'; end if;
  perform _check_rider(v_t.branch_id, (p->>'rider_id')::uuid);
  update trips set rider_id = (p->>'rider_id')::uuid where id = v_t.id;
  perform _trip_event(v_t.id, 'assigned', null, (p->>'rider_id')::uuid, null, null);
end $$;

create or replace function reschedule_trip(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_t trips%rowtype;
begin
  perform require_role(array['owner','manager','cashier']::app_role[]);
  select * into v_t from trips where id = (p->>'trip_id')::uuid for update;
  if not found or not has_branch(v_t.branch_id) then raise exception 'TRIP_NOT_FOUND'; end if;
  if v_t.status not in ('scheduled','failed') then raise exception 'TRIP_NOT_RESCHEDULABLE'; end if;
  if coalesce(p->>'reason', '') = '' then raise exception 'REASON_REQUIRED'; end if;
  perform _check_rider(v_t.branch_id, coalesce((p->>'rider_id')::uuid, v_t.rider_id));
  begin
    update trips set scheduled_date = (p->>'scheduled_date')::date, time_window = coalesce(p->>'time_window', time_window),
                     rider_id = coalesce((p->>'rider_id')::uuid, rider_id), status = 'scheduled', status_reason = p->>'reason' where id = v_t.id;
  exception when unique_violation then raise exception 'DELIVERY_ALREADY_SCHEDULED';
  end;
  perform _trip_event(v_t.id, 'rescheduled', 'scheduled', null, p->>'reason', jsonb_build_object('date', p->>'scheduled_date', 'window', p->>'time_window'));
end $$;

create or replace function start_trip(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_t trips%rowtype;
begin
  perform require_role(array['owner','manager','cashier','staff','rider']::app_role[]);
  select * into v_t from trips where id = (p->>'trip_id')::uuid for update;
  if not found or not _can_run_trip(v_t) then raise exception 'TRIP_NOT_FOUND'; end if;
  if v_t.status = 'enroute' then return; end if;
  if v_t.status <> 'scheduled' then raise exception 'TRIP_NOT_SCHEDULED'; end if;
  if v_t.type = 'delivery' and (select status from v_order_summary where id = v_t.order_id) <> 'Ready' then raise exception 'LAUNDRY_NOT_READY'; end if;
  update trips set status = 'enroute', started_at = now(), rider_id = coalesce(rider_id, case when my_role() in ('rider','staff') then auth.uid() end) where id = v_t.id;
  perform _trip_event(v_t.id, 'started', 'enroute', auth.uid(), null, null);
end $$;

create or replace function complete_pickup(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_t trips%rowtype; v_bags int := (p->>'bags')::int;
begin
  perform require_role(array['owner','manager','cashier','staff','rider']::app_role[]);
  select * into v_t from trips where id = (p->>'trip_id')::uuid for update;
  if not found or v_t.type <> 'pickup' or not _can_run_trip(v_t) then raise exception 'TRIP_NOT_FOUND'; end if;
  if v_t.status = 'done' then return; end if;
  if v_t.status <> 'enroute' then raise exception 'TRIP_NOT_STARTED'; end if;
  if v_bags is null or v_bags <= 0 then raise exception 'BAGS_REQUIRED'; end if;
  update trips set status = 'done', completed_at = now(),
    details = details || jsonb_build_object('bags', v_bags, 'est_kg', (p->>'est_kg')::numeric, 'note', p->>'note') where id = v_t.id;
  perform _trip_event(v_t.id, 'picked_up', 'done', auth.uid(), null, jsonb_build_object('bags', v_bags, 'est_kg', p->>'est_kg'));
end $$;

-- Delivery handover: optional collection + release, atomically.
create or replace function complete_delivery(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_t trips%rowtype; v_o orders%rowtype; v_s shifts%rowtype; v_m payment_methods%rowtype; v_bal numeric; v_left numeric;
        v_amt numeric := round(coalesce((p->>'amount')::numeric, 0), 2); v_ref text := nullif(btrim(coalesce(p->>'reference', '')), ''); v_pid uuid;
begin
  perform require_role(array['owner','manager','cashier','staff','rider']::app_role[]);
  select * into v_t from trips where id = (p->>'trip_id')::uuid for update;
  if not found or v_t.type <> 'delivery' or not _can_run_trip(v_t) then raise exception 'TRIP_NOT_FOUND'; end if;
  if v_t.status = 'done' then return jsonb_build_object('id', v_t.id, 'duplicate', true); end if;
  if v_t.status <> 'enroute' then raise exception 'TRIP_NOT_STARTED'; end if;
  select * into v_o from orders where id = v_t.order_id for update;
  if exists (select 1 from order_cancellations where order_id = v_o.id) then raise exception 'ORDER_CANCELLED'; end if;
  v_bal := greatest(order_balance(v_o.id), 0);
  if v_amt < 0 or v_amt > v_bal + 0.004 then raise exception 'AMOUNT_EXCEEDS_BALANCE'; end if;
  if v_amt > 0 then
    select * into v_m from payment_methods where id = (p->>'method_id')::uuid and active;
    if not found then raise exception 'METHOD_NOT_FOUND'; end if;
    if v_m.needs_ref and v_ref is null then raise exception 'REFERENCE_REQUIRED'; end if;
    select * into v_s from shifts where id = (p->>'shift_id')::uuid and closed_at is null and staff_id = auth.uid();
    if not found then raise exception 'OPEN_SHIFT_REQUIRED'; end if;
    begin
      insert into payments (client_id, order_id, branch_id, shift_id, received_by, business_date, amount, method_id, reference, trip_id)
      values (coalesce((p->>'payment_client_id')::uuid, gen_random_uuid()), v_o.id, v_s.branch_id, v_s.id, auth.uid(), biz_today(), v_amt, v_m.id, v_ref, v_t.id)
      returning id into v_pid;
    exception when unique_violation then raise exception 'REFERENCE_ALREADY_USED';
    end;
  end if;
  v_left := v_bal - v_amt;
  if v_left > 0.004 and not v_t.allow_balance then raise exception 'FULL_PAYMENT_REQUIRED'; end if;
  update trips set status = 'done', completed_at = now(),
    details = details || jsonb_build_object('collected', v_amt, 'received_by', p->>'received_by') where id = v_t.id;
  perform _trip_event(v_t.id, 'delivered', 'done', auth.uid(), null, jsonb_build_object('collected', v_amt));
  if not exists (select 1 from order_releases where order_id = v_o.id) then
    insert into order_releases (order_id, business_date, mode, rider, reason, approved_by, balance_at_release, trip_id, created_by)
    values (v_o.id, biz_today(), 'delivery', (select full_name from profiles where id = auth.uid()),
            case when v_left > 0.004 then 'Delivery with balance approved when scheduled' end,
            case when v_left > 0.004 then v_t.approved_by end, greatest(v_left, 0), v_t.id, auth.uid());
  end if;
  return jsonb_build_object('id', v_t.id, 'payment_id', v_pid, 'balance', greatest(v_left, 0));
end $$;

create or replace function fail_trip(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_t trips%rowtype;
begin
  perform require_role(array['owner','manager','cashier','staff','rider']::app_role[]);
  select * into v_t from trips where id = (p->>'trip_id')::uuid for update;
  if not found or not _can_run_trip(v_t) then raise exception 'TRIP_NOT_FOUND'; end if;
  if v_t.status not in ('scheduled','enroute') then raise exception 'TRIP_CLOSED'; end if;
  if coalesce(p->>'reason', '') = '' then raise exception 'REASON_REQUIRED'; end if;
  update trips set status = 'failed', status_reason = p->>'reason' where id = v_t.id;
  perform _trip_event(v_t.id, 'failed', 'failed', auth.uid(), p->>'reason', null);
end $$;

create or replace function cancel_trip(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_t trips%rowtype;
begin
  perform require_role(array['owner','manager','cashier']::app_role[]);
  select * into v_t from trips where id = (p->>'trip_id')::uuid for update;
  if not found or not has_branch(v_t.branch_id) then raise exception 'TRIP_NOT_FOUND'; end if;
  if v_t.status not in ('scheduled','failed') then raise exception 'TRIP_CLOSED'; end if;
  if coalesce(p->>'reason', '') = '' then raise exception 'REASON_REQUIRED'; end if;
  update trips set status = 'cancelled', status_reason = p->>'reason' where id = v_t.id;
  perform _trip_event(v_t.id, 'cancelled', 'cancelled', null, p->>'reason', null);
end $$;

-- Board for the shop and the rider's "My runs" (riders only ever get their own runs).
create or replace function trip_board(p_branch uuid, p_date date)
returns table (trip_id uuid, trip_no text, type trip_type, status trip_status, status_reason text, scheduled_date date, time_window text,
               rider_id uuid, rider_name text, customer_name text, phone text, address text, landmark text, notes text,
               order_id uuid, order_no text, order_status text, balance numeric, allow_balance boolean, details jsonb, late boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  perform require_role(array['owner','manager','cashier','staff','rider']::app_role[]);
  if not has_branch(p_branch) then raise exception 'BRANCH_NOT_ALLOWED'; end if;
  return query
  select t.id, t.trip_no, t.type, t.status, t.status_reason, t.scheduled_date, t.time_window, t.rider_id, rp.full_name, c.name,
         coalesce(t.phone, c.phone), t.address, t.landmark, t.notes, t.order_id, o.order_no, o.status,
         greatest(coalesce(o.balance, 0), 0), t.allow_balance, t.details,
         (t.status in ('scheduled','enroute') and t.scheduled_date < biz_today())
  from trips t
  join customers c on c.id = t.customer_id
  left join profiles rp on rp.id = t.rider_id
  left join v_order_summary o on o.id = t.order_id
  where t.branch_id = p_branch
    and (t.scheduled_date = p_date or (p_date = biz_today() and t.scheduled_date < p_date and t.status in ('scheduled','enroute')))
    and (my_role() <> 'rider' or t.rider_id = auth.uid())
  order by case t.status when 'enroute' then 0 when 'scheduled' then 1 when 'failed' then 2 when 'done' then 3 else 4 end, t.scheduled_date, t.time_window;
end $$;

-- =====================================================================
-- READ MODELS (views run with the caller's permissions)
-- =====================================================================
create view v_job_status with (security_invoker = true) as
select j.id as job_id, j.job_no, j.order_id, j.kind, o.branch_id, j.planned_loads, j.kg, j.services_text, j.instructions,
  coalesce(ls.washes, 0) as washes_done, coalesce(ls.dries, 0) as dries_done,
  case
    when c.order_id is not null then 'Cancelled'
    when r.order_id is not null then 'Released'
    when coalesce(h.on_hold, false) then 'On hold'
    when j.stage = 'ready' then 'Ready'
    when j.kind = 'manual' then case when j.stage = 'processing' then 'Processing' else 'New' end
    when coalesce(ls.total, 0) = 0 then 'New'
    when ls.running_dry > 0 then 'Drying'
    when ls.running_wash > 0 then 'Washing'
    when ls.dries > 0 then 'Folding'
    else 'Processing'
  end as status
from job_orders j
join orders o on o.id = j.order_id
left join order_cancellations c on c.order_id = o.id
left join order_releases r on r.order_id = o.id
left join lateral (select on_hold from order_holds h where h.order_id = o.id order by h.id desc limit 1) h on true
left join lateral (
  select count(*) total,
         count(*) filter (where finished_at is null and type = 'dry')  running_dry,
         count(*) filter (where finished_at is null and type = 'wash') running_wash,
         count(*) filter (where type = 'wash') washes,
         count(*) filter (where type = 'dry' and finished_at is not null) dries
  from loads l where l.job_id = j.id) ls on true;

create view v_order_summary with (security_invoker = true) as
select o.*,
  coalesce(adj.s, 0) as adjustments,
  case when c.order_id is not null then 0 else o.total + coalesce(adj.s, 0) end as net_total,
  coalesce(pay.s, 0) - coalesce(ref.s, 0) as paid,
  (case when c.order_id is not null then 0 else o.total + coalesce(adj.s, 0) end) - (coalesce(pay.s, 0) - coalesce(ref.s, 0)) as balance,
  c.business_date as cancelled_on,
  (c.order_id is not null and c.business_date = o.order_date) as is_void,
  r.created_at as released_at,
  case when c.order_id is not null then 'Cancelled'
       when r.order_id is not null then 'Released'
       when coalesce(h.on_hold, false) then 'On hold'
       else coalesce(js.status, 'Ready') end as status
from orders o
left join lateral (select sum(amount) s from order_adjustments where order_id = o.id) adj on true
left join lateral (select sum(amount) s from payments where order_id = o.id) pay on true
left join lateral (select sum(amount) s from refunds where order_id = o.id) ref on true
left join order_cancellations c on c.order_id = o.id
left join order_releases r on r.order_id = o.id
left join lateral (select on_hold from order_holds h where h.order_id = o.id order by h.id desc limit 1) h on true
left join lateral (
  select v.status from v_job_status v where v.order_id = o.id
  order by case v.status when 'New' then 0 when 'On hold' then 0 when 'Processing' then 1 when 'Washing' then 1 when 'Drying' then 1 when 'Folding' then 2 else 3 end
  limit 1) js on true;

create view v_receivables with (security_invoker = true) as
select v.id as order_id, v.order_no, v.order_date, v.due_date, v.branch_id, v.customer_id, cu.name as customer_name, cu.phone,
       v.net_total, v.paid, v.balance, greatest(0, biz_today() - v.due_date) as days_overdue,
       case when biz_today() > v.due_date then 'overdue' when v.paid > 0 then 'partially_paid' else 'unpaid' end as ar_status,
       v.released_at is not null as released
from v_order_summary v left join customers cu on cu.id = v.customer_id
where v.cancelled_on is null and v.balance > 0.004;

create view v_stock_on_hand with (security_invoker = true) as
select m.branch_id, m.item_id, sum(m.qty) as on_hand from stock_movements m group by m.branch_id, m.item_id;

-- Periodic weighted-average cost from all goods received (falls back to item default cost).
create view v_item_cost with (security_invoker = true) as
select i.id as item_id, coalesce(sum(g.qty * g.unit_cost) / nullif(sum(g.qty), 0), i.default_cost) as avg_cost
from items i left join gr_lines g on g.item_id = i.id group by i.id, i.default_cost;

create view v_customer_stats with (security_invoker = true) as
select cu.id as customer_id, count(o.id) filter (where o.cancelled_on is null) as visits,
       coalesce(sum(o.paid) filter (where o.cancelled_on is null), 0) as total_paid,
       coalesce(sum(greatest(o.balance, 0)) filter (where o.cancelled_on is null), 0) as balance,
       floor(coalesce(sum(o.paid) filter (where o.cancelled_on is null), 0) / (select peso_per_point from settings)) as points
from customers cu left join v_order_summary o on o.customer_id = cu.id group by cu.id;

-- =====================================================================
-- REPORT FUNCTIONS (the same formulas the prototype uses)
-- =====================================================================
create or replace function _sales_daily(p_from date, p_to date, p_branches uuid[])
returns table (day date, branch_id uuid, net_sales numeric, received numeric, orders bigint)
language sql stable security definer set search_path = public as $$
  with b as (select unnest(p_branches) id),
  days as (select generate_series(p_from, p_to, interval '1 day')::date d),
  o as (select o.*, c.business_date cdate, (c.order_id is not null and c.business_date = o.order_date) is_void
        from orders o left join order_cancellations c on c.order_id = o.id where o.branch_id in (select id from b)),
  ev as (
    select order_date d, branch_id, subtotal + charges - discount net, 0::numeric recv, 1 n from o where not is_void
    union all
    select cdate, branch_id, -(total + coalesce((select sum(a.amount) from order_adjustments a where a.order_id = o.id and a.business_date <= o.cdate), 0)), 0, 0
      from o where cdate is not null and not is_void
    union all
    select a.business_date, o.branch_id, a.amount, 0, 0 from order_adjustments a join o on o.id = a.order_id where not o.is_void
    union all
    select p.business_date, p.branch_id, 0, p.amount, 0 from payments p where p.branch_id in (select id from b)
    union all
    select r.business_date, r.branch_id, 0, -r.amount, 0 from refunds r where r.branch_id in (select id from b))
  select days.d, b.id, round(coalesce(sum(ev.net), 0), 2), round(coalesce(sum(ev.recv), 0), 2), coalesce(sum(ev.n), 0)::bigint
  from days cross join b left join ev on ev.d = days.d and ev.branch_id = b.id
  group by days.d, b.id order by 1, 2
$$;

create or replace function sales_daily(p_from date, p_to date, p_branch uuid default null)
returns table (day date, branch_id uuid, net_sales numeric, received numeric, orders bigint)
language plpgsql stable security definer set search_path = public as $$
begin
  perform require_role(array['owner','manager']::app_role[]);
  return query select * from _sales_daily(p_from, p_to,
    array(select id from branches where (p_branch is null or id = p_branch) and has_branch(id)));
end $$;

-- Investors: sales totals only, all branches, no customer or cash detail.
create or replace function investor_sales(p_from date, p_to date)
returns table (day date, branch_id uuid, branch_name text, net_sales numeric, orders bigint)
language plpgsql stable security definer set search_path = public as $$
begin
  perform require_role(array['owner','manager','investor']::app_role[]);
  return query select s.day, s.branch_id, b.name, s.net_sales, s.orders
  from _sales_daily(p_from, p_to, array(select id from branches where active)) s join branches b on b.id = s.branch_id;
end $$;

create or replace function sales_summary(p_from date, p_to date, p_branch uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_b uuid[]; v jsonb;
begin
  perform require_role(array['owner','manager']::app_role[]);
  v_b := array(select id from branches where (p_branch is null or id = p_branch) and has_branch(id));
  with o as (
    select o.*, c.business_date cdate, (c.order_id is not null and c.business_date = o.order_date) is_void
    from orders o left join order_cancellations c on c.order_id = o.id where o.branch_id = any(v_b)),
  so as (select count(*) filter (where not is_void) n, coalesce(sum(subtotal + charges) filter (where not is_void), 0) gross,
                coalesce(sum(discount) filter (where not is_void), 0) disc, coalesce(sum(total) filter (where is_void), 0) voids,
                count(*) filter (where is_void) void_n
         from o where order_date between p_from and p_to),
  sc as (select coalesce(sum(total + coalesce((select sum(a.amount) from order_adjustments a where a.order_id = o.id and a.business_date <= o.cdate), 0)), 0) amt, count(*) n
         from o where cdate is not null and not is_void and cdate between p_from and p_to),
  sa as (select coalesce(sum(a.amount), 0) amt from order_adjustments a join o on o.id = a.order_id where not o.is_void and a.business_date between p_from and p_to),
  cr as (select coalesce(sum(greatest(0, total - coalesce((select sum(p.amount) from payments p where p.order_id = o.id and p.business_date = o.order_date), 0))), 0) amt
         from o where not is_void and order_date between p_from and p_to),
  pay as (select m.name, p.amount, (p.business_date = oo.order_date) at_sale
          from payments p join orders oo on oo.id = p.order_id join payment_methods m on m.id = p.method_id
          where p.branch_id = any(v_b) and p.business_date between p_from and p_to),
  ref as (select m.name, r.amount from refunds r join payment_methods m on m.id = r.method_id
          where r.branch_id = any(v_b) and r.business_date between p_from and p_to)
  select jsonb_build_object(
    'orders', so.n, 'gross_sales', so.gross, 'discounts', so.disc,
    'voids', so.voids, 'void_count', so.void_n, 'cancellations', sc.amt, 'cancel_count', sc.n, 'adjustments', sa.amt,
    'net_sales', so.gross - so.disc - sc.amt + sa.amt,
    'credit_sales', cr.amt,
    'paid_at_sale', (select coalesce(sum(amount), 0) from pay where at_sale),
    'collections',  (select coalesce(sum(amount), 0) from pay where not at_sale),
    'refunds',      (select coalesce(sum(amount), 0) from ref),
    'money_received', (select coalesce(sum(amount), 0) from pay) - (select coalesce(sum(amount), 0) from ref),
    'paid_at_sale_by_method', (select coalesce(jsonb_object_agg(name, s), '{}') from (select name, sum(amount) s from pay where at_sale group by name) x),
    'collections_by_method',  (select coalesce(jsonb_object_agg(name, s), '{}') from (select name, sum(amount) s from pay where not at_sale group by name) x),
    'refunds_by_method',      (select coalesce(jsonb_object_agg(name, s), '{}') from (select name, sum(amount) s from ref group by name) x),
    'outstanding_now', (select coalesce(sum(greatest(order_balance(o.id), 0)), 0) from o where cdate is null and order_date <= p_to)
  ) into v from so, sc, sa, cr;
  return v;
end $$;

-- =====================================================================
-- ROW LEVEL SECURITY
-- =====================================================================
do $$
declare t text;
begin
  foreach t in array array['branches','profiles','user_branches','settings','devices','doc_counters','payment_methods','suppliers','items','services',
    'service_recipes','machines','customers','shifts','shift_counts','orders','order_lines','job_orders','job_lines','order_adjustments',
    'order_cancellations','order_releases','order_holds','payments','refunds','loads','stock_movements','expenses','purchase_orders','po_lines',
    'goods_receipts','gr_lines','supplier_payments','stock_transfers','audit_log','trips','trip_events'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from anon', t);
  end loop;
  -- transactions: never written directly by the app
  foreach t in array array['shifts','shift_counts','orders','order_lines','job_orders','job_lines','order_adjustments','order_cancellations',
    'order_releases','order_holds','payments','refunds','loads','stock_movements','expenses','purchase_orders','po_lines','goods_receipts',
    'gr_lines','supplier_payments','stock_transfers','audit_log','doc_counters','devices','profiles','user_branches','trips','trip_events'] loop
    execute format('revoke insert, update, delete, truncate on %I from authenticated', t);
  end loop;
  -- branch-scoped reads
  foreach t in array array['orders','payments','refunds','loads','shifts','expenses','purchase_orders','stock_movements'] loop
    execute format('create policy %I on %I for select to authenticated using (is_staff() and has_branch(branch_id))', t||'_read', t);
  end loop;
  -- child tables read through their order
  foreach t in array array['order_lines','job_orders','order_adjustments','order_cancellations','order_releases','order_holds'] loop
    execute format('create policy %I on %I for select to authenticated using (is_staff() and exists (select 1 from orders o where o.id = %I.order_id and has_branch(o.branch_id)))', t||'_read', t, t);
  end loop;
end $$;

create policy job_lines_read on job_lines for select to authenticated
  using (is_staff() and exists (select 1 from job_orders j join orders o on o.id = j.order_id where j.id = job_lines.job_id and has_branch(o.branch_id)));
create policy shift_counts_read on shift_counts for select to authenticated
  using (is_staff() and exists (select 1 from shifts s where s.id = shift_counts.shift_id and has_branch(s.branch_id)));
create policy po_lines_read on po_lines for select to authenticated
  using (is_staff() and exists (select 1 from purchase_orders po where po.id = po_lines.po_id and has_branch(po.branch_id)));
create policy gr_read on goods_receipts for select to authenticated
  using (is_staff() and exists (select 1 from purchase_orders po where po.id = goods_receipts.po_id and has_branch(po.branch_id)));
create policy gr_lines_read on gr_lines for select to authenticated
  using (is_staff() and exists (select 1 from goods_receipts g join purchase_orders po on po.id = g.po_id where g.id = gr_lines.gr_id and has_branch(po.branch_id)));
create policy supplier_payments_read on supplier_payments for select to authenticated
  using (my_role() in ('owner','manager') and exists (select 1 from purchase_orders po where po.id = supplier_payments.po_id and has_branch(po.branch_id)));
create policy transfers_read on stock_transfers for select to authenticated
  using (is_staff() and (has_branch(from_branch) or has_branch(to_branch)));
create policy trips_read on trips for select to authenticated
  using (has_branch(branch_id) and (is_staff() or (my_role() = 'rider' and rider_id = auth.uid())));
create policy trip_events_read on trip_events for select to authenticated
  using (exists (select 1 from trips t where t.id = trip_events.trip_id and has_branch(t.branch_id) and (is_staff() or (my_role() = 'rider' and t.rider_id = auth.uid()))));
-- riders see their own shifts and the payments they received
create policy shifts_read_own on shifts for select to authenticated using (staff_id = auth.uid());
create policy payments_read_own on payments for select to authenticated using (received_by = auth.uid());
create policy shift_counts_read_own on shift_counts for select to authenticated
  using (exists (select 1 from shifts s where s.id = shift_counts.shift_id and s.staff_id = auth.uid()));
create policy audit_read on audit_log for select to authenticated using (my_role() in ('owner','manager'));

-- profiles / branch membership
create policy profiles_read on profiles for select to authenticated using (id = auth.uid() or my_role() in ('owner','manager') or (is_staff() and active));
create policy user_branches_read on user_branches for select to authenticated using (user_id = auth.uid() or my_role() in ('owner','manager'));
create policy devices_read on devices for select to authenticated using (is_staff());

-- master data: everyone signed in reads; owner writes (manager also items/suppliers)
create policy branches_read on branches for select to authenticated using (my_role() is not null);
create policy branches_write on branches for all to authenticated using (my_role() = 'owner') with check (my_role() = 'owner');
create policy settings_read on settings for select to authenticated using (my_role() is not null);
create policy settings_write on settings for update to authenticated using (my_role() = 'owner') with check (my_role() = 'owner');
create policy methods_read on payment_methods for select to authenticated using (is_member());
create policy methods_write on payment_methods for all to authenticated using (my_role() = 'owner') with check (my_role() = 'owner');
create policy services_read on services for select to authenticated using (is_staff());
create policy services_write on services for all to authenticated using (my_role() = 'owner') with check (my_role() = 'owner');
create policy recipes_read on service_recipes for select to authenticated using (is_staff());
create policy recipes_write on service_recipes for all to authenticated using (my_role() = 'owner') with check (my_role() = 'owner');
create policy machines_read on machines for select to authenticated using (is_staff());
create policy machines_write on machines for all to authenticated using (my_role() = 'owner') with check (my_role() = 'owner');
create policy items_read on items for select to authenticated using (is_staff());
create policy items_write on items for all to authenticated using (my_role() in ('owner','manager')) with check (my_role() in ('owner','manager'));
create policy suppliers_read on suppliers for select to authenticated using (is_staff());
create policy suppliers_write on suppliers for all to authenticated using (my_role() in ('owner','manager')) with check (my_role() in ('owner','manager'));
-- customers are shared by both branches
create policy customers_read on customers for select to authenticated using (is_staff());
create policy customers_insert on customers for insert to authenticated with check (my_role() in ('owner','manager','cashier'));
create policy customers_update on customers for update to authenticated using (my_role() in ('owner','manager','cashier')) with check (my_role() in ('owner','manager','cashier'));
-- recipes are replaced when a service is edited, so deletes are allowed there only
drop trigger if exists service_recipes_no_delete on service_recipes;

-- =====================================================================
-- FUNCTION PERMISSIONS
-- =====================================================================
revoke execute on all functions in schema public from public, anon;
grant execute on function
  create_order(jsonb), record_payment(jsonb), adjust_order(jsonb), cancel_order(jsonb), release_order(jsonb), set_hold(jsonb), set_invoice_ref(jsonb),
  start_load(jsonb), finish_load(jsonb), set_job_stage(jsonb), open_shift(jsonb), close_shift(jsonb), shift_expected(uuid),
  adjust_stock(jsonb), transfer_stock(jsonb), create_po(jsonb), receive_goods(jsonb), pay_supplier(jsonb), cancel_po(jsonb),
  record_expense(jsonb), void_expense(jsonb),
  schedule_trip(jsonb), assign_trip(jsonb), reschedule_trip(jsonb), start_trip(jsonb), complete_pickup(jsonb), complete_delivery(jsonb),
  fail_trip(jsonb), cancel_trip(jsonb), trip_board(uuid, date), is_member(), sales_daily(date, date, uuid), sales_summary(date, date, uuid), investor_sales(date, date),
  set_my_pin(text), set_user_pin(uuid, text), register_device(uuid, text), order_balance(uuid), biz_today(),
  my_role(), is_staff(), has_branch(uuid)
to authenticated;
-- internal only: _sales_daily, check_approver, next_doc_no, require_role, bootstrap_owner, order_net, order_paid

-- =====================================================================
-- SEED (sample data — edit prices and recipes in the app afterwards)
-- =====================================================================
insert into settings (id) values (1);
insert into branches (code, name, address) values
  ('SR', 'Sta. Rosa', 'Ilang-Ilang St., Ambrocia Subdivision, Ibaba, Sta. Rosa, Laguna'),
  ('BN', 'Biñan', 'Ilaya St., Zone 5, Malaban, Biñan, Laguna');
insert into payment_methods (name, kind, needs_ref, sort) values
  ('Cash', 'cash', false, 1), ('GCash QRPH', 'qr', true, 2), ('Maya QRPH', 'qr', true, 3), ('PayMongo QRPH', 'qr', true, 4), ('Card', 'card', true, 5);
insert into suppliers (name) values ('Sample supplier (edit me)');
insert into items (sku, name, category, unit, min_level, reorder_level, default_cost, supplier_id)
select v.*, (select id from suppliers limit 1) from (values
  ('DET-01','Laundry detergent','Chemicals','ml',2000,4000,0.15), ('FAB-01','Fabric conditioner','Chemicals','ml',2000,4000,0.12),
  ('BLC-01','Bleach','Chemicals','ml',1000,2000,0.05), ('STN-01','Stain remover','Chemicals','ml',500,1000,0.30),
  ('PKG-01','Packaging plastic','Packaging','pc',50,100,3), ('HGR-01','Hangers','Packaging','pc',30,60,8),
  ('BAG-01','Laundry bag','Retail','pc',10,20,25), ('RET-01','Detergent sachet (retail)','Retail','pc',20,40,12),
  ('RET-02','Fabcon sachet (retail)','Retail','pc',20,40,10)) as v(sku,name,category,unit,min_level,reorder_level,default_cost);
insert into services (name, category, unit, price, min_qty, production, kg_per_load, retail_item_id, sort) values
  ('Wash-Dry-Fold','Full service','kg',30,6,'machine',8,null,1),
  ('Wash & Dry (no fold)','Full service','kg',25,6,'machine',8,null,2),
  ('Comforter / Blanket','Full service','pc',180,0,'machine',0,null,3),
  ('Dry cleaning','Dry cleaning','pc',250,0,'manual',0,null,4),
  ('Ironing / Pressing','Dry cleaning','pc',20,0,'manual',0,null,5),
  ('Self-service wash','Self-service','load',70,0,'none',0,null,6),
  ('Self-service dry','Self-service','load',70,0,'none',0,null,7),
  ('Extra fabcon','Add-on','load',15,0,'none',0,null,8),
  ('Bleach add-on','Add-on','load',15,0,'none',0,null,9),
  ('Detergent sachet','Retail','pc',20,0,'none',0,(select id from items where sku='RET-01'),10),
  ('Fabcon sachet','Retail','pc',15,0,'none',0,(select id from items where sku='RET-02'),11),
  ('Laundry bag','Retail','pc',50,0,'none',0,(select id from items where sku='BAG-01'),12);
insert into service_recipes (service_id, item_id, stage, qty)
select s.id, i.id, v.stage::load_type, v.qty from (values
  ('Wash-Dry-Fold','DET-01','wash',60), ('Wash-Dry-Fold','FAB-01','wash',40), ('Wash-Dry-Fold','PKG-01','dry',1),
  ('Wash & Dry (no fold)','DET-01','wash',60), ('Wash & Dry (no fold)','FAB-01','wash',40),
  ('Comforter / Blanket','DET-01','wash',80), ('Comforter / Blanket','FAB-01','wash',50)) as v(svc,sku,stage,qty)
join services s on s.name = v.svc join items i on i.sku = v.sku;
insert into machines (branch_id, code, type)
select b.id, m.code, m.type::machine_type from branches b cross join (values ('W1','washer'),('W2','washer'),('W3','washer'),('D1','dryer'),('D2','dryer'),('D3','dryer')) m(code,type);
