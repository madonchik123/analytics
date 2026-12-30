# Roblox Analytics Dashboard

Minimalistic dark analytics dashboard mirroring Roblox Creator Hub, backed by sharded Roblox DataStores (zero database) plus optional live Roblox **Benchmarks API** overlays (`P10 / P50 / P90`). Reusable across any Roblox experience — configure `Universe ID`, `DataStore Name`, `API Key`, and `Relay URL` in **Settings**.

## Setup

### 1. Open Cloud API Key
In **Creator Hub → Open Cloud → API Keys**:
- Real-time DataStore mode: `universe-datastores.objects:read` (scoped to your analytics DataStore)
- Fallback & live Benchmarks: `universe.analytics:read` (`universe-analytics`) — if DataStore is empty or omitted, the dashboard automatically falls back to Roblox's official **Analytics Query API** and **Benchmarks API** (`Genre`, `Similar`, `Top Experiences`).

### 2. Local Use
```bash
cd dashboard
node serve-local.mjs
```
Open `http://localhost:8787`, enter your Universe ID, DataStore name, and API key in **Settings**. (You can also pass `ROBLOX_OPEN_CLOUD_API_KEY` as an environment variable.)

### 3. Static Hosting (GitHub Pages)
1. Upload `index.html` to a GitHub repo and enable **Settings → Pages**.
2. Deploy the stateless CORS relay in `cors-proxy/` (required because `apis.roblox.com` omits CORS headers):
   ```bash
   cd dashboard/cors-proxy
   npx wrangler deploy
   ```
   Optional Worker secrets/vars: `ROBLOX_API_KEY`, `UNIVERSE_ID`, `ALLOWED_STORES`, `ALLOWED_ORIGIN`.
3. Open your GitHub Pages URL, open **Settings**, and enter your Relay URL, Universe ID, DataStore name, and API key.

## Pages
- **Overview** — Live CCU, DAU, Avg Session Time, D1 Retention, Gross Revenue, Payer Conversion, trend chart, retention vs P50/P90, Onboarding funnel, Activity log.
- **Engagement** — Session time, total playtime, sessions/user, stickiness, new vs returning, session length buckets, hourly users & peak CCU, platform.
- **Retention** — D1/D3/D7/D14/D30 KPIs, curve vs P50/P90, cohort heatmap.
- **Monetization** — Gross/net revenue, paying users, payer conversion, ARPDAU, ARPPU, GamePass vs DevProduct split, SKU table.
- **Acquisition** — New vs returning, plays, friend/referral share, join sources (`GetJoinData` / `FollowUserId`).
- **Audience** — Country/Region, Language (`LocaleId`), Account Age, Roblox Premium %, Platform.
- **Economy** — Dynamic currencies, sources/sinks, net flow, avg balance.
- **Funnels** — Dynamic funnels with step conversion and drop-off markers.
- **Explore** — Dynamic custom events with 3-field breakdowns.
- **Performance** — Live CCU by place, active servers, server FPS, server memory, avg client ping.
- **Error Report** — Deduplicated `ScriptContext.Error` log with search filter.
- **Custom Data** — Auto-hidden unless optional custom tables (`gst`/`mg`/`hz`/`tp`) exist.
