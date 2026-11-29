-- Business-rule tests used to verify schema.sql (run on a scratch database after schema.sql).
-- In Supabase, skip the stub section; locally it fakes auth.uid() and pgcrypto.
-- ===== local stubs =====
do $$ begin create role anon; exception when others then null; end $$;
do $$ begin create role authenticated; exception when others then null; end $$;
create schema auth; create schema extensions;
create table auth.users(id uuid primary key, email text, raw_app_meta_data jsonb default '{}', raw_user_meta_data jsonb default '{}');
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
-- pgcrypto stand-ins (Supabase has the real ones)
create function extensions.gen_salt(text) returns text language sql as $$ select 'salt' $$;
create function extensions.crypt(p text, s text) returns text language sql as $$ select md5(p) $$;
-- ===== tests =====
\set QUIET on
\pset tuples_only on
\pset format unaligned
create function pg_temp.try(q text) returns text language plpgsql as $$ begin execute q; return 'OK'; exception when others then return 'ERR: '||sqlerrm; end $$;
create function pg_temp.as_user(u uuid) returns void language sql as $$ select set_config('request.jwt.claim.sub', u::text, false) $$;

-- users
insert into auth.users(id,email,raw_app_meta_data) values
 ('00000000-0000-0000-0000-000000000001','owner@x','{}'),
 ('00000000-0000-0000-0000-000000000002','cashier@x','{"role":"cashier","full_name":"Cara","active":true}'),
 ('00000000-0000-0000-0000-000000000003','staff@x','{"role":"staff","full_name":"Sam","active":true}'),
 ('00000000-0000-0000-0000-000000000004','inv@x','{"role":"investor","full_name":"Ivy","active":true}'),
 ('00000000-0000-0000-0000-000000000005','hacker@x','{}');
select bootstrap_owner('owner@x','Ana','123456');
insert into user_branches select '00000000-0000-0000-0000-000000000002', id from branches where code='SR';
insert into user_branches select '00000000-0000-0000-0000-000000000003', id from branches where code='SR';
\echo '--- profiles (hacker must be inactive staff):'
select full_name||' '||role||' active='||active from profiles order by id;

select pg_temp.as_user('00000000-0000-0000-0000-000000000002');
insert into customers(id,name,phone,home_branch_id) values ('c0000000-0000-0000-0000-000000000001','Juan','0917 111 2222',(select id from branches where code='SR'));
\echo '--- duplicate phone blocked:'
select pg_temp.try($$insert into customers(name,phone) values ('Dup','09171112222')$$);

select open_shift(jsonb_build_object('client_id','a0000000-0000-0000-0000-000000000001','branch_id',(select id from branches where code='SR'),'start_cash',1000))->>'id' as shift \gset
\echo '--- order 4,500 (150kg x 30) dated 3 days ago, paid 3,000 cash:'
select create_order(jsonb_build_object('client_id','b0000000-0000-0000-0000-000000000001','branch_id',(select id from branches where code='SR'),
  'customer_id','c0000000-0000-0000-0000-000000000001','business_date',biz_today()-3,
  'lines',jsonb_build_array(jsonb_build_object('service_id',(select id from services where name='Wash-Dry-Fold'),'qty',150)),
  'payment',jsonb_build_object('client_id','d0000000-0000-0000-0000-000000000001','amount',3000,'method_id',(select id from payment_methods where name='Cash'),'shift_id',:'shift')));
select id as oid from orders where client_id='b0000000-0000-0000-0000-000000000001' \gset
\echo '--- same request sent again (offline retry) -> duplicate, no second order:'
select create_order(jsonb_build_object('client_id','b0000000-0000-0000-0000-000000000001'))->>'duplicate', (select count(*) from orders);
\echo '--- job planned loads (150/8 -> 19):'
select planned_loads||' loads, '||kg||'kg' from job_orders where order_id=:'oid';
\echo '--- overpay 2,000 on 1,500 balance:'
select pg_temp.try(format($$select record_payment('{"client_id":"d0000000-0000-0000-0000-000000000002","order_id":"%s","amount":2000,"method_id":"%s","shift_id":"%s"}')$$, :'oid',(select id from payment_methods where name='Cash'),:'shift'));
\echo '--- GCash without reference:'
select pg_temp.try(format($$select record_payment('{"client_id":"d0000000-0000-0000-0000-000000000003","order_id":"%s","amount":500,"method_id":"%s","shift_id":"%s"}')$$, :'oid',(select id from payment_methods where name='GCash QRPH'),:'shift'));
\echo '--- collect 1,500 today via GCash ref ABC123:'
select record_payment(jsonb_build_object('client_id','d0000000-0000-0000-0000-000000000004','order_id',:'oid','amount',1500,'method_id',(select id from payment_methods where name='GCash QRPH'),'reference','ABC123','shift_id',:'shift'));
\echo '--- same request retried -> duplicate (no double collection):'
select record_payment(jsonb_build_object('client_id','d0000000-0000-0000-0000-000000000004'))->>'duplicate', (select count(*) from payments);
\echo '--- sales 3 days ago vs today (the core rule):'
select pg_temp.as_user('00000000-0000-0000-0000-000000000001');
select 'day-3: net='||(s->>'net_sales')||' paid_at_sale='||(s->>'paid_at_sale')||' credit='||(s->>'credit_sales')||' collections='||(s->>'collections') from sales_summary(biz_today()-3,biz_today()-3) s;
select 'today: net='||(s->>'net_sales')||' paid_at_sale='||(s->>'paid_at_sale')||' collections='||(s->>'collections')||' received='||(s->>'money_received') from sales_summary(biz_today(),biz_today()) s;
select 'v_order_summary: net='||net_total||' paid='||paid||' balance='||balance||' status='||status from v_order_summary where id=:'oid';

