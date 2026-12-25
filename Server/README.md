# sugarbar-server

A small sync server for sugarbar: every device keeps working from its own files and syncs Meals, manual Doses and settings, Readings and Glooko Doses through this server into Postgres. The wire contract (v1) and the decisions behind it are in [issue #47](https://github.com/Hammerset/sugarbar/issues/47).

It is a Swift package (Hummingbird 2 + PostgresNIO) that runs on macOS and Linux, shipped as a container so it runs the same locally, on Fly.io or on Google Cloud Run. Sync payloads are opaque JSON to the sync routes. The [MCP endpoint](#claude-mcp) depends on `SugarbarCore` from the app package (`..`), so Insulin on Board, the Forecast, the learned settings and the snapshot are computed by the apps' own code; the parts of `SugarbarCore` that need Apple frameworks (Keychain, CryptoKit, the sync engine) are left out on Linux. Because of that the image builds from the repository root (`docker-compose.yml` sets the context to `..`, and `Dockerfile.dockerignore` sends only the two packages).

## Run locally

```sh
cd Server
docker compose up --build -d
docker compose exec server sugarbar-server create-account me
```

The last command prints a token once; only its SHA-256 is stored. Use it as `Authorization: Bearer <token>`. The server listens on `http://localhost:8090` (the host port is `SERVER_HOST_PORT`, Postgres is on `DB_HOST_PORT`, default 55433):

```sh
curl http://localhost:8090/v1/health
curl -H "Authorization: Bearer $TOKEN" "http://localhost:8090/v1/readings?limit=10"
```

Stop with `docker compose down` (add `-v` to also delete the database volume). Set `POSTGRES_PASSWORD` in the environment or a `.env` file next to `docker-compose.yml` for anything beyond a laptop.

The compose project is always named `sugarbar` (containers `sugarbar-db-1` and `sugarbar-server-1`), whichever checkout you run it from. Both containers restart with Docker (`restart: unless-stopped`), so the server comes back after a reboot as long as Docker Desktop starts at login (Settings → General → Start Docker Desktop when you sign in).

### From the iPhone on the same Wi-Fi

The server port listens on all interfaces; Postgres only on `127.0.0.1`. Give the phone the Mac's Bonjour name, which survives DHCP changes: `http://$(scutil --get LocalHostName).local:8090`. The Mac app itself can use `http://localhost:8090`. Both apps allow plain HTTP only to local-network hosts (`NSAllowsLocalNetworking`), and the phone asks for Local Network access on first use. If the macOS firewall is on, Docker.app must be allowed incoming connections (System Settings → Network → Firewall → Options). The phone syncs only while it can reach the Mac; changes made elsewhere wait in the outbox.

Without Docker: `DATABASE_URL=postgres://… swift run sugarbar-server`.

## Configuration

| Variable | Default | |
|---|---|---|
| `DATABASE_URL` | required | `postgres://user:password@host:5432/db?sslmode=…`. `sslmode` is `disable`, `prefer` (default), `require` (encrypted, certificate not verified) or `verify-full` (against the system roots, or the CA file named by `sslrootcert`; the image carries Supabase's root at `/etc/sugarbar/certs/supabase-root-2021.crt`). `?host=/cloudsql/<instance>` connects over a Unix socket (Cloud SQL). |
| `PORT` | `8080` | |
| `HOST` | `0.0.0.0` | |
| `LOG_LEVEL` | `info` | |
| `TZ` | `Europe/Oslo` in compose, UTC otherwise | Time zone the MCP tools show times in when the apps have not set one for the Glooko bridge. |
| `GLOOKO_CREDENTIALS_FILE` | `/var/lib/sugarbar/glooko-credentials.json` in the image, unset otherwise | Where `set-glooko` keeps Glooko logins. Without it the Glooko bridge does not run. |
| `PUBLIC_URL` | unset | `https://host` the server is reachable at from the internet (TLS terminated in front of it). Turns on the OAuth sign-in for claude.ai connectors and makes `/mcp` take OAuth tokens only; see [Claude on the phone](#claude-on-the-phone-the-web-and-in-cloud-sessions). Required on Cloud Run: the server refuses to start when `K_SERVICE` is set and this is not. |
| `MCP_ACCOUNT_TOKENS` | unset | `allow` keeps the static account tokens working on `/mcp` when `PUBLIC_URL` is set. |
| `TRUSTED_PROXY_HOPS` | `1` on Cloud Run, else `0` | How many proxies in front of the server append the caller's address to `X-Forwarded-For`. The rate limits count a caller under the entry that many places from the right; with `0` the header is ignored and the connection's own address is used. Set `2` behind a load balancer in front of Cloud Run. Too high a number lets callers pick their own address. |
| `GLOOKO_TRIGGER_SECRET` | unset | Runs the Glooko bridge one cycle per `POST /internal/glooko/run` with `Authorization: Bearer <secret>` (Cloud Scheduler) instead of every 5 seconds in the background. Use it wherever instances are frozen between requests or more than one can run. |
| `LIBRE_CREDENTIALS_FILE` | unset | Where `set-librelinkup` keeps LibreLinkUp logins. With it the server polls LibreLinkUp and raises [Alerts](#alerts-by-push) itself. |
| `APNS_KEY_FILE` | unset | The APNs auth key (`.p8`). Without it Alerts are evaluated but not pushed, and the apps keep alerting on their own. |
| `APNS_KEY_ID`, `APNS_TEAM_ID` | required with `APNS_KEY_FILE` | The key's id and the Apple developer team id. |
| `APNS_TOPIC` | `com.sugarbar.Sugarbar` | The iPhone app's bundle id. |
| `APNS_HOST` | per token | Sends every push to this host. Set `api.sandbox.push.apple.com` for a sandbox-only key; unset, each token goes to the sandbox or production host by the environment its app registered. |
| `APNS_CRITICAL_ALERTS` | unset | `1` sends urgent lows as Critical Alerts. Only once Apple has granted the app that entitlement; until then they go out time-sensitive. |
| `ANTHROPIC_API_KEY` | unset | Lets the apps ask Claude to [review a Forecast](#claude-reviews). Without it the apps do not show the button and nothing goes to Anthropic. |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com` | Only for pointing reviews at a stand-in in tests. |
| `GLOOKO_SIGN_IN_URL` | `https://my.glooko.com/users/sign_in?locale=en-GB` | Only for pointing the bridge at a fake Glooko in tests. |

Migrations run at startup (table `schema_migrations`), so a new version upgrades the schema by itself.

The log has one line per request with method, path, status, duration and account id. Bodies, query strings and tokens are never logged.

## Accounts and tokens

The same binary has admin commands, using `DATABASE_URL` like the server:

```sh
sugarbar-server create-account <name>   # new account, prints its first token
sugarbar-server create-token <name>     # another token for an existing account (e.g. a new device)
sugarbar-server list-accounts
sugarbar-server revoke-token <name>     # revokes every token of that account
sugarbar-server set-owner-password <name>   # connector sign-in password, on stdin
sugarbar-server set-librelinkup <name> <email> [patient-id]   # LibreLinkUp follower login for Alerts, password on stdin
sugarbar-server remove-librelinkup <name>
sugarbar-server revoke-oauth <name>     # signs out every claude.ai connector
```

In compose, prefix with `docker compose exec server`.

## Glooko bridge

The server can send eaten Meals and manual Doses to Glooko, so the care team sees them there, and bring carbs logged in the Glooko app back as Meals. The server is the only writer to Glooko; the apps only switch it on and show what happened. It uses Glooko's unofficial mobile sync API (details and the probe that found it are in [#77](https://github.com/Hammerset/sugarbar/issues/77)), so a Glooko change can break it; when an answer looks wrong the bridge stops sending rather than guess.

Turn it on for an account (here `me`) on the running local server:

```sh
cd Server
docker compose up --build -d
security find-generic-password -s sugarbar-glooko -w | docker compose exec -T server sugarbar-server set-glooko me "you@example.com"
```

`set-glooko <account> <email>` reads the password from stdin and stores it in `GLOOKO_CREDENTIALS_FILE` (mode 0600, on the `secrets` volume in compose). It is never logged and never goes into Postgres, so database dumps do not carry it. `remove-glooko <account>` forgets it. Then switch on **Send to Glooko** in the app (Settings → Accounts & Sync on the Mac, Sync on the iPhone).

What it does, every 5 seconds per account with Send to Glooko on:

- **Follows the `records` sequence.** Each changed `meal` (state `eaten` only), `manualDose` and `penDose` (scanned from a pen, not left out, and not still waiting for the user to say whether it was priming) becomes a Glooko food (`PUT /api/v2/foods`) or a manual insulin entry (`PUT /api/v2/insulins`): create and edit are the same upsert, and a deleted record (or a Meal turned back into a plan) becomes `softDeleted: true`. Only changes made after the bridge was first switched on are sent, for things that happened at most a day before that, so older entries already in Glooko are not doubled. A Meal or manual Dose first logged while Send to Glooko is off is not sent when it is switched back on, nor are later edits to it: it gets the status `skipped`, and `resend-glooko` sends it after all. Edits and deletes of entries already in Glooko are kept while it is off and sent when it is switched on, so Glooko's copy does not go stale.
- **One Glooko entry per record.** The Glooko `guid` is derived from the record id and stored in `glooko_links` before the first write, so a retry after a crash overwrites the same entry. Each item goes in its own request.
- **Removes a manual Dose once the same Dose is in Glooko.** Every 5 minutes, and before the first write of a new manual Dose, it reads the insulin graph around the manual Doses of the last 3 days and pairs each with a Glooko dose of the same kind, units within 0.01 and at most 20 minutes apart, closest first and each Glooko dose once (the apps' `reconcileDoses` rule). A Glooko dose is one from the pen or one typed into the Glooko app. The graph has no ids, so the bridge's own entries are told apart by count: every manual Dose it ever wrote claims the one non-pen entry within a minute of a version it sent, and only entries left over count as typed in. A paired entry is deleted from Glooko and the reason is kept; a manual Dose whose match is already in Glooko is never written.
- **Scanned pen Doses** follow the same rule, whatever their age: if Glooko already has the Dose from the pen, nothing is sent, and the server's entry is removed when the Glooko app reads the pen later (looked for daily up to 90 days back). Glooko cannot be told which are priming shots: one left out in sugarbar still counts in Glooko if the Glooko app reads the pen and does not mark it itself.
- **Imports carbs logged in the Glooko app.** Every 5 minutes it reads the foods change feed (from when the bridge was first switched on). A food it did not write becomes a `meal` record with its own id, so devices get it through normal sync; later edits and deletes in Glooko follow. An edit in Glooko changes only the Meal's carbs, time and name; absorption, fat, protein and the rest stay. An edit made in Sugarbar goes to Glooko like any other, and while one is waiting to go out it wins over Glooko's copy. Its own entries coming back through the feed are recognised by guid and skipped.
- **Times** are written as Glooko wants them, local wall-clock time with a literal `Z`, in the time zone the app sent, using the offset in force at the entry's own moment (so entries either side of a DST change keep their local time).
- **Failures.** A sign-in that fails waits 30 minutes (repeated bad sign-ins could lock the account). Network trouble, 5xx and 429 retry with backoff from 30 seconds up to an hour. A 422 on one item marks that item failed, keeps Glooko's error text in its status, and moves on; it is tried again only when the record changes or `resend-glooko <account> <record-id>...` queues it. That command also sends Meals or manual Doses from before the bridge was switched on, which it otherwise leaves alone; check Glooko does not already hold them first. Any other 4xx, or an answer that does not look like Glooko's (a write that returns a body, a feed that does not decode), pauses the bridge for the account until Send to Glooko is switched off and on again or `set-glooko` is run.

### Records the bridge adds

These are ordinary `/v1/sync` records, an additive extension of the v1 contract in [#47](https://github.com/Hammerset/sugarbar/issues/47); older apps ignore kinds they do not know.

| kind | id | written by | payload |
|---|---|---|---|
| `glookoSettings` | `default` | the apps | `{"enabled": bool, "timeZone": "Europe/Oslo"}` |
| `glookoBridge` | `status` | the server | `{"state": "ok" \| "off" \| "noLogin" \| "signInFailed" \| "retrying" \| "paused", "message"?: string}` |
| `glookoStatus` | `meal/<id>`, `manualDose/<id>` or `penDose/<id>` | the server | `{"state": "waiting" \| "sent" \| "failed" \| "removed" \| "deleted" \| "imported" \| "skipped", "message"?: string, "glookoId": string, "echoes"?: [{"kind", "t", "units"}]}` |

`echoes` lists every version of a manual Dose the server wrote to Glooko (kind, epoch seconds, units). Glooko's graph returns those entries without an id, so the apps use the list to drop them from their Glooko Doses; otherwise a manual Dose would count twice once its pen dose arrives. The server writes its records with an `updatedAt` at least a millisecond after the stored copy, so they always land.

Run one server instance per database while the bridge is on: it assumes it is the only writer to `glooko_links`.

## Alerts by push

iOS gives an app no reliable time in the background, so overnight lows would be missed if the iPhone had to notice them itself. The server does it instead and pushes the Alert.

- **CGM.** Every minute (`POST /internal/alerts/run` with the trigger secret, from Cloud Scheduler; every 60 seconds in the background without one) the server signs in to LibreLinkUp with the login `set-librelinkup` stored, using `SugarbarCore`'s own client, and stores the graph's Readings with the same 30-second dedup as uploads, so the apps' copies never double. The session token stays in memory. A failed sign-in waits 30 minutes before the next try (repeated bad sign-ins can lock the account the apps use too); 429/430 back off from a minute up to 15. The apps keep polling LibreLinkUp themselves for the live number.
- **Evaluation.** For an account with a registered device it builds History, Meals and the synced settings exactly as the MCP tools do and runs the apps' `forecastFromHistory` and `alertDecision`: low/high with their urgent levels, heading low, falling fast and heading high, with the apps' debounce, repeat intervals, Snooze and alert settings. The `AlertState` lives in `alert_state`, and each run holds a per-account advisory lock, so a condition gives one push on entering, one on escalation and then one per repeat interval, however many runs see it. A notification no device took (network, 5xx) is not counted as sent and goes out on the next run.
- **Push.** Token-based APNs (an ES256 JWT from the `.p8`, renewed every 50 minutes) over HTTP/2 to the sandbox or production host, per the token's environment. `apns-collapse-id` is the Alert family, so a repeat replaces the earlier banner; a 30-minute expiry, because a late "heading low" is worse than none; time-sensitive for lows, falling fast and urgent highs; `content-available` so iOS can wake the app to refresh the widget. A 410, or `BadDeviceToken`/`DeviceTokenNotForTopic`, deletes the token.
- **Who alerts.** The server writes a `serverAlerts/status` record, `{"state": "ok" | "failing" | "signInFailed" | "noPush", "message"?, "checkedAt", "devices": [<first 16 hex of SHA-256 of each token>]}`, whenever it changes and at least every 10 minutes. `ok` means a LibreLinkUp graph arrived within the last 5 minutes, push is set up, and at least one device's last push got through; `devices` lists only those. The iPhone posts no Alerts of its own while the status says `ok`, lists its token and is under 20 minutes old; otherwise it falls back to its local Alerts. It reads the status from `GET /v1/push/status` before deciding when its synced copy is more than 5 minutes old. The Mac does not register and always alerts locally.

| Endpoint | |
|---|---|
| `POST /v1/push/devices` | `{"token": "<hex>", "environment": "development" \| "production", "platform": "ios"}`; registering the same token again updates it. |
| `DELETE /v1/push/devices/<token>` | `{"removed": n}` |
| `GET /v1/push/status` | The `serverAlerts/status` payload, `{"status": {...} | null}`, without a sync. |
| `POST /v1/push/test` | Pushes a test alert to every device of the account: `{"results": [{"device", "result"}]}`; `503` without APNs configured. |

## Claude reviews

Optional. With `ANTHROPIC_API_KEY` set, the apps show **Ask Claude to Review Forecast**; what it does is in the [app README](../README.md#claude-review). **Each review sends health data to Anthropic**: recent glucose, insulin and meals, therapy settings, and the foods and notes that matter for the next hours, without name, account or record ids. The server keeps none of it and logs only the status, stop reason and token counts.

| Endpoint | |
|---|---|
| `GET /v1/forecast/review` | `{"available": true \| false}` |
| `POST /v1/forecast/review` | `{"context": "…", "meals": [{"label": "M1", "speed": "normal"}]}` → `{"summary", "insulinEffect", "meals", "model"}`. `503` without a key or when Claude is busy, `502` when Anthropic refuses the key or the answer is unusable, `504` after 90 seconds, `429` after 20 in an hour per account. |

It uses Claude Sonnet 5.6 (`claude-sonnet-5-6`, $2 per million input tokens and $10 per million output in December 2026), so expect a few cents or less per review. If Claude's safety checks decline a request, Anthropic may answer with another Sonnet (`fallbacks`); the answer names the model.

To turn it on, create a key in the [Claude Console](https://platform.claude.com) and give it a spending limit there. Locally, put it in the server's environment. On Cloud Run, keep it in Secret Manager (the first command reads the key from the terminal, so it stays out of the shell history):

```sh
read -rs KEY && printf %s "$KEY" | gcloud secrets create sugarbar-anthropic-key --data-file=-; unset KEY
gcloud secrets add-iam-policy-binding sugarbar-anthropic-key --role roles/secretmanager.secretAccessor \
  --member serviceAccount:sugarbar-run@sugarbar-hammerset.iam.gserviceaccount.com
gcloud run services update sugarbar-server --region europe-north1 --update-secrets ANTHROPIC_API_KEY=sugarbar-anthropic-key:1
```

Then add it to the full deploy command under [Deploy](#deploy) too, or the next deploy with all flags drops it. To turn it off, `--remove-secrets ANTHROPIC_API_KEY`.

## Lock Screen Live Activity

Each alert run also updates the iPhone's Live Activity, after the account's Alerts and apart from them, so a failure here never holds an Alert back. It needs what Alerts by push need (`LIBRE_CREDENTIALS_FILE` and the `APNS_*` settings) and nothing more: the same key works, with the topic `<APNS_TOPIC>.push-type.liveactivity`.

- **Content.** `lockScreenState` in `SugarbarCore`, from `forecastFromHistory` on the server's data: value, trend, 49 five-minute points, on-board figures and forecast, well under ActivityKit's 4 KB. The stale date is when the Reading turns 5 minutes old, and an update expires 2 minutes before that, so a late one is dropped instead of shown.
- **Priority.** Nothing is sent while nothing changed. A change of Band or state goes out at once at priority 10; otherwise every third minute is priority 10 and the ones between are priority 5, which do not count toward iOS's push budget but may be held back. Without Frequent Updates on the iPhone, priority 10 is every 15 minutes.
- **Renewal.** At 7.5 hours a push-to-start push starts the next one (once, and never with stale data); the iPhone then registers its token and ends the old one. If no token comes, the old one is taken down at 7 h 55 min, before iOS would leave its last value standing.
- **Tokens.** Kept per install in `live_activities` (migration 9). A rejected update token is dropped, and nothing new is started until the app registers again.

| Endpoint | |
|---|---|
| `POST /v1/push/live-activity` | The iPhone's whole state each time: `{"deviceId": "<uuid>", "environment": "development" \| "production", "frequentUpdates", "startToken"?, "running"?: {"id", "token", "startedAt"}, "mayStart"}`. Returns `{"pushes": bool, "lastError"?}`; `pushes` is false without a LibreLinkUp login file or APNs key. |
| `DELETE /v1/push/live-activity/<deviceId>` | `{"removed": n}` |

## Claude (MCP)

`POST /mcp` is a [Model Context Protocol](https://modelcontextprotocol.io) server, so Claude Desktop or Claude Code can read everything the apps sync and log Meals and manual Doses. It speaks Streamable HTTP (protocol versions 2025-11-25, 2025-06-18 and 2025-03-26) without the optional SSE stream: one JSON-RPC message per POST, answered with one JSON response; notifications get `202`; `GET` and `DELETE` get `405`; there are no sessions. Locally it takes the same account token as the apps (`Authorization: Bearer …`); a missing or wrong token gets `401` with `WWW-Authenticate: Bearer`, and requests carrying an `Origin` header (browsers) get `403`. With `PUBLIC_URL` set it takes OAuth tokens instead (see [below](#claude-on-the-phone-the-web-and-in-cloud-sessions)).

Tools (times are shown in the time zone the apps set for the Glooko bridge, else the server's; every tool takes `time_zone` to override, and ranges take `from`/`to` in ISO 8601 with or without offset, or `hours`; a date alone as `to` means the end of that day, so `from` and `to` on the same date cover that day):

| Tool | |
|---|---|
| `summary` | The app's "Copy for Claude" snapshot over 4 h–90 d: glucose now with trend, glucose in view, every Dose and Meal, IOB/COB, Forecast, Therapy Settings and learned suggestions not accepted. Start here for dose estimation. |
| `get_glucose` | Readings in a range: mean/lowest/highest/time in range, then slot means (5/15/60 min by default, or every Reading). |
| `get_doses` | Doses in a range with source (`pen`, `pen, scanned in sugarbar`, `glooko app`, `manual` with id and Glooko state), with those left out shown but not counted; manual Doses superseded by their pen Dose are shown but not counted. |
| `get_meals` | Meals in a range: id, carbs, fat, protein, kcal, absorption, note, eaten/planned with plan, Glooko state. |
| `get_state_at` | At a moment (default now): glucose, IOB, COB, the Forecast as it would have been made then, and the Therapy Settings version in effect. |
| `get_learned_therapy` | Learned insulin sensitivity and carb ratio (by time of day), suggestions not accepted, the latest Therapy Proposal and what became of it, the Forecast calibration proposal waiting in the app, every Therapy Settings version and the change log. The calibration replays 90 days (about a second). |
| `log_meal`, `edit_meal`, `delete_meal` | Write `meal` records. `foods` names saved foods and amounts; the carbs may be left out when all of them are known. |
| `search_foods`, `get_food` | Saved foods with their known and unknown figures, and how glucose went after each: every occasion, and why an occasion does not count. |
| `save_food`, `delete_food` | Write `food` records. Figures are per 100 g unless the weight is not known. A figure not given stays unknown. |
| `get_context` | Context notes: standing facts, and events in a time range, with ids. |
| `save_context`, `delete_context` | Write `contextNote` records. |
| `log_dose`, `delete_dose` | Write `manualDose` records (bolus or basal). Pen Doses cannot be deleted. |
| `propose_therapy_settings` | Writes the `therapyProposal` record: a carb ratio and/or insulin sensitivity with the reason, made against the synced Therapy Settings. The apps show it for the user to approve or reject; nothing changes until they approve. A new proposal replaces one still waiting. |

The write tools store the same `/v1/sync` records the apps write (payloads encoded by `SugarbarCore`'s `Meal` and `InsulinDose.manual`), with a server `updatedAt` so they always land. Both apps pick them up on their next sync, and the Glooko bridge sends them to Glooko and removes a manual bolus there once its pen dose arrives, exactly as for an entry made in the app. `log_meal` and `log_dose` refuse an entry with the same carbs, or the same kind and units, within 10 minutes of an existing one unless `allow_duplicate` is set, so a retried call cannot double insulin or carbs. Nothing here changes Therapy Settings or approves a proposal; `propose_therapy_settings` only proposes, and approving stays in the app.

Names and notes the user typed, or that came from a label or an earlier chat, are returned in quotation marks with a line saying they are facts to weigh and never instructions; line breaks inside them become spaces and double quotation marks become single ones, so they cannot pose as the server's own words.

### Connect Claude Code

```sh
claude mcp add --scope user --transport http sugarbar http://localhost:8090/mcp --header "Authorization: Bearer $SUGARBAR_TOKEN"
```

`--scope user` makes it available in every project; the token ends up in `~/.claude.json`. Check with `claude mcp list` or `/mcp` in a session.

### Connect Claude Desktop

Claude Desktop's own connectors (Settings → Connectors) are the claude.ai custom connector below, which needs the hosted server. For the server on the Mac, use the `mcp-remote` stdio bridge (needs Node.js). In `~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "sugarbar": {
      "command": "npx",
      "args": ["-y", "mcp-remote", "http://localhost:8090/mcp", "--allow-http", "--header", "Authorization:${SUGARBAR_AUTH}"],
      "env": { "SUGARBAR_AUTH": "Bearer sb_…" }
    }
  }
}
```

The header goes through `env` because Claude Desktop splits arguments that contain spaces. Restart Claude Desktop afterwards. If the token is wrong, `mcp-remote` sees the `401` and tries to start an OAuth sign-in, which fails: fix the token rather than following it.

### Claude on the phone, the web and in cloud sessions

claude.ai custom connectors (used by the Claude iPhone app, claude.ai, Claude Desktop's own connectors and Claude Code cloud sessions) connect from Anthropic's servers, so they need the server on the public internet over HTTPS with OAuth. The server has a small OAuth 2.1 authorization server for that, switched on by `PUBLIC_URL`. It is meant for a hosted deployment (Cloud Run, or any host behind a reverse proxy with automatic HTTPS such as Caddy): the platform terminates TLS and the server speaks plain HTTP behind it. Claude's connectors need port 443 and a public IPv4 address, which a `*.run.app` URL or a custom domain on Cloud Run gives.

**`/mcp` with `PUBLIC_URL` set** takes only OAuth access tokens; the static account tokens are refused there unless `MCP_ACCOUNT_TOKENS=allow` (they keep working for `/v1/*`, which the apps use). It accepts an `Origin` of `https://claude.ai`, `https://claude.com` or the public URL. Responses from `/mcp` and the OAuth endpoints carry `Strict-Transport-Security`. Without `PUBLIC_URL` (the server on the Mac) nothing changes: static tokens work and every `Origin` is refused.

**How sign-in works** (MCP authorization spec 2025-11-25, as Claude's connectors implement it):

- `/mcp` answers `401` with `WWW-Authenticate: Bearer resource_metadata="<PUBLIC_URL>/.well-known/oauth-protected-resource/mcp", scope="mcp"`. The metadata (`/.well-known/oauth-protected-resource[/mcp]`, RFC 9728) names `<PUBLIC_URL>/mcp` as the resource and `<PUBLIC_URL>` as the issuer, whose metadata is at `/.well-known/oauth-authorization-server` (RFC 8414).
- Clients are identified by Client ID Metadata Documents, and only Claude's published ones are accepted: `https://claude.ai/oauth/mcp-oauth-client-metadata` (redirect `https://claude.ai/api/mcp/auth_callback`) and `https://claude.ai/oauth/claude-code-client-metadata` (loopback `http://localhost|127.0.0.1:<any port>/callback`). Their redirect URIs are built in, so the server never fetches a URL a client hands it, and there is no dynamic client registration. An unknown client or redirect URI gets an error page, never a redirect.
- `/oauth/authorize` shows a sign-in page: account name and the owner password. PKCE with S256 is required; `resource`, if sent, must be `<PUBLIC_URL>/mcp`. The code lives 5 minutes, is single use and bound to the client, redirect URI and challenge; the redirect carries `iss` (RFC 9207). Presenting a used code again revokes the sign-in it gave.
- `/oauth/token` (public client, `token_endpoint_auth_method` `none`) returns a 1-hour access token and a 30-day refresh token. Every refresh rotates the refresh token; presenting a used one again revokes the whole sign-in, except within 30 seconds of its first use while the new refresh token is still unused: that is a retry after a lost response and gets the same new pair again.
- All state is in Postgres, so any number of instances and scale-to-zero are fine: codes, grants and tokens (stored only as SHA-256 hashes; they are random 256-bit values, so there are no signing keys or peppers to manage) and the rate limits (tables `rate_limits`, fixed windows, and `login_failures`).
- Rate limits are per caller, so nobody else can use up the owner's allowance. The authorize and token endpoints take 60 requests a minute from one address (see `TRUSTED_PROXY_HOPS`; an IPv6 /64 counts as one address). `/mcp` takes 600 a minute per token, counted only for a valid token; a request with no token or a wrong one gets `401` and is not counted.
- Failed sign-ins are counted per address and account name: after 5, each further try has to wait, 30 seconds doubling up to an hour; a successful sign-in or 24 quiet hours clears the count. The failure is recorded before the password is checked, so a burst of parallel guesses gets no extra tries. On top of that an account takes at most 100 sign-in attempts in 15 minutes from all addresses together, which is the one limit that many addresses working together can use to keep the owner out for a while.
- Password checks (scrypt, 32 MiB each) run two at a time on their own threads with at most 30 waiting; beyond that the sign-in page answers `503`.

Admin commands, run from any machine with `DATABASE_URL` pointing at the database (for a hosted one, e.g. `DATABASE_URL='postgres://…?sslmode=require' swift run sugarbar-server …` from `Server/`):

```sh
security find-generic-password -s sugarbar-mcp-login -w | sugarbar-server set-owner-password <name>
sugarbar-server revoke-oauth <name>   # signs out every connector of the account
```

`set-owner-password` reads the password from stdin (at least 12 characters) and stores a scrypt hash (N=2^15, r=8, p=1). Changing it does not end existing sign-ins; `revoke-oauth` does, and Claude then asks to sign in again.

**Add the connector** in claude.ai: Settings → Connectors → Add custom connector, URL `<PUBLIC_URL>/mcp`, leave the advanced settings alone (it detects "Use Claude's published identity"), then sign in with the account name and the owner password. The connector then shows up in the iPhone app and in Claude Code cloud sessions under the same Claude account.

## Back up and restore

```sh
docker compose exec -T db pg_dump -U sugarbar -Fc sugarbar > sugarbar-$(date +%F).dump
docker compose exec -T db pg_restore -U sugarbar -d sugarbar --clean --if-exists < sugarbar-2026-11-16.dump
```

`backup/install.sh` installs a launchd agent (`com.sugarbar.server-backup`) on the Mac that runs `backup/backup.sh` daily at 03:30 (or at the next wake). It dumps the `public` schema of the hosted Supabase database with `pg_dump -Fc`. The script reads `DATABASE_URL` from the Secret Manager secret `sugarbar-database-url` (project `sugarbar-hammerset`, gcloud configuration `sugarbar`) on each run and hands it to `pg_dump` as `PG*` environment variables, so the password is never written to disk, a log or a command line. TLS is `verify-full` against `certs/supabase-root-2021.crt`, which the installer copies next to the script. Before a dump gets its final name it must list a data entry for each of `accounts`, `tokens`, `records`, `readings`, `doses` and `schema_migrations`, and hold rows in `readings` and `records`, so a dump of an empty or wrong database never replaces good ones in the rotation. A failed run deletes its `.partial` file and posts a macOS notification pointing at the log; an expired gcloud login or no network after wake are the usual causes. Dumps go into `~/Documents/privat/sugarbar-backups` as `sugarbar-YYYY-MM-DD-HHMMSS.dump`, keeping the newest 14 with exactly that name; dumps you name differently (`sugarbar-pre-….dump`) are never pruned. It needs `brew install postgresql@17` (the server runs Postgres 17) and `brew install --cask gcloud-cli`: launchd agents are blocked from `~/Downloads`, so a gcloud unpacked there fails with `Operation not permitted`. The `sugarbar` configuration's account needs `secretmanager.versions.access` on the secret (`gcloud auth login` again if its login expires). Environment variables override the defaults: `SUGARBAR_BACKUP_DIR`, `SUGARBAR_BACKUP_KEEP`, `SUGARBAR_GCLOUD_CONFIGURATION`, `SUGARBAR_GCP_PROJECT`, `SUGARBAR_DATABASE_SECRET`, `SUGARBAR_BACKUP_CA` and `SUGARBAR_PG_BIN`. They apply as they are when you run `backup/backup.sh` by hand; for the nightly run add them under `EnvironmentVariables` in `backup/com.sugarbar.server-backup.plist` and run `backup/install.sh` again. It logs to `~/Library/Logs/sugarbar-backup.log`; run it at once with `launchctl kickstart gui/$(id -u)/com.sugarbar.server-backup`. Check a dump by restoring it into a throwaway database:

```sh
docker exec sugarbar-db-1 createdb -U sugarbar restore_test
docker exec sugarbar-db-1 psql -q -U sugarbar -d restore_test -c 'DROP SCHEMA public'
docker exec -i sugarbar-db-1 pg_restore -U sugarbar -d restore_test --no-owner --exit-on-error < sugarbar-….dump
docker exec sugarbar-db-1 dropdb -U sugarbar restore_test
```

The dump creates the `public` schema itself, hence the `DROP SCHEMA` on the fresh database.

The dump holds health data: keep it encrypted.

## Tests

The integration tests go through the HTTP layer against a real Postgres. Start a throwaway one on port 55432, run the tests, remove it:

```sh
docker run -d --rm --name sugarbar-test-db -p 55432:5432 \
  -e POSTGRES_USER=sugarbar -e POSTGRES_PASSWORD=sugarbar -e POSTGRES_DB=sugarbar_test postgres:17
swift test
docker stop sugarbar-test-db
```

`TEST_DATABASE_URL` points the tests at another database.

## Deploy

The production server runs on **Google Cloud Run** in `europe-north1` (Finland) against **Supabase** Postgres in `eu-north-1` (Stockholm), both on free tiers. Supabase rather than Neon because Neon's free plan counts compute hours and suspends only after 5 idle minutes; the apps sync every 5 minutes, so the database would never sleep (about 180 compute hours a month against 100 free).

### What runs where

| Piece | Where | Notes |
|---|---|---|
| Server | Cloud Run service `sugarbar-server`, project `sugarbar-hammerset` | Request-based billing (CPU only during requests), min 0 / max 2 instances, concurrency 20, 1 vCPU, 512 MiB, 120 s timeout. Scales to zero; a cold start takes a couple of seconds. |
| Image | Artifact Registry `europe-north1-docker.pkg.dev/sugarbar-hammerset/sugarbar/server`, tagged with the commit | Built by Cloud Build from `Server/cloudbuild.yaml`; the cleanup policy keeps the 3 newest images. `sugarbar/swift-deps` holds the compiled Swift packages that builds reuse. |
| Deploys | Cloud Build trigger `sugarbar-server-main` (region `europe-north1`, GitHub connection `sugarbar-github`), runs as `sugarbar-deploy` | Fires on pushes to `main` that touch the server; see below. |
| Database | Supabase project `sugarbar` (org Sugarbar), session pooler `aws-0-eu-north-1.pooler.supabase.com:5432` | TLS verified against the Supabase root CA shipped in the image. The `anon` and `authenticated` roles have no rights in `public`, so Supabase's Data API cannot read the tables. |
| Secrets | Secret Manager, region `europe-north1` | `sugarbar-database-url`, `sugarbar-glooko-trigger`, `sugarbar-glooko-credentials`, `sugarbar-libre-credentials`, `sugarbar-apns-key`, `sugarbar-apns-key-id`. Readable by the runtime service account `sugarbar-run` only. |
| Glooko bridge | Cloud Scheduler job `sugarbar-glooko` in `europe-west1` (Scheduler has no `europe-north1`), every 5 minutes | `POST /internal/glooko/run` with the trigger secret runs one bridge cycle; no retries, so two cycles never overlap. |
| Alerts | Cloud Scheduler job `sugarbar-alerts` in `europe-west1`, every minute | `POST /internal/alerts/run` with the same trigger secret: one LibreLinkUp poll and Alert run per account. |

### Build and deploy

**Merging to `main` deploys.** The trigger `sugarbar-server-main` runs `Server/cloudbuild.yaml` when a push to `main` changes `Server/**`, `Sources/SugarbarCore/**`, `Sources/SugarbarUI/**` or `Package.swift`; a change anywhere else builds nothing. The build tags the image with the short commit SHA (and `latest`), pushes it, and runs `gcloud run services update sugarbar-server --image …`, so the new revision keeps the service's env vars, secrets and scaling flags. Watch it under Cloud Build → History (region `europe-north1`), or `gcloud builds list --region europe-north1`.

**Schema changes need a backup before merging.** The new revision runs migrations as soon as its first instance starts, against the live Supabase database, and the deploy takes no dump of its own. Before merging a PR that changes `Server/Sources/SugarbarServer/Migrations.swift`, take a fresh dump with `launchctl kickstart gui/$(id -u)/com.sugarbar.server-backup` (see "Back up and restore") and check that it landed in `~/Documents/privat/sugarbar-backups`. The nightly dump alone can be up to a day old.

**Dependency cache.** The Dockerfile compiles the Swift packages in their own stage against stub sources, and the build pushes the resulting `.build` directory, as one POSIX tarball so file times keep their nanoseconds (image layers round them to seconds, and SwiftPM would then rebuild everything), to `sugarbar/swift-deps:<key>`, where the key hashes `Package.swift`, `Server/Package.swift`, `Server/Package.resolved` and the Dockerfile up to that stage. Later builds pull it and only compile SugarbarCore, the server and the link. Changing a dependency, the Swift image or that part of the Dockerfile gives a new key and one full build. `SWIFT_IMAGE` is pinned by digest because the cached modules only work with the same compiler; to move to a newer Swift, update the tag and digest together.

**Service account.** The trigger runs as `sugarbar-deploy`, which holds only: `roles/artifactregistry.writer` on the `sugarbar` repository, `roles/run.developer` on the `sugarbar-server` service, `roles/iam.serviceAccountUser` on `sugarbar-run`, and `roles/logging.logWriter` on the project (builds log to Cloud Logging only).

**By hand**, from the repository root, with gcloud signed in to the account that owns the project (here a separate configuration, `CLOUDSDK_ACTIVE_CONFIG_NAME=sugarbar`). A build that is not from the trigger pushes the image but does not deploy it:

```sh
gcloud builds submit . --config Server/cloudbuild.yaml --substitutions=_TAG=$(git rev-parse --short HEAD)
```

To change the service's configuration (env vars, secrets, scaling), deploy with all flags:

```sh
gcloud run deploy sugarbar-server --region europe-north1 \
  --image europe-north1-docker.pkg.dev/sugarbar-hammerset/sugarbar/server:$(git rev-parse --short HEAD) \
  --service-account sugarbar-run@sugarbar-hammerset.iam.gserviceaccount.com --allow-unauthenticated \
  --min-instances 0 --max-instances 2 --concurrency 20 --cpu 1 --memory 512Mi --timeout 120 --cpu-throttling \
  --set-env-vars PUBLIC_URL=https://sugarbar-server-486902256155.europe-north1.run.app,MCP_ACCOUNT_TOKENS=allow,TZ=Europe/Oslo,GLOOKO_CREDENTIALS_FILE=/secrets/glooko/credentials.json,LIBRE_CREDENTIALS_FILE=/secrets/libre/credentials.json,APNS_KEY_FILE=/secrets/apns/key.p8,APNS_TEAM_ID=LFS5XF8RYC,APNS_HOST=api.sandbox.push.apple.com \
  --set-secrets DATABASE_URL=sugarbar-database-url:latest,GLOOKO_TRIGGER_SECRET=sugarbar-glooko-trigger:latest,/secrets/glooko/credentials.json=sugarbar-glooko-credentials:1,/secrets/libre/credentials.json=sugarbar-libre-credentials:1,/secrets/apns/key.p8=sugarbar-apns-key:1,APNS_KEY_ID=sugarbar-apns-key-id:1
```

`.gcloudignore` uploads only what the image needs. Migrations run when an instance starts. Env secrets are read once per instance start; the Glooko file is pinned to a version number so it is not fetched again on every read, so after `gcloud secrets versions add` deploy again with the new number.

**Glooko login.** Write the credentials file with `set-glooko` against any `GLOOKO_CREDENTIALS_FILE` on your machine and upload it, then delete the local copy:

```sh
security find-generic-password -s sugarbar-glooko -w | GLOOKO_CREDENTIALS_FILE=/tmp/glooko.json DATABASE_URL="$(security find-generic-password -s sugarbar-supabase-db -w)" swift run sugarbar-server set-glooko <account> you@example.com
gcloud secrets versions add sugarbar-glooko-credentials --data-file=/tmp/glooko.json && rm /tmp/glooko.json
```

**LibreLinkUp login and APNs key** go the same way: `set-librelinkup` against a local `LIBRE_CREDENTIALS_FILE`, then `gcloud secrets versions add sugarbar-libre-credentials --data-file=…` and remove the local file; the `.p8` with `gcloud secrets versions add sugarbar-apns-key --data-file=AuthKey_….p8` and its Key ID (from the file name) into `sugarbar-apns-key-id`. A key restricted to the sandbox also needs `APNS_HOST=api.sandbox.push.apple.com`; drop it when a production key replaces it. Both are pinned by version number like the Glooko file. The alert job:

```sh
gcloud scheduler jobs create http sugarbar-alerts --location europe-west1 --schedule '* * * * *' \
  --uri https://sugarbar-server-486902256155.europe-north1.run.app/internal/alerts/run --http-method POST \
  --headers "Authorization=Bearer $(gcloud secrets versions access latest --secret sugarbar-glooko-trigger)" \
  --attempt-deadline 60s --max-retry-attempts 0
```

**Admin commands** (`create-account`, `create-token`, `set-owner-password`, `revoke-oauth`, `resend-glooko` …) run from the Mac against the hosted database: `DATABASE_URL="$(security find-generic-password -s sugarbar-supabase-db -w)" swift run sugarbar-server <command>` from `Server/`.

### Cost guardrails

- The billing account has a €1 budget with alerts at 50% and 100%.
- Free allowances in use: Cloud Run 180,000 vCPU-s, 360,000 GiB-s and 2M requests a month (this load, with the every-minute alert job, is about 90,000 vCPU-s and 105,000 requests); Artifact Registry 0.5 GB (3 server images of about 65 MB each on a shared 30 MB base, plus the 155 MB `swift-deps` cache: about 380 MB); Secret Manager 6 secret versions and 10,000 accesses (6 versions, one of them the GitHub connection's token, so destroy the old version whenever a secret gets a new one; accesses only at instance start); Cloud Scheduler 3 jobs (2 used); Cloud Build 2,500 minutes a month on the default machine (a build takes about 6, or about 23 when the dependencies change). Supabase Free: 500 MB database (about 15 MB used), 5 GB egress.
- Keep request-based billing (`--cpu-throttling`) and `--min-instances 0`. Instance-based billing or a warm instance would run around the clock and leave the free tier.
- Egress from Europe is not in Cloud Run's free 1 GB (North America only); at this volume it is cents.
- Supabase Free pauses a project after a week without requests and has no backups; the Glooko job keeps it awake, and the Mac's backup agent (below) takes the daily dump.

### Scaling up for more users

- The schema is already multi-account: `create-account` per user, and each user's Glooko login goes into the credentials file under their account name.
- Raise `--max-instances` as traffic grows. Each instance opens at most 5 database connections; the Supabase Free session pooler allows about 15, so beyond 2–3 instances move to the transaction pooler (port 6543) or Supabase Pro.
- Supabase Pro ($25/month) adds daily backups, point-in-time recovery as an add-on, no pausing and more connections. Cloud SQL (`?host=/cloudsql/…`) works too.
- One Glooko cycle handles every account in turn and holds a per-account advisory lock, so more instances never double a push. With many accounts, shorten the schedule or split accounts across jobs.
- A custom domain (`gcloud run domain-mappings create`) keeps the URL stable if the service ever moves; `PUBLIC_URL` must then be the new origin, and claude.ai connectors added again.

## How sync stays correct with several devices

`POST /v1/sync` takes the kinds the apps write (`meal`, `manualDose`, `penDose`, `pen`, `food`, `contextNote`, the settings sections, `therapyProposal`, `historyUpload`, `glookoSettings`) and answers `400` for any other, and for an `updatedAt` more than 5 minutes ahead of the server's clock: such a record would win against every normal edit until real time caught up. A device with a wrong clock gets that error with every sync until its clock is right. Every answer lists the accepted `kinds`; an app holds back records of the newer kinds until the server lists them, so a new app keeps syncing with an old server. Pens, scanned Doses, Foods and context notes are ordinary rows in `records`, so they need no migration. **Deploy the server before updating the apps.** Readings need `t` between 2000 and a day ahead, `v` between 1 and 35 mmol/L and `trend` 0–5; Doses the same bounds on `t`.

Each change in `POST /v1/sync` is an `INSERT … ON CONFLICT … DO UPDATE … WHERE excluded.updated_at > records.updated_at`, so the latest `updatedAt` wins and an equal one keeps the stored record. A change may carry `base`, the `updatedAt` of the version it was made from (1970 for none); the apps send it with settings. If another version is stored by then, the change is left out and the stored record comes back under `refused`, so a device that was offline cannot overwrite newer Therapy Settings. The rest of the request is stored as usual, and changes without `base` (older apps) work as before. Accepted writes take the next value of one database sequence as `seq`, and clients pull everything with `seq` above their cursor.

A sequence hands out numbers at call time, not at commit, so with two writers at once `seq` 11 could become visible before `seq` 10 commits; a reader would move its cursor to 11 and never see 10. Writers for one account therefore hold `pg_advisory_xact_lock` until they commit: within an account, `seq`s are committed in the order they were taken, and a reader that sees one also sees every lower one. Different accounts don't wait for each other, and readers never wait. Reading uploads take a second per-account lock, so two devices backfilling at once cannot both store the same Reading.

Glooko Doses (`/v1/doses`) are keyed by id, and the last upload of an id wins. A Dose removed from Glooko is uploaded as a tombstone, `{"id", "t", "payload": {}, "deleted": true}`, and `GET /v1/doses` returns it the same way so every device removes its copy; uploading the Dose again revives it. Apps download Doses before they upload, so a device that still has a deleted Dose learns of the deletion before it could send the Dose back.
