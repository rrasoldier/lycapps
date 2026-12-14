# SantaPool

Secret Santa with collaborative gift pools, for iOS and Android: Vite + React + TypeScript +
Tailwind CSS 4 + Lucide, packaged with Capacitor 9, backed by Supabase (anonymous auth, RLS,
RPC, Realtime).

Status: **Phase 1**: project scaffold, Supabase client, database schema with privacy tests.

## Setup

Requires Node 24 (`nvm use`, see `.nvmrc`); Capacitor 9's CLI does not run on older versions.

1. Create a Supabase project.
2. **Authentication → Sign In / Providers**: enable **Allow anonymous sign-ins**. Turning on
   CAPTCHA (Turnstile) for sign-ups is recommended, as anonymous sign-ins are otherwise
   unauthenticated account creation.
3. **SQL Editor**: paste and run [`supabase/schema.sql`](supabase/schema.sql). It is re-runnable.
4. **Project Settings → API**: copy the project URL and the publishable key (or the legacy
   `anon` key) into `.env.local`:

   ```bash
   cp .env.example .env.local
   ```

5. Run the app:

   ```bash
   npm install
   npm run dev
   ```

   The home screen shows "Session anonyme active" once Supabase is reachable and anonymous
   sign-ins are enabled.

## Database

`supabase/schema.sql` defines:

| Table | Content | Who can read it |
| --- | --- | --- |
| `events` | Event, 6-character invite code, status `lobby` → `drawn` | Members |
| `event_members` | First name and emoji avatar per event | Members |
| `exclusions` | Pairs that must not manage each other's pool | Creator |
| `assignments` | Result of the draw: who manages whose pool | That pool's manager only |
| `pools` | Deadline, goal, payment link of each member's pool | Members, except the recipient |
| `contributions` | Pledges and confirmed transfers | Members, except the recipient |
| `expenses` | Spending recorded by the pool manager | Members, except the recipient |
| `wishlist_items` | Own items, and secret ideas added by others | Members; secret ideas hidden from the owner |

The `safe_event_members` view (`security_invoker`) returns one row per member with their pool's
settings and totals: pledged, confirmed, spent and remaining amounts. On the caller's own row
these columns are `NULL`.

RPCs: `create_event(name, display_name, avatar)`, `join_event(invite_code, display_name,
avatar)` and `draw_secret_santa(event_id)`. The draw builds a single random cycle that respects
exclusions and needs at least 4 members.

Amounts are integer cents (EUR).

### Tests

`supabase/tests/run.sh` loads a Supabase stub (roles, `auth.uid()`) and the schema into a
throwaway database. It then checks the four privacy rules from every member's point of view,
the refused writes, and 100 draws with exclusions:

```bash
PGHOST=localhost PGUSER=postgres PGPASSWORD=postgres npm run test:db
```

The `SantaPool` GitHub workflow runs the build and these tests on every pull request that
touches `apps/santapool/`.

## Native builds

Added in Phase 4 (`npx cap add ios`, `npx cap add android`, then `npm run cap:sync`).
