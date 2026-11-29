# Lavanderia Laundry Services — Production App Spec (v1)

**For Claude Code.** Build a production web app (installable PWA) for a two-branch laundry business in Laguna, Philippines. Host it on **Vercel** with **Supabase** (Postgres, Auth, Edge Functions) as the backend.

This folder already contains:

| Path | What it is |
|---|---|
| `supabase/schema.sql` | **The database — already written and tested.** Tables, immutability rules, row-level security, all write RPCs, report functions, seed data. Treat it as the source of truth for business rules. |
| `reference/prototype.html` | A working single-file prototype. **Match its screens, flows, wording and visual design.** Open it in a browser to explore. It uses a local event log instead of Supabase; ignore its storage code. |
| `public/logo.png`, `public/icon-*.png`, `public/apple-touch-icon.png` | Brand logo and app icons. |

Read this whole spec, `schema.sql` and the prototype **before** writing code. Ask the owner before deviating from any rule in Section 2.

---

## 1. Product summary

**Business.** Lavanderia Laundry Services offers full service (wash-dry-fold), self-service, dry cleaning, and pickup & delivery.

**Branches.**
- **Sta. Rosa (SR):** Ilang-Ilang St., Ambrocia Subdivision, Ibaba, Sta. Rosa, Laguna.
- **Biñan (BN):** Ilaya St., Zone 5, Malaban, Biñan, Laguna.

**Problems this replaces:**
- Manual encoding, kept separate for sales and accounting.
- No visibility of whether laundry is loaded, processed or released.
- Unpaid balances and down payments tracked by hand.
- Cash and QR payments mixed together.
- Untraceable supply usage.
- No per-branch daily sales figure.
- No shift reconciliation.

**Principle: encode once, use everywhere.** One action by staff writes one transaction. Every report, balance and status is computed from transactions, never typed.

**Users and roles** (enum `app_role`):

| Role | Can |
|---|---|
| owner | Everything, all branches. Settings, users, prices. |
| manager | Dashboard, reports, inventory, purchasing, expenses, approvals, audit trail — for assigned branches. Also everything a cashier can do. |
| cashier | New order (POS), orders, collections, customers, own shift, release, production view — assigned branches. |
| staff | Production board (load, finish, mark ready), orders view, holds. Can see and run pickups and deliveries. |
| rider | **Pickup & delivery** (their own runs only — "My runs") and **My shift**, so cash they collect on delivery is counted when they remit. No access to orders, customers or reports. |
| investor | Sales overview only: net sales and order counts by branch and period. No customers, cash, or balances. |

Each user sees only the navigation items for their role (see the `NAV` and `NAV_GROUPS` constants in the prototype).

---

## 2. Non-negotiable business rules

These rules are enforced in `schema.sql`. The UI must respect them and present them clearly.

1. **A sale is not a payment.**
   - A sale is the order, recognised on `order_date` for its full net amount.
   - A payment on the same date as the order is "paid at sale".
   - A payment on a later date is a **collection of a receivable**. It increases collections and reduces receivables, and it never increases sales.
   - Example: a ₱4,500 order on Jun 15 with ₱3,000 paid, then ₱1,500 paid on Jun 18.
     - Jun 15 shows ₱4,500 sales, ₱3,000 paid at sale, and ₱1,500 credit.
     - Jun 18 shows ₱0 sales and a ₱1,500 collection.
2. **An order is not production.**
   - Creating an order creates a job order in the production queue.
   - Only **Load to machine** (`start_load`) marks laundry as in a machine. It records the machine, type, time, staff, quantity and cycle.
   - Supplies are deducted **only at `start_load`**, using the service's recipe.
   - Order and job statuses are **derived** (see `v_job_status` and `v_order_summary`), never set by hand. The exceptions are hold, ready and release, which are explicit actions.
3. **A purchase order is not stock.** A PO changes nothing. A goods receipt increases stock, with partial receipts allowed and over-receipt blocked. Supplier payments are separate. A PO therefore has three independent states: ordered, received and paid.
4. **Nothing financial is deleted or edited.**
   - Corrections are new rows: void (same day), cancel (later day, dated today), refund, price adjustment, expense void.
   - Each correction carries a reason and an approver.
   - Triggers block DELETE everywhere and block UPDATE except listed one-way fields.
   - The UI must never offer "delete" for transactions.
5. **Approvals.**
   - These actions require a manager or owner: void/cancel, price change, discount above `settings.cashier_discount_pct`, releasing laundry with an unpaid balance, stock adjustments and counts, and expense voids.
   - A manager or owner approves their own actions.
   - Anyone else must enter a manager's **approval PIN**, which the server verifies in `check_approver`.
6. **No duplicates, ever.**
   - Every write RPC takes a `client_id` UUID generated on the device when the user taps the button.
   - A retry, a double-tap or an offline replay returns the original record with `"duplicate": true`.
   - QR and card reference numbers are unique per payment method.
   - A payment can never exceed the balance.
