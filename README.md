# Lavanderia Laundry Services

POS, production, pickup & delivery, inventory and reporting for Lavanderia Laundry Services (Sta. Rosa and Biñan, Laguna).

Next.js on **Vercel**, with Postgres, Auth and Edge Functions on **Supabase**. Installs on phones, tablets and PCs as an app.

---

## What's in this folder

| Path | What it is |
|---|---|
| `app/`, `components/`, `lib/` | The web app. Login, shell, dashboard, orders and the full pickup & delivery board work. POS, balances, production, shift, customers and reports are placeholders that say what to ask Claude Code for. |
| `supabase/schema.sql` | **The whole database.** Tables, business rules, row-level security, write functions, report functions and sample services. Already tested. |
| `supabase/tests/rules_test.sql` | The business-rule tests those rules must keep passing. |
| `spec.md` | The build plan: rules, every screen, roles, offline mode, report formulas, design and acceptance tests. Claude Code reads this. |
| `reference/prototype.html` | The working prototype. Open it in a browser to see what each screen should look like. |
| `public/` | Logo and app icons. |

---

## Set it up once

### 1. Supabase

1. Create a project in region **Southeast Asia (Singapore)**.
2. **SQL Editor** → paste all of `supabase/schema.sql` → **Run**.
3. **Authentication → Providers → Email:** on. Turn **off** "Allow new users to sign up".
4. **Authentication → Users → Add user:** your own email and a password.
5. In **SQL Editor**, with your real details:
   ```sql
   select bootstrap_owner('you@example.com', 'Your Name', '123456');
   ```
   That last value is your 6-digit **approval PIN**, used to approve voids, discounts and the like.
6. **Project Settings → API:** copy the **Project URL** and the **anon / publishable key**. The `service_role` key stays secret and never goes into the website.

### 2. GitHub and Vercel

1. Push this folder to a new GitHub repo. (`node_modules` and `.env*.local` are already ignored.)
2. Vercel → **Add New → Project** → import the repo. It detects Next.js on its own.
3. Add two environment variables, for Production **and** Preview:
   - `NEXT_PUBLIC_SUPABASE_URL`
   - `NEXT_PUBLIC_SUPABASE_ANON_KEY`
4. **Deploy.**
5. Back in Supabase → **Authentication → URL Configuration**, set the Site URL and redirect URLs to your Vercel address.

### 3. Install on your devices

Open the Vercel link, then:

- **Android / Chrome:** menu → Install app
- **iPhone / Safari:** Share → Add to Home Screen
- **Windows / Edge or Chrome:** Install app

---

## Run it on your own computer

```bash
npm install
cp .env.example .env.local     # then paste your Supabase URL and anon key
npm run dev                    # http://localhost:3000
```

Build exactly as Vercel does:

```bash
npm run build && npm start
```

---

## Adding your staff

Until the Settings screen is built, create accounts in **Supabase → Authentication → Users**, then set each person's role in the SQL Editor:

```sql
-- Cashiers, laundry staff and riders sign in with a username + PIN.
-- Create the auth user with email  username@staff.lavanderia.local  and the PIN as the password.
update profiles
   set full_name = 'Rico Santos', username = 'rico', role = 'rider', active = true
 where id = (select id from auth.users where email = 'rico@staff.lavanderia.local');

-- Give them their branch (both branches for a manager).
insert into user_branches (user_id, branch_id)
select p.id, b.id from profiles p, branches b
 where p.username = 'rico' and b.code = 'SR';

-- Managers also need an approval PIN:
select set_user_pin((select id from profiles where username = 'rowena'), '4321');
```

Roles: `owner`, `manager`, `cashier`, `staff` (laundry), `rider`, `investor`.

---

## Building the rest

Open this folder in Claude Code and say:

> Read `spec.md`, `supabase/schema.sql` and `reference/prototype.html`, then build the POS screen.

Then work through the others one at a time: balances to collect, production, my shift, customers, reports, settings, offline mode. Each deploys on its own, so the shop can start using finished screens while the rest are built.

Before going live, run the acceptance tests in `spec.md` section 14 and import your prototype data (section 13).

---

## Rules the database enforces, not just the app

- A **sale** is the order; a payment on a later day is a **collection**, never a new sale.
- An order is not production: supplies are deducted only when a load **starts in a machine**.
- A purchase order changes no stock; only a **goods receipt** does.
- Nothing financial is deleted or edited. Corrections are new records with a reason and an approver.
- Every write carries a `client_id`, so a retry or an offline replay can never duplicate a sale or payment.
- A delivery can't start before the laundry is **ready**, and the rider must collect the full balance unless a manager approved otherwise when scheduling.