\echo '--- production: staff loads W1 (wash 8kg):'
select pg_temp.as_user('00000000-0000-0000-0000-000000000003');
select id as jid from job_orders where order_id=:'oid' \gset
select start_load(jsonb_build_object('client_id','e0000000-0000-0000-0000-000000000001','job_id',:'jid','machine_id',(select m.id from machines m join branches b on b.id=m.branch_id where b.code='SR' and m.code='W1'),'qty',8));
\echo '--- second load into busy W1:'
select pg_temp.try(format($$select start_load('{"client_id":"e0000000-0000-0000-0000-000000000002","job_id":"%s","machine_id":"%s","qty":8}')$$,:'jid',(select m.id from machines m join branches b on b.id=m.branch_id where b.code='SR' and m.code='W1')));
\echo '--- supplies used (detergent 60, fabcon 40):'
select i.name||' '||m.qty from stock_movements m join items i on i.id=m.item_id where m.type='used_in_load' order by 1;
select 'job status: '||status from v_job_status where job_id=:'jid';

\echo '--- immutability: delete/edit a payment:'
select pg_temp.try('delete from payments');
select pg_temp.try('update payments set amount=1');
select pg_temp.try('update orders set total=1');

\echo '--- cashier tries to cancel without approval, then with wrong & right manager PIN:'
select pg_temp.as_user('00000000-0000-0000-0000-000000000002');
select pg_temp.try(format($$select cancel_order('{"order_id":"%s","reason":"test"}')$$,:'oid'));
select pg_temp.try(format($$select cancel_order('{"order_id":"%s","reason":"test","approver_id":"00000000-0000-0000-0000-000000000001","approver_pin":"000000"}')$$,:'oid'));
select cancel_order(jsonb_build_object('order_id',:'oid','reason','customer changed mind','approver_id','00000000-0000-0000-0000-000000000001','approver_pin','123456','shift_id',:'shift','refund_method_id',(select id from payment_methods where name='Cash')));
select 'after cancel: balance='||order_balance(:'oid')||' refunds='||(select sum(amount) from refunds);
select pg_temp.as_user('00000000-0000-0000-0000-000000000001');
select 'today after cancel: net='||(s->>'net_sales')||' cancellations='||(s->>'cancellations')||' refunds='||(s->>'refunds') from sales_summary(biz_today(),biz_today()) s;
select 'day-3 unchanged: net='||(s->>'net_sales') from sales_summary(biz_today()-3,biz_today()-3) s;

\echo '--- shift close (counted cash 1000 vs expected):'
select pg_temp.as_user('00000000-0000-0000-0000-000000000002');
select method_name||': expected '||expected from shift_expected(:'shift') where expected<>0;
select close_shift(jsonb_build_object('shift_id',:'shift','counts',jsonb_build_object((select id from payment_methods where name='Cash'),900,(select id from payment_methods where name='GCash QRPH'),1500)));
select m.name||' variance '||variance from shift_counts sc join payment_methods m on m.id=sc.method_id where variance<>0;