7. **Money goes into a shift.**
   - Every payment and refund belongs to an **open shift** of the person receiving it.
   - At close, the cashier enters the counted cash and each QR/card total *without seeing expected values first*. The server stores expected vs. counted and flags any variance.
   - A collection is counted in the drawer of the branch that received it, even if the order belongs to another branch.
8. **Branch control.** Row-level security limits every read to the user's assigned branches; the owner sees all. Customers are shared across branches.
9. **Pickup & delivery are runs, not orders.**
   - A run (`trips`) has its own number (`PU-SR-261129-0001` / `DL-SR-261129-0001`), schedule (date + time window), rider and status: scheduled → on the way → done, with failed and cancelled as exits. Failed runs can be rescheduled.
   - A **delivery** belongs to one order, and an order can have only one active delivery at a time.
     - It can't start until the order is **Ready for release**.
     - The rider must collect the full balance before handing over. The exception is a manager approving "deliver even if not fully paid" **when scheduling**; that approval is stored on the run.
     - Money collected is a normal payment, with `trip_id`, in the **rider's own open shift**.
     - Completing the delivery records the payment, marks the run done and releases the order, all in one step (`complete_delivery`).
   - A **pickup** belongs to a customer.
     - The rider records the bags and estimated kg.
     - At the shop, the cashier taps **Create order** on the picked-up run. This opens New order pre-filled with the customer, delivery as the release method, and the pickup notes.
     - The order is linked to the pickup; a pickup can become only one order.
   - Riders see and act only on runs assigned to them. Managers, cashiers and staff see every run in their branch.
10. **Business date** is Asia/Manila (`biz_today()`). Offline-created records carry the device's business date. The server accepts dates up to 7 days back.

---

## 3. Stack and architecture

- **Next.js** (current stable, App Router, TypeScript `strict`), deployed on Vercel.
- **Supabase JS client** (`@supabase/ssr` for auth cookies). Reads come from tables and views under RLS. **All writes go through `supabase.rpc(...)`**; the authenticated role has no insert or update rights on transaction tables.
- **Styling.** Tailwind CSS using the CSS variables in Section 10, copied from the prototype's `:root`. The font is Instrument Sans (`next/font/google`) with system fallbacks.
- **Data.**
  - TanStack Query for server state.
  - Dexie (IndexedDB) for the offline cache and the outbox (Section 8).
  - Supabase Realtime subscriptions on `orders`, `payments`, `loads`, `job_orders` and `order_releases` for the current branch, so the production board and dashboard update live across devices.
- **PWA.** A service worker (Serwist or similar) precaches the app shell. `manifest.webmanifest` uses the icons in `public/`, the name "Lavanderia", theme color `#007EAB` and display `standalone`.
- **Validation.** zod schemas for every RPC payload, shared between forms and the outbox.
- **Charts.** Recharts, styled to match the prototype: two lines with a soft area under net sales and dashed gridlines.
- **Exports.** CSV, XLSX (SheetJS) and PDF via print stylesheet. Every report header carries the business name, report title (editable), branch, date range, "prepared by" (editable) and generated date/time.
- **Edge Function `admin-users`.** Owner only; verify the JWT and `profiles.role = 'owner'`. Uses the service role key to:
  - create staff accounts,
  - reset passwords/PINs,
  - activate or deactivate users,
  - set role and branches,
  - set approval PINs (via `set_user_pin`).

  The service role key must **never** reach the browser.
- **Tests.** Vitest for unit tests (money formatting, payload builders, outbox), Playwright for end-to-end flows (Section 14). Optionally pgTAP for SQL.

### Suggested structure

```
app/
  (auth)/login, (auth)/switch-user
  (app)/layout.tsx            sidebar + top bar (role-filtered nav, branch switcher, global search, sync status, New order)
  (app)/dashboard, pos, orders, orders/[id], receivables, production, shift,
        customers, inventory, purchasing, expenses, reports, audit, settings, investor
components/  ui/ (Button, Card, Seg, Tag, Pill, Table, Modal, Field, Toast), charts/, print/
lib/  supabase/ (client, server), rpc.ts (typed wrappers), outbox/ (dexie, replay), money.ts, dates.ts, errors.ts
supabase/  schema.sql, functions/admin-users/
scripts/   import-prototype.ts
public/    logo + icons + manifest
```

Generate TypeScript types from the database (`supabase gen types typescript`) and use them everywhere.

---

## 4. Database (already written)

Apply `supabase/schema.sql` as the first migration (`supabase/migrations/0001_init.sql`). **Do not edit the rules casually.** Any change goes in a new migration with a short note explaining why, and the Section 14 tests must still pass.

### Write RPCs (each takes one `jsonb` argument `p`)

