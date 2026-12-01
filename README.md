# Ọ̀nà

Last-mile delivery for Lagos businesses. Ọ̀nà is the logistics company: it owns the riders and vehicles. Businesses record their stock, create orders, pack them and pay the delivery fee; Ọ̀nà picks up and delivers to their customers. Every handover is confirmed with a code: a **pickup code** from the business to the rider, and a **delivery code** from the customer to the rider.

- Full specification: [`docs/spec.html`](docs/spec.html) (open in a browser)
- Clickable prototype of every role: [`docs/prototype.html`](docs/prototype.html)
- How businesses reach customers without seeing other businesses' customers: [`docs/customer-linkage.html`](docs/customer-linkage.html)

## Roles

| Role | Created by | Does |
| --- | --- | --- |
| Super admin | Setup script | Businesses, Operations staff, hubs, fees and slots, confirms payment receipts, revenue (delivery fees only), issues, audit log |
| Operations | Super admin | Dispatch queue with the cleared-for-dispatch checklist, combined routes, live trips, waiting and failed pickups, rider changes, code overrides, claims, riders and vehicles and their hubs, dispatch staff |
| Business owner | Super admin | Stock, suppliers and purchase orders, single and bulk orders, packing, dispatch requests and receipts, pickup code, feedback, performance |
| Rider | Operations | Their hub, routes, arrival check-in, photos, pickup and delivery codes, failed pickups and deliveries, problem reports |
| Customer | Themselves | Chooses the address, tracks the rider, checks items, gives the delivery code, rates, reports problems |

## Stack

React 18 + Vite, Supabase (Postgres, Auth, Storage, Realtime, cron), Vercel. Email through Resend. Maps from OpenStreetMap with Leaflet. The foundation was started from a copy of the author's earlier Verity project (auth, layout, UI kit, spreadsheet parser, idle sign-out, admin-users function) and is being rebuilt for Ọ̀nà.

## Run it

```bash
npm install
cp .env.example .env.local   # then fill in the Supabase URL and publishable key
npm run dev                  # http://localhost:5173
npm test
npm run build
```

## Live

[https://onairin.vercel.app](https://onairin.vercel.app/login) (Vercel project `onairin`). Every push to `main` deploys to production automatically; preview deployments stay behind Vercel sign-in.

## Backend

Supabase project `ona` (London, eu-west-2), ref `sezjhdfmgjndnbsjtsjp`. The app's defaults point at it; the URL and publishable key are safe in the browser because access is enforced by row-level security and database functions.

- Migrations: `supabase/migrations/` (applied in order).
- Account creation: `supabase/functions/admin-users` (deployed). New accounts get a temporary password shown once and must change it at first sign-in. Riders without e-mail sign in with their phone number.
- Access tests: `supabase/tests/0001_access_test.sql` runs the account and fleet privacy rules as each role; `0002_flow_test.sql` takes orders through every role (stock, send_order, customer linking, receipt rejected then confirmed, route, codes with lockout, override, claim, rider change, credit) and checks who can see what at each step. Both always roll back. Run them on the live project from the SQL editor, or locally on plain Postgres after `supabase/tests/local_stub.sql`. They end with `ALL ACCESS TESTS PASSED` and `ALL FLOW TESTS PASSED`.
- Simulation: `supabase/simulation/sim_200.sql` drives 200 seeded orders through every role and returns its results as JSON (always rolls back). Results and the technical interpretation for chapter 4: `docs/simulation/`.
- Customer e-mails: `supabase/functions/send-emails` sends what migration 0019 queues in `email_outbox` (order sent, out for delivery, delivered, couldn't deliver, cancelled) through Gmail. It needs the Edge Function secrets `SMTP_USER` and `SMTP_PASS` (a Gmail app password); until they are set, e-mails wait in the queue. Deploy it with JWT verification off: the database calls it every minute with its own key. Sample and demo addresses (`.invalid`, `.test`) are never e-mailed.
- Storage: private buckets `receipts` (per business) and `photos` (per rider). Scheduled jobs (pg_cron): unpaid dispatch requests close after 2 hours; rider location points older than 30 days are deleted.

## Build phases

| Phase | Scope | Status |
| --- | --- | --- |
| 0 | Foundation: rebrand, five roles, routing, every screen listed with its functions | Done |
| 1 | Database: accounts and roles, businesses, Operations, riders and vehicles, settings, audit, notifications, row-level security, admin-users function, access tests. Screens: Businesses, Staff, Riders & vehicles, phone sign-in for riders | Done |
| 2 | Orders and the transitions table; owner stock ledger, new and bulk orders, customer linkage; customer orders and addresses | Done |
| 3 | Payments: dispatch requests for one or many orders, receipt upload, super admin confirmation, fees, slots, credits, waiting charges | Done |
| 4 | Dispatch and trips: route suggestions, rider app, arrival and waiting, pickup/handover/delivery codes, photos, live location, traffic notices, rider changes | Done |
| 5 | Disputes, claims, complaints, dashboards, issues and prompts; rider pay | Done |
| 6 | Hubs (rider bases), purchasing (suppliers, purchase orders, receiving into stock), the cleared-for-dispatch checklist enforced in `create_route`, the audit log screen with CSV export, customer e-mails through Gmail (migrations 0015–0019) | Done |
| 7 | Sample data for the three study cases with reset, browser tests against a test database | Next |