\echo '--- PO: stock only rises on goods receipt:'
select pg_temp.as_user('00000000-0000-0000-0000-000000000001');
select create_po(jsonb_build_object('client_id','f0000000-0000-0000-0000-000000000001','branch_id',(select id from branches where code='SR'),'supplier_id',(select id from suppliers limit 1),'lines',jsonb_build_array(jsonb_build_object('item_id',(select id from items where sku='DET-01'),'qty',5000,'unit_cost',0.14))))->>'id' as po \gset
select 'detergent after PO: '||coalesce((select on_hand from v_stock_on_hand s join branches b on b.id=s.branch_id where b.code='SR' and item_id=(select id from items where sku='DET-01')),0);
select receive_goods(jsonb_build_object('client_id','f0000000-0000-0000-0000-000000000002','po_id',:'po','lines',jsonb_build_array(jsonb_build_object('po_line_id',(select id from po_lines where po_id=:'po'),'qty',3000)))) ->> 'gr_no';
select 'detergent after receiving 3000: '||(select on_hand from v_stock_on_hand s join branches b on b.id=s.branch_id where b.code='SR' and item_id=(select id from items where sku='DET-01'));
select 'over-receipt: '||pg_temp.try(format($$select receive_goods('{"client_id":"f0000000-0000-0000-0000-000000000003","po_id":"%s","lines":[{"po_line_id":"%s","qty":2500}]}')$$,:'po',(select id from po_lines where po_id=:'po')));

\echo '--- RLS as the app (role authenticated):'
grant usage on schema public to authenticated; grant select on all tables in schema public to authenticated;
set role authenticated;
select pg_temp.as_user('00000000-0000-0000-0000-000000000002');
select 'cashier sees orders: '||count(*) from orders;
select 'cashier direct insert payment: '||pg_temp.try($$insert into payments(client_id,order_id,branch_id,shift_id,received_by,business_date,amount,method_id) select gen_random_uuid(),id,branch_id,gen_random_uuid(),cashier_id,order_date,1,(select id from payment_methods limit 1) from orders limit 1$$);
select 'cashier reads sales_summary: '||pg_temp.try('select sales_summary(biz_today(),biz_today())');
select pg_temp.as_user('00000000-0000-0000-0000-000000000004');
select 'investor sees orders: '||count(*)||', customers: '||(select count(*) from customers) from orders;
select 'investor_sales rows: '||count(*)||', net total '||sum(net_sales) from investor_sales(biz_today()-3,biz_today());
select pg_temp.as_user('00000000-0000-0000-0000-000000000005');
select 'inactive signup sees branches: '||count(*)||', can create order: '||pg_temp.try('select create_order(''{}'')') from branches;
reset role;
\echo '--- audit log entries:'
select count(*)||' audit rows; pin hashes leaked: '||(select count(*) from audit_log where new_row ? 'pin_hash') from audit_log;
\echo '=== PICKUP & DELIVERY ==='
insert into auth.users(id,email,raw_app_meta_data) values ('00000000-0000-0000-0000-000000000006','rider@x','{"role":"rider","full_name":"Rico","active":true}'),('00000000-0000-0000-0000-000000000007','rider2@x','{"role":"rider","full_name":"Ben","active":true}');
insert into user_branches select u, id from branches, (values ('00000000-0000-0000-0000-000000000006'::uuid),('00000000-0000-0000-0000-000000000007'::uuid)) v(u) where code='SR';
select pg_temp.as_user('00000000-0000-0000-0000-000000000002');
select open_shift(jsonb_build_object('client_id','a0000000-0000-0000-0000-000000000009','branch_id',(select id from branches where code='SR'),'start_cash',0))->>'id' as shift2 \gset
select create_order(jsonb_build_object('client_id','b0000000-0000-0000-0000-000000000009','branch_id',(select id from branches where code='SR'),'customer_id','c0000000-0000-0000-0000-000000000001','fulfilment','delivery',
  'lines',jsonb_build_array(jsonb_build_object('service_id',(select id from services where name='Wash-Dry-Fold'),'qty',10)),
  'payment',jsonb_build_object('client_id','d0000000-0000-0000-0000-000000000009','amount',100,'method_id',(select id from payment_methods where name='Cash'),'shift_id',:'shift2')))->>'id' as o2 \gset