| RPC | Payload keys | Notes |
|---|---|---|
| `open_shift` | client_id, branch_id, start_cash | One open shift per user per branch. |
| `close_shift` | shift_id, counts `{method_id: amount}`, note | Returns `has_variance`. |
| `create_order` | client_id, branch_id, customer_id, order_no?, business_date?, lines `[{service_id, qty, price?}]`, delivery_fee, other_charge, other_label, discount, discount_reason, approver_id?, approver_pin?, fulfilment, promised_date, notes, invoice_ref, device_code, payment? `{client_id, amount, method_id, reference, tendered, shift_id}` | Atomic: order, lines, job orders, retail stock-out, optional payment, auto-release for retail-only orders. Online orders get server numbers like `SR-261129-0001`. Offline orders send `order_no` in the form `SR-261129-AB001` (device code). |
| `record_payment` | client_id, order_id, amount, method_id, reference, tendered, shift_id, business_date? | The same call serves sale-time payments and later collections. Returns `is_collection`. |
| `adjust_order` | client_id, order_id, new_total, reason, approver_id?, approver_pin? | Price change, dated today. |
| `cancel_order` | order_id, reason, approver_*, shift_id, refund_method_id, refund_reference, refund_client_id | A void if the order is from today, otherwise a cancel. Refunds everything paid. Retail items return to stock. |
| `release_order` | order_id, mode, rider, reason?, approver_*? | Approval and reason required if a balance remains. |
| `set_hold` | order_id, on_hold, reason | |
| `set_invoice_ref` | order_id, invoice_ref | BIR-registered invoice number. |
| `start_load` | client_id, job_id, machine_id, qty, cycle, minutes? | The machine type decides wash or dry. Deducts recipe supplies. A busy machine raises `MACHINE_BUSY`. |
| `finish_load` | load_id | |
| `set_job_stage` | job_id, stage (`processing` \| `ready`) | Blocked while a load is running. |
| `adjust_stock` | branch_id, item_id, qty \| counted, reason, approver_* | A physical count computes the difference on the server. |
| `transfer_stock` | client_id, from_branch, to_branch, item_id, qty | |
| `create_po` / `receive_goods` / `pay_supplier` / `cancel_po` | see SQL | |
| `record_expense` / `void_expense` | see SQL | Paying from the drawer requires an open shift; cashiers may only pay from the drawer. |
| `schedule_trip` | client_id, type (`pickup` \| `delivery`), branch_id, order_id (delivery) \| customer_id (pickup), address, landmark, phone, scheduled_date, time_window, rider_id, notes, allow_balance, approver_id?, approver_pin? | One active delivery per order. `allow_balance` needs approval. |
| `assign_trip` / `reschedule_trip` | trip_id, rider_id / scheduled_date, time_window, rider_id?, reason | A rider must belong to the branch. Only scheduled or failed runs can be rescheduled. |
| `start_trip` | trip_id | A delivery requires the order to be Ready (`LAUNDRY_NOT_READY`). Assigns the caller if no rider is set. |
| `complete_pickup` | trip_id, bags, est_kg, note | |
| `complete_delivery` | trip_id, amount, method_id, reference, shift_id, received_by, payment_client_id | Atomic: payment (into the caller's shift) + run done + order release. Partial collection only if `allow_balance` (`FULL_PAYMENT_REQUIRED`). |
| `fail_trip` / `cancel_trip` | trip_id, reason | Cancel is for managers and cashiers; it doesn't change the order. |
| `set_my_pin`, `set_user_pin`, `register_device` | | |

### Read sources

- **Pickup & delivery board:** `trip_board(branch_id, date)` returns runs with customer, address, order status, balance to collect and a late flag. Riders only ever get their own runs. Today's view also includes overdue open runs from earlier days.
- **Views:** `v_order_summary` (net, paid, balance, status), `v_job_status`, `v_receivables`, `v_stock_on_hand`, `v_item_cost` (weighted average), `v_customer_stats` (visits, total paid, points).
- **Functions:**
  - `sales_summary(from, to, branch?)` (jsonb),
  - `sales_daily(from, to, branch?)`,
  - `investor_sales(from, to)`,
  - `shift_expected(shift_id)`,
  - `order_balance(id)`.

### Error codes → user messages

Map every `raise exception` code in `lib/errors.ts` to plain language in the prototype's voice: say what happened and how to fix it, with no apology. For example:

- `AMOUNT_EXCEEDS_BALANCE` → "That's more than the balance of ₱X. Give change for the extra."
- `REFERENCE_ALREADY_USED` → "That reference number was already used for another payment. Check the transaction in the merchant app."
- `OPEN_SHIFT_REQUIRED` → "Open your shift before taking payment."
- `APPROVAL_INVALID` → "That PIN doesn't match. Ask the manager to enter it again."
- `MACHINE_BUSY` → "That machine is already running. Finish its cycle first."
- `LAUNDRY_NOT_READY` → "The laundry isn't ready for release yet."
- `FULL_PAYMENT_REQUIRED` → "Collect the full ₱X, or mark the trip 'Couldn't complete' and bring the laundry back."

---

## 5. Authentication and devices

- **Turn off public sign-ups** in Supabase Auth. Every account is created by the owner through `admin-users`.
- **Owner, manager and investor** sign in with email and password. Offer optional TOTP MFA for the owner.
- **Cashier and staff** sign in with **username + 6-digit PIN**.
  - Implement this as a Supabase email/password user with a synthetic email `username@staff.lavanderia.local`; the PIN is the password.
  - Turn on Supabase's auth rate limiting. Lock out after repeated failures; the owner resets the account in Settings.
- **The approval PIN is separate** (`profiles.pin_hash`, set via `set_user_pin` / `set_my_pin`). It's used only for approvals.
- **Shared shop devices.**
  - **Switch user** shows the active users of the device's branch as large buttons, then a PIN keypad (match the prototype's login screen).
  - Auto-lock after 10 minutes idle (setting).
  - **Lock** in the sidebar footer returns to Switch user.
