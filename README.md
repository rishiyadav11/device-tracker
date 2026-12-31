# DeviceTracker

Track your laptop and phone's location from any browser. Register an
account, add a device from the browser you want to track, grant it location
access once, and check in on it later from the dashboard — including
on-demand with "Locate now".

**Platform note:** browsers don't allow real always-on background GPS access
(especially iOS Safari). A device reports its location when its tab/installed
app is open, on an interval while open, and can be nudged to report
immediately via "Locate now" — which it picks up next time it's open.

**Windows background tracking:** for a Windows laptop/PC you can install a
small background agent that reports location **even when no browser is open**
— see [Windows background agent](#windows-background-agent) below.

## Stack

- Next.js (App Router) + TypeScript + Tailwind + shadcn/ui
- Auth.js (NextAuth v5) — email/password
- NeonDB (serverless Postgres) + Drizzle ORM
- Leaflet + OpenStreetMap for maps
- Deploys on Vercel

## 1. Set up NeonDB

1. Create a free project at [console.neon.tech](https://console.neon.tech).
2. Open **Connection Details** and copy the pooled connection string
   (`postgresql://...`).

## 2. Configure environment variables

Copy `.env.example` to `.env.local` and fill in:

```bash
cp .env.example .env.local
```

- `DATABASE_URL` — the Neon connection string from step 1.
- `AUTH_SECRET` — generate with `npx auth secret`, or any random 32+ byte string.
- `NEXTAUTH_URL` — `http://localhost:3000` locally; your Vercel URL in production.

## 3. Install dependencies and push the schema

```bash
npm install
npm run db:push
```

`db:push` creates the `users`, `devices`, `locations`, and `ping_requests`
tables in your Neon database from `lib/schema.ts`. Re-run it any time the
schema changes (or use `npm run db:generate` to produce versioned migrations
instead, if you prefer that workflow).

## 4. Run locally

```bash
npm run dev
```

Open [http://localhost:3000](http://localhost:3000), create an account, then
add a device from the browser you want to track (it will prompt for location
permission).

## 5. Deploy to Vercel

1. Push this repo to GitHub.
2. Import it in [Vercel](https://vercel.com/new).
3. In the project's **Environment Variables**, add `DATABASE_URL`,
   `AUTH_SECRET`, and `NEXTAUTH_URL` (set to your production URL, e.g.
   `https://your-app.vercel.app`).
4. Deploy. Vercel builds and redeploys automatically on every push to `main`.
5. Run `npm run db:push` once (locally, pointed at the same `DATABASE_URL`)
   to make sure the production database has the schema.

## Windows background agent

For a Windows laptop/PC, a small PowerShell agent reports location in the
background — at logon and every 2 minutes — **even when no browser is open**.
The dashboard and device pages auto-refresh, so new points appear live.

**Easiest: self-enroll (no browser needed on the target PC)**
1. Sign in and click **Add Windows PC** on the dashboard, then **Generate
   install command**.
2. On the PC you want to track, open **PowerShell** and paste the command.

The PC enrolls itself as a new device (named after the computer) and starts
reporting. Run the same command on as many PCs as you like. It's backed by an
account-level enrollment token (`POST /api/enroll-token` generates the command;
[`public/agent/enroll.ps1`](public/agent/enroll.ps1) calls `POST /api/enroll`
to create the device and fetch a per-device secret).

**Alternative: per-device setup.** From an existing device's page, click
**Track on Windows** for a command scoped to just that device.

Either way the command downloads [`public/agent/devicetracker-agent.ps1`](public/agent/devicetracker-agent.ps1)
to `%LOCALAPPDATA%\DeviceTracker`, opens a small browser window once so you can
allow location access, and registers a Scheduled Task. PCs don't update
themselves: re-run the command after changing the agent. To stop, run
`irm <your-url>/agent/uninstall.ps1 | iex`.

**Not losing locations:** each location is written to
`%LOCALAPPDATA%\DeviceTracker\queue` before any upload is tried, and deleted
only after the server confirms its id. The id is created on the PC and is the
row's primary key, so sending it twice stores it once.

| What happens | Result |
| --- | --- |
| No Wi-Fi, or the site is down | Locations wait on disk and upload later with their original time |
| Connection drops after the server saved it | Sent again under the same id, stored once |
| Agent killed or PC loses power | Whatever was saved is still queued; Task Scheduler starts the agent again within 2 minutes |
| Sleep | No tracking while asleep; the agent runs again on wake and unlock |
| A run gets stuck | Stopped after 5 minutes so the next one can start |

Limits: a location that was never found can't be saved. Without internet the
PC may be unable to work out where it is, so there can be gaps. If Task
Scheduler is blocked by policy, the installer uses a startup-folder loop, and
killing that loop stops tracking until the next logon.

`agent.log` in the same folder shows what recent runs did.

**Accuracy:** the agent asks the installed Edge or Chrome first, then the
**Windows Location service** (Settings > Privacy & security > Location), then
falls back to **IP-based** location (city-level).

**Tests:** `npm run test:agent` runs the real script while killing it, freezing
it and breaking its connection. It needs PowerShell (`pwsh` on macOS/Linux). On
GitHub, [`agent.yml`](.github/workflows/agent.yml) also installs the agent on
Windows and kills it to check that Task Scheduler brings it back.

**How it authenticates:** the setup command embeds a one-time per-device
secret used as a bearer token against `POST /api/devices/[id]/locations`.
Re-generating the command (`POST /api/devices/[id]/agent-setup`) rotates the
secret and disables any previously installed agent for that device.

> Note: `irm <url> | iex` runs a script from your own server. It's the same
> pattern many Windows installers use; only run commands you generated from
> your own DeviceTracker instance.

## Icons

`public/icon.svg` is a placeholder app icon. Swap it (and update
`public/manifest.json` / the `icons` field in `app/layout.tsx`) with your own
branded icon set before shipping this for real.

## Project structure

```
app/
  (marketing) page.tsx, login/, register/
  dashboard/            device list, device detail, add-device flow
  api/auth/             Auth.js + registration
  api/devices/          device CRUD, location reporting, locate-now ping
lib/
  db.ts, schema.ts      Neon + Drizzle
  auth.ts               Auth.js config
  device-secret.ts      per-device bearer token hashing
  device-client.ts      browser-side geolocation capture/report helpers
  queries.ts            shared Drizzle queries
components/
  device-agent.tsx      background reporting + ping polling (runs on every page)
  device-map*.tsx        Leaflet map (client-only)
  device-detail.tsx      device page UI incl. "Locate now"
public/
  manifest.json, sw.js  PWA installability
  agent/                Windows background agent (PowerShell) + installer
```