select schedule_trip(jsonb_build_object('client_id','70000000-0000-0000-0000-000000000001','type','delivery','branch_id',(select id from branches where code='SR'),'order_id',:'o2','address','Blk 1 Lot 2','time_window','2–4 PM','rider_id','00000000-0000-0000-0000-000000000006'))->>'trip_no' as tripno \gset
\echo 'scheduled:' :tripno
select id as t1 from trips where trip_no=:'tripno' \gset
\echo 'second delivery for same order:'
select pg_temp.try(format($$select schedule_trip('{"client_id":"70000000-0000-0000-0000-000000000002","type":"delivery","branch_id":"%s","order_id":"%s","address":"x"}')$$,(select id from branches where code='SR'),:'o2'));
\echo 'schedule a pickup for Ben:'
select pg_temp.try(format($$select schedule_trip('{"client_id":"70000000-0000-0000-0000-000000000003","type":"pickup","branch_id":"%s","customer_id":"c0000000-0000-0000-0000-000000000001","address":"Phase 2","rider_id":"00000000-0000-0000-0000-000000000007"}')$$,(select id from branches where code='SR')));
select id as t2 from trips where client_id='70000000-0000-0000-0000-000000000003' \gset
\echo 'rider board (Rico sees only his run):'
select pg_temp.as_user('00000000-0000-0000-0000-000000000006');
select trip_no||' '||type||' '||status||' balance='||balance||' order='||order_status from trip_board((select id from branches where code='SR'), biz_today());
\echo 'Rico starts before laundry ready:'
select pg_temp.try(format($$select start_trip('{"trip_id":"%s"}')$$,:'t1'));
\echo 'Rico tries to start Ben''s pickup:'
select pg_temp.try(format($$select start_trip('{"trip_id":"%s"}')$$,:'t2'));
select pg_temp.as_user('00000000-0000-0000-0000-000000000003');
select set_job_stage(jsonb_build_object('job_id',(select id from job_orders where order_id=:'o2'),'stage','ready'));
select pg_temp.as_user('00000000-0000-0000-0000-000000000006');
select start_trip(jsonb_build_object('trip_id',:'t1'));
\echo 'deliver collecting 100 of 200 (no balance approval):'
select pg_temp.try(format($$select complete_delivery('{"trip_id":"%s","amount":0}')$$,:'t1'));
\echo 'deliver collecting 200 without a shift:'
select pg_temp.try(format($$select complete_delivery('{"trip_id":"%s","amount":200,"method_id":"%s"}')$$,:'t1',(select id from payment_methods where name='Cash')));
select open_shift(jsonb_build_object('client_id','a0000000-0000-0000-0000-000000000010','branch_id',(select id from branches where code='SR'),'start_cash',0))->>'id' as rshift \gset
select complete_delivery(jsonb_build_object('trip_id',:'t1','amount',200,'method_id',(select id from payment_methods where name='Cash'),'shift_id',:'rshift','received_by','Mrs. Cruz'));
select 'order after delivery: balance='||order_balance(:'o2')||' released='||exists(select 1 from order_releases where order_id=:'o2')||' rider cash expected='||(select expected from shift_expected(:'rshift') where method_name='Cash');
\echo 'rider RLS: own shift visible, orders/customers hidden:'
grant usage on schema public to authenticated; grant select on all tables in schema public to authenticated;
set role authenticated;
select 'rider sees shifts='||(select count(*) from shifts)||' payments='||(select count(*) from payments)||' orders='||(select count(*) from orders)||' customers='||(select count(*) from customers)||' trips='||(select count(*) from trips);
reset role;
\echo 'pickup -> picked up -> order created from it:'
select pg_temp.as_user('00000000-0000-0000-0000-000000000007');
select start_trip(jsonb_build_object('trip_id',:'t2'));
select pg_temp.try(format($$select complete_pickup('{"trip_id":"%s"}')$$,:'t2'));
select complete_pickup(jsonb_build_object('trip_id',:'t2','bags',2,'est_kg',9));
select pg_temp.as_user('00000000-0000-0000-0000-000000000002');
select create_order(jsonb_build_object('client_id','b0000000-0000-0000-0000-000000000010','branch_id',(select id from branches where code='SR'),'customer_id','c0000000-0000-0000-0000-000000000001','pickup_trip_id',:'t2','fulfilment','delivery',
  'lines',jsonb_build_array(jsonb_build_object('service_id',(select id from services where name='Wash-Dry-Fold'),'qty',9))))->>'order_no' as o3no \gset
select 'pickup linked to order '||(select order_no from orders where id=(select order_id from trips where id=:'t2'));
\echo 'same pickup used for a second order:'
select pg_temp.try(format($$select create_order('{"client_id":"b0000000-0000-0000-0000-000000000011","branch_id":"%s","customer_id":"c0000000-0000-0000-0000-000000000001","pickup_trip_id":"%s","lines":[{"service_id":"%s","qty":7}]}')$$,(select id from branches where code='SR'),:'t2',(select id from services where name='Wash-Dry-Fold')));
\echo 'fail + reschedule + edit protection:'
select schedule_trip(jsonb_build_object('client_id','70000000-0000-0000-0000-000000000004','type','pickup','branch_id',(select id from branches where code='SR'),'customer_id','c0000000-0000-0000-0000-000000000001','address','x'))->>'id' as t3 \gset
select fail_trip(jsonb_build_object('trip_id',:'t3','reason','Customer not home'));
select reschedule_trip(jsonb_build_object('trip_id',:'t3','scheduled_date',biz_today()+1,'time_window','4–6 PM','reason','asked tomorrow'));
select 'rescheduled: '||status||' '||scheduled_date||' '||time_window from trips where id=:'t3';
select pg_temp.try($$update trips set customer_id=null$$);
select pg_temp.try($$delete from trips$$);
select count(*)||' trip events logged' from trip_events;