- **Device registration.** On first run, call `register_device(branch_id, label)` and store the returned 2-character code in IndexedDB. It's used for offline order numbers.

---

## 6. Screens

Match `reference/prototype.html` for layout, labels, empty states and flows. Highlights:

- **Shell.**
  - Sidebar grouped Overview / Front desk / Operations (Production, Pickup & delivery, My shift) / Back office / Insights / Admin, with the user card and lock button at the bottom.
  - Desktop shows the full sidebar (≥1025px); tablet shows a 76px icon rail with small labels (761–1024px); phone shows a left drawer opened by the menu button (≤760px).
  - Top bar: title with a one-line description, global search over orders and customers (keyboard navigable), sync status, branch switcher, and a New order button.
- **Dashboard (owner/manager).**
  - Period control: Today / Yesterday / This week / This month / This quarter / This year / Custom.
  - Four KPI cards, each with % change vs. the previous period of equal length: net sales, money received (plus collections from old balances), outstanding balances (plus new credit), and orders (plus average per order).
  - A card per branch with its figures and a net sales vs. money received chart (daily, or monthly for spans over 92 days).
  - Production now per branch (tap to open that branch's board), money received by method, low stock, and recent orders.
- **New order (POS).**
  - Customer search, or quick add with name, mobile and address. Duplicate phones are refused and the existing customer is selected instead.
  - Service tiles grouped Full service → Dry cleaning → Self-service → Add-on → Retail.
  - Cart with qty and price. Price is editable only by managers and owners; quantities below the minimum are flagged.
  - Delivery fee, other charge, discount (₱ or %) with a reason, pickup or delivery, promised date, special instructions.
  - **Payment now:** amount, method, reference (shown only for methods that need it), BIR invoice no., and quick buttons Paid in full / 50% down / Pay later. Show change for cash.
  - The totals panel updates live. **Save order** shows a confirmation with a Print claim slip option.
  - Without an open shift, orders can be saved but payment is disabled, and a notice links to My shift.
- **Orders.**
  - Filters: not yet released / ready / with balance / released / cancelled / all; date range; search.
  - **Order detail:**
    - lines, charges, discount with approver, adjustments, cancellation;
    - payments labelled *Paid at order* or *Collection*, refunds;
    - balance, overpaid warning;
    - production timeline per job and load;
    - release info.

    Actions: Collect payment, Release, Hold, Change price, BIR invoice no., Void/Cancel, Print slip.
- **Balances to collect.** Aging cards (not yet due, 1–30, 31–60, over 60 days) and a table with Collect and View buttons.
- **Production.**
  - Machine strip showing free or running, the order, and the expected end; overdue cycles are flagged.
  - Five columns: Pending, In machine, Between cycles, Folding, Ready for release. Cards use the claim-tag style.
  - **Load to machine** dialog: machine (suggests the next type, washer or dryer), quantity, cycle, minutes.
  - Machine use today (cycles, minutes, % of open hours), with a tip to compare against the machines' own counters.
- **Pickup & delivery.**
  - **Toolbar:** a day picker with ‹ › and Today; a type filter (All / Pickups / Deliveries); a rider filter (All riders / Unassigned / each rider, or "My runs" for the signed-in rider, which is the rider's default); and **Schedule pickup** / **Schedule delivery** buttons for managers and cashiers.
  - **KPI cards** for the filtered rider: scheduled (with a late count), on the way (with a not-completed count), completed (with pickups waiting for an order), and cash to collect on delivery (with the amount riders collected).
  - **Run cards** (a claim-tag shape with a coloured left edge: blue for delivery, green for pickup) show the type, run number, status, time window (red if late), customer, linked order and its status, address and landmark, notes, rider, the amount to collect or "Paid", bags and kg for pickups, and the failure reason.
  - **Card buttons:**
    - **Call** (`tel:`) and **Map** (Google Maps search of the address).
    - Then by status:
      - *Scheduled:* Start trip; plus Assign/Reassign, Reschedule and Cancel for managers and cashiers.
      - *On the way:* Picked up / Delivered, and "Couldn't complete".
      - *Failed:* Reschedule and Cancel.
      - *Picked up:* Create order.
  - **Schedule delivery** (also offered from order detail and right after saving a "We deliver" order): pick an order, see its status and balance, then enter the address and phone (pre-filled from the customer, saved back if the customer had none), landmark, date (defaults to the promised date), time window (8–10 AM, 10 AM–12 NN, 12–2 PM, 2–4 PM, 4–6 PM, 6–8 PM, Anytime), rider and notes. Tick "Allow delivery even if not fully paid" for a manager approval.
  - **Schedule pickup:** choose an existing customer or add a new one inline, then address, landmark, phone, date, window, rider and notes.
  - **Rider list.** The rider dropdown lists users with the **rider** or **staff** role who are assigned to the run's branch. Riders from other branches appear in a separate group: the owner can pick one, and after a short confirmation that branch is added to the rider's own branches (`user_branches`, via `admin-users`); for everyone else those entries are disabled. When the branch has no rider at all, say so under the field and point to Settings → Users & PINs. The server enforces this with `RIDER_NOT_IN_BRANCH` → "That rider isn't assigned to this branch. The owner can add it in Settings → Users & PINs."
  - **New user form** defaults to the branch the person is currently working in, so a rider added from the Biñan view is a Biñan rider.
  - **Delivered dialog:** shows the amount to collect, with method and reference, plus "Received by". If the rider has no open shift, it asks them to open one first.
  - **Phone layout:** single-column cards with full-width buttons; the rider's main screen.
  - The production board shows the scheduled delivery on each card. For Ready orders with a delivery, "Track delivery" replaces "Release".
  - The dashboard gets a **Pickups & deliveries today** card per branch: scheduled, on the way, done, not done, and late.
- **My shift.** Open with beginning cash. A live table per method shows beginning, paid at order, collections, refunds, drawer expenses and expected. Pay expense from drawer. Blind close. Shift history with variance pills and a printable shift report.
- **Customers.** List with visits, total paid, points, tier (Regular / Suki / VIP from settings) and balance. Detail shows order history and a New order shortcut.
- **Inventory.** Stock on hand per branch with status (below minimum / reorder / OK), average cost and value. Movements ledger with running balance. Adjust stock, physical count and transfer actions.
- **Purchasing.** PO list with delivery and payment status. New PO, Receive goods (supplier invoice/DR no., partial quantities, unit cost), Pay supplier, Cancel (only before any receipt). Shows the amount owed per supplier.
- **Expenses & bills.** Record an expense (category, amount, date, paid from drawer/bank/owner, reference, period, details), totals by category, void with approval.
- **Reports.** See Section 9.
- **Audit trail** (owner/manager). Filter by date, user and text; shows who, when, device, what happened and the changed values. Built from `audit_log`.
- **Settings** (owner). Users & PINs (through `admin-users`), branches, payment methods (editable), services & prices with supplies per load, supplies & retail items, machines, suppliers, general settings (business name, overdue days, discount limit, wash/dry minutes, open hours, loyalty rules, expense categories, discount reasons), and data & devices.
- **Investor.** Period control, KPIs and a per-branch net sales chart using `investor_sales` only.

---

## 7. Status model (derived — see `v_job_status`)

New → Washing / Drying (a load is running) → Processing (between cycles) → Folding (dried, not yet marked ready) → **Ready for release** (explicit) → **Released** (explicit). **On hold** and **Cancelled** can override any state.

- **Manual jobs** (dry cleaning, pressing) go New → Processing → Ready, with no machines.
- **Order status** is the least-advanced status among its jobs.
- **Retail-only and self-service orders** are released automatically at sale.

Tag colors:

| Status | Color |
|---|---|
| New | grey |
| Washing / Processing | blue |
| Drying | orange |
| Folding | violet |
| Ready | green |
| Released | outline |
| Cancelled | red |
| On hold | amber |

---

## 8. Offline mode

Shops must keep working when the internet drops.

- **App shell.** Precached by the service worker, so the app opens offline after its first load.
- **Cache (Dexie).** Master data (services, recipes, methods, machines, items, settings, users of the branch for Switch user), customers, open orders with their jobs, loads and payments for the current branch, and the current shift. Refresh on reconnect and through Realtime.
- **Outbox.**
  - Each offline action is stored as `{client_id, rpc, payload, created_at, status}` and replayed **in order** when online.
  - RPCs are idempotent, so a replay is always safe.
  - Show the pending count in the sync badge.
  - A **Sync issues** screen lists rejected actions with the reason (for example `AMOUNT_EXCEEDS_BALANCE` because two devices collected the same balance) for a manager to resolve.
- **Works offline:**
  - start trip, picked up, delivered (with the rider's collection, which goes into their shift), couldn't complete. Riders often lose signal; cache the day's runs on the rider's phone at the start of the shift.
  - create order (with device-code number),
  - record payment,
  - start and finish a load, mark ready,
  - hold,
  - add a customer,
  - drawer expense,
  - open and close a shift.

  The UI applies these optimistically to the local cache.
- **Requires online** (show a clear notice when offline):
  - scheduling, assigning, rescheduling or cancelling runs;
  - anything needing **approval** (void/cancel, price change, discount over the limit, release with balance, stock adjust),
  - purchasing,
  - reports and the dashboard (show cached figures with "as of" time),
  - settings and user admin.
- **Offline payments** go into the user's current shift. If the shift is closed before sync, refuse to close until the outbox is empty.

---

## 9. Reports

Every report is built from transactions by SQL functions or queries, never from stored totals.

**Report list**, each with branch (or All branches) and period filters:

1. Sales & collections summary (`sales_summary`).
2. Daily sales by date (`sales_daily`).
3. Sales by service & category.
4. Sales by cashier.
5. Branch comparison (daily, weekly, monthly, quarterly, yearly).
6. Receivables (`v_receivables`, with aging).
7. Shift / cashier reconciliation (`shift_counts` plus `shift_expected`).
8. Inventory summary: beginning, purchases, used, adjustments, transfers, ending, and value at weighted-average cost.
9. Inventory movements.
10. Low stock.
11. Purchases (by supplier, branch, item and date; ordered vs. received; owed to suppliers).
12. Pickup & delivery: by rider (completed, not completed, still open, cash collected on delivery) plus every run in the period.
13. Expenses, plus "net sales less recorded expenses" (clearly labelled as excluding supply cost and depreciation).

**Definitions** (must match `sales_summary`):

| Figure | Formula |
|---|---|
| Gross sales | Σ (subtotal + charges) of non-void orders dated in range |
| Discounts | Σ discount of those orders |
| Voids | Orders cancelled on their own order date. They are excluded from gross and listed separately. |
| Cancellations | Orders from an earlier date cancelled in range, counted at total + adjustments made up to the cancel date |
| Adjustments | Σ price adjustments dated in range |
| **Net sales** | Gross − discounts − cancellations + adjustments |
| Credit sales | For orders in range: total − payments made on the order date (floor 0) |
| Paid at sale | Payments whose date = their order's date |
| Collections | Payments whose date ≠ their order's date |
| Money received | Paid at sale + collections − refunds, also broken down by method |
| Outstanding | Σ positive balances of non-cancelled orders |

**Exports.** CSV, XLSX and Print/PDF. All are printable with a header block: business name, editable title, branch, range, editable "prepared by", and generated timestamp.

---

## 10. Design system (match the prototype exactly)

Take the brand colors from the logo: **blue `#007EAB`** (primary) and **green `#4FAD49`** (accent and positive).

Light tokens:

```
--bg #F5F7F9  --surface #FFFFFF  --surface2 #F9FBFC  --hover #F0F4F7  --line #E5EAEF  --line2 #D9E0E7
--ink #132331  --ink2 #4D5C6A  --ink3 #86939F
--brand #007EAB  --brand-deep #005E80  --brand-soft #E5F3F8  --brand-ink #FFFFFF
--accent #4FAD49  --accent-soft #EBF6EA
--ok #2E8A2A  --warn #AD6F0A  --bad #C53D30  --blue #2465B8  --orange #C4651C  --violet #6A4FC4 (each with a -soft)
```

The dark-mode tokens are in the prototype's `@media (prefers-color-scheme: dark)` block. Support both modes.

- **Radii:** cards 14px, buttons and inputs 10px, modals 18px.
- **Shadows:** soft, low-opacity navy.
- **Type:** Instrument Sans, tabular numbers for money, sentence-case labels (no all-caps).
- **Claim tag:** order numbers and statuses use a tag shape with a punched hole (`.tag`). This is the brand's signature element; keep it.
- **Logo:**
  - The full logo appears on login, Switch user and printed slips.
  - The icon mark (shirt and bubbles) sits in the sidebar header on a white tile, so it stays true in dark mode.
  - The favicon and PWA icons come from `public/`.
- **Navigation:** the active nav item is brand-soft with a 3px green inset marker.
- **Motion:** minimal, only in response to user actions; respect `prefers-reduced-motion`.
- **Accessibility:** visible focus rings, labels on every input, keyboard-navigable search and modals, and an AA contrast minimum.
- **Responsive:** see Section 6. Touch targets are at least 40px.

---

## 11. Printing

- **Claim slip** (thermal 58/80mm, via the browser print dialog):
  - logo, branch name and address;
  - order number in large type; date, time, customer, cashier;
  - promised date and pickup/delivery;
  - lines, charges, discount, adjustments, total, paid, balance;
  - notes;
  - the line **"Order slip — not an official receipt"**, plus the BIR invoice number if one is recorded;
  - a tear-off laundry tag with the order number and customer name.
- **Shift report:** printable from the shift screen.
- **Reports:** a print stylesheet hides the app chrome.

---

## 12. BIR / accounting

- **This app is not BIR-accredited sales software.** It must not label any printout as an official receipt or sales invoice.
- Each order has an optional `invoice_ref` for the number on the business's BIR-registered invoice.
- Show a one-time notice in Settings: "Confirm invoicing requirements with your accountant or RDO."
- Keep proper sequential numbering per branch, never delete records, and keep the full audit trail.
- Exports give the accountant sales, collections, refunds, voids, discounts, balances, payment methods, branch and timestamps.

---

## 13. Importing data from the prototype

The prototype's Settings → Data & device → **Download full backup** produces JSON: `{exported, device, events:[{id,type,p,ts,by,dev,d}]}`.

Write `scripts/import-prototype.ts`. It runs locally with the service role key and inserts directly into tables; triggers still fire and audit everything.

1. **Users.** Build a map from prototype user ids to real profiles. Prompt the owner to match each prototype user to a created account. Unmatched users map to the owner.
2. **Master data.** Map branches, methods, services, items, suppliers and machines by `code`, `name` or `sku` to the seeded rows, creating missing ones.
3. **Event replay in `ts` order:**

   | Prototype event | Target |
   |---|---|
   | `customer.upsert` | customers |
   | `shift.open` / `shift.close` | shifts + shift_counts |
   | `order.create` | orders + order_lines + job_orders + job_lines + retail stock movements (keep the original `no`, `date` and totals) |
   | `payment.create` | payments |
   | `refund.create` | refunds |
   | `order.adjust` | order_adjustments |
   | `order.cancel` | order_cancellations |
   | `order.release` | order_releases |
   | `order.hold` | order_holds |
   | `order.invoice` | update `invoice_ref` |
   | `load.start` | loads + consumption movements (use the event's `consumption` array as-is) |
   | `load.finish` | `finished_at` |
   | `job.stage` | job stage |
   | `stock.adjust` | stock_movements |
   | `stock.transfer` | stock_transfers + 2 movements |
   | `po.create` | purchase_orders + po_lines |
   | `po.receive` | goods_receipts + gr_lines + movements |
   | `po.pay` | supplier_payments |
   | `po.cancel` | cancel fields |
   | `expense.create` / `expense.void` | expenses |
   | upserts of master data | step 2 |

4. **Use the prototype event id as `client_id`** where a table has one. Re-running the import is then safe.
5. **Print a reconciliation:** per branch and per day, net sales, money received and outstanding, compared with the prototype's own report figures. They must match to the centavo.

---

## 14. Acceptance tests (must pass before go-live)

SQL-level tests that already pass against `schema.sql` (keep them as automated tests):

- The ₱4,500 order on day D−3 with ₱3,000 cash, then ₱1,500 GCash today:
  - day D−3 shows net ₱4,500, paid at sale ₱3,000, credit ₱1,500;
  - today shows net ₱0 and collections ₱1,500.
- Re-sending the same `create_order` or `record_payment` returns `duplicate: true`, and the row count is unchanged.
- An overpayment returns `AMOUNT_EXCEEDS_BALANCE`. A QR payment without a reference returns `REFERENCE_REQUIRED`. A duplicate reference returns `REFERENCE_ALREADY_USED`.
- A 150 kg wash-dry-fold order plans 19 loads.
- `start_load` on W1 deducts 60 ml detergent and 40 ml fabcon. A second load on a busy W1 returns `MACHINE_BUSY`.
- DELETE or UPDATE on payments is refused. UPDATE of `orders.total` is refused.
- A cashier voiding without approval gets `APPROVAL_REQUIRED`; with a wrong PIN, `APPROVAL_INVALID`; with the right PIN, the void succeeds and refunds into the shift.
- Cancelling an order from D−3 today shows −₱4,500 net today, and D−3 is unchanged.
- A PO adds no stock. Receiving 3,000 adds 3,000. Over-receipt returns `OVER_RECEIPT`.
- Under RLS: a cashier assigned to SR sees no BN orders; a direct insert into payments is denied; `sales_summary` is denied to cashiers; investors see no orders or customers, but `investor_sales` works; an inactive new auth user can do nothing.

Pickup & delivery (SQL, already passing):

- A second active delivery for the same order returns `DELIVERY_ALREADY_SCHEDULED`.
- A rider's `trip_board` shows only their runs. Starting before the laundry is ready returns `LAUNDRY_NOT_READY`. Starting another rider's run returns `TRIP_NOT_FOUND`.
- Delivering without collecting the balance (no approval) returns `FULL_PAYMENT_REQUIRED`. Collecting without an open shift returns `OPEN_SHIFT_REQUIRED`.
- A successful `complete_delivery` leaves balance 0, releases the order, and puts the ₱200 in the rider's expected cash.
- Under RLS a rider sees their own shift and payments, 0 orders, 0 customers, and only their runs.
- A pickup without a bag count returns `BAGS_REQUIRED`. Creating an order from a pickup links it; reusing the same pickup returns `PICKUP_NOT_AVAILABLE`.
- Fail → reschedule works. Editing or deleting a run outside the allowed fields is refused. Every step is written to `trip_events`.

Playwright E2E:

- Owner signs in → creates a cashier and staff account → the cashier opens a shift, creates an order with a partial payment, and prints a slip.
- Staff loads to a washer, then a dryer, then marks ready → the cashier collects the balance → releases.
- Go offline (devtools) → create an order and payment → come back online → the outbox replays → no duplicates.
- The cashier schedules a delivery → the rider (phone viewport) starts it, collects the balance and marks it delivered → the order shows as released and the rider's shift report shows the cash to remit.
- Close the shift with a deliberate ₱100 cash shortfall → the variance is flagged in the report.
- Dashboard numbers equal the `sales_summary` output for the same period.
- Layout works at 1440px, 900px and 390px. The phone drawer opens and closes.

---

## 15. Build order

**Step 1 and part of step 3 and 4 are already in this folder**, verified with `next build` and a live server run: Next.js project and config, Supabase browser/server clients, auth middleware, login (username + PIN, and email + password), the app shell with role-filtered navigation and branch switcher, design tokens in Tailwind, the PWA manifest, the dashboard, the orders list, and the complete pickup & delivery board with its server actions. The remaining screens exist as placeholders. Continue from step 2's design-system polish and step 3's POS.



1. **Project and database.**
   - Next.js app, Supabase link, migration 0001 from `schema.sql`, generated types, env vars.
   - Auth: login, Switch user, the `admin-users` Edge Function, bootstrap owner.
2. **Shell and design system.** Tokens, components, sidebar/top bar/drawer, logo, dark mode, PWA manifest.
3. **Front desk.** POS → Orders and detail → collections, balances, release, hold, adjust, void/cancel with approval → claim slip.
4. **Operations.** Production board with Realtime → shift open, live view, blind close, report → pickup & delivery (board, scheduling, rider "My runs" on phone, delivery collection into the rider's shift).
5. **Back office.** Customers, inventory, purchasing, expenses.
6. **Insights.** Dashboard, reports with exports, audit trail, investor view.
7. **Offline.** Dexie cache, outbox, replay, sync issues, device registration.
8. **Import and go-live.** Import the prototype data, run the reconciliation, then the Section 14 tests.

Commit after each step. Keep the app deployable on Vercel at every step: preview deployments per branch, production on `main`.

---

## 16. Setup and deployment

### Supabase (the owner does this once)

1. Create a project in region **Southeast Asia (Singapore)**.
2. SQL Editor → paste `supabase/schema.sql` → Run. (Or `supabase db push` from Claude Code.)
3. **Authentication → Providers → Email:** enable. **Turn off "Allow new users to sign up".**
4. **Authentication → Users → Add user:** create the owner's own email and password.
5. SQL Editor → run `select bootstrap_owner('owner@email', 'Owner Name', '123456');` with a real 6-digit approval PIN.
6. Deploy the Edge Function: `supabase functions deploy admin-users`.

### Vercel and GitHub

1. Push the repo to GitHub, then Vercel → Add New Project → import the repo (framework: Next.js).
2. Set the environment variables for Production and Preview:
   - `NEXT_PUBLIC_SUPABASE_URL`
   - `NEXT_PUBLIC_SUPABASE_ANON_KEY` (the anon/publishable key)

   The **service role key goes only into Supabase Edge Function secrets and the local import script, never into Vercel client env vars.**
3. Optionally add a custom domain, e.g. `app.lavanderia.ph`.
4. In Supabase Auth → URL configuration, set the Site URL and redirect URLs to the Vercel domain(s).

### Installing on devices

Open the app URL, then:
- **Android/Chrome:** menu → Install app.
- **iPhone/Safari:** Share → Add to Home Screen.
- **Windows/Edge or Chrome:** Install app.

---

## 17. Defaults chosen (the owner can change these in Settings)

- **Sales timing:** a sale is recognised on the order date.
- **Overdue:** 7 days after the order date. Cashier discount limit: 10%.
- **Prices:** sample only (wash-dry-fold ₱30/kg, minimum 6 kg). The owner enters the real price list.
- **Supply usage:** sample recipes (60 ml detergent and 40 ml fabcon per 8 kg wash load; one packaging piece at the dryer).
- **Production types:** self-service and add-ons have no production step. Dry cleaning and pressing are manual (no machines).
- **Loyalty:** 1 point per ₱100 paid. Suki: 10 visits or ₱5,000. VIP: 30 visits or ₱20,000. Point redemption is a later phase.
- **Refunds** are made by the method the cashier chooses, recorded in their shift.

## 18. Later phases (not in v1)

- Timesheets and payroll computation (v1 records payroll as an expense).
- Loyalty point redemption.
- SMS or Messenger notification when laundry is ready.
- Live GPS location of riders, route optimisation, and automatic customer SMS when the rider is on the way.
- A link to an accounting system.
- BIR-accredited invoicing.
