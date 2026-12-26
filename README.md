# sugarbar

A native macOS menu-bar app — and a minimal iOS companion app — that shows your FreeStyle Libre 3 glucose: latest value + trend, colour-coded against a 5-band reference scale, with a history graph in a click-through panel (macOS) or a full-screen reading (iOS).

Every poll is kept in a local history, so the graph goes back further than the ~12 hours LibreLinkUp returns: pick a range from 4 hours to 90 days, with time-in-range per band for the selected range on both platforms.

Reads from the unofficial **LibreLinkUp** API as a Follower. A LibreLinkUp account that receives a share from the phone running the Libre app is a prerequisite.

Optionally overlays insulin doses from a **Glooko** account — connected-pen boluses and manually logged basal, read by the [Sync Server](#sync) — as markers along the history graph, with per-range bolus/basal totals. Because a pen dose only reaches Glooko once the pen is scanned, a dose can also be **entered by hand** right after injecting (amount, bolus or basal, time, insulin name) on the iPhone's Trends screen or from the syringe button in the Mac panel; when the same dose later arrives from Glooko it replaces the hand-entered one. Before a bolus is saved while more than 2 u of insulin is still on board, or within 2 h of the previous bolus, the entry form shows a **stacking warning**: insulin on board, the previous bolus, how far that insulin is still expected to lower glucose and how far carbs still being absorbed will raise it (with your insulin sensitivity and carb ratio), current glucose and trend, and where glucose would end with the new dose added, in orange when that is below your low threshold, and a caution about correcting during a post-meal rise. Saving stays one tap (**Save Anyway**); both limits are under Dose Settings. Glooko also holds the LibreLink CGM stream, so the server's Glooko read backfills the history with the past 90 days of readings and doses, and keeps filling any gaps from times the app wasn't running. This rides Glooko's internal web API (no public API exists), so it's best-effort too.

On ranges up to 24 hours a blue **insulin activity** curve under the glucose line shows how hard your boluses are acting at each moment, in units per hour, and continues through the forecast. It uses the insulin peak and duration from your therapy settings, is scaled to the busiest moment shown, and does not count basal. Select a point on the graph to read the value.

Both apps can also log **meals** by hand: carbs, optionally fat and protein, a description, the absorption speed (fast, normal, slow/fatty) and the time. Recent meals can be edited or deleted. On the iPhone each eaten meal is also written to Apple Health as carbohydrates, plus fat, protein and energy when known (edits and deletes update the Health samples). On the Mac, **Log Meal** in the panel opens the same form in a window; Mac meals are not written to Apple Health. With [Sync](#sync) turned on, meals logged on one device appear on the other. Meals show as markers on the graph on both platforms.

**Foods and notes** (both apps, under Settings): save a food once with the nutrients you know, per 100 g as on the label, and add it to a meal next time by weight, or by portion when you have said what one weighs. Use per portion only when you don't know the weight, such as a restaurant dish. Weigh the food in the state the label means (dry or cooked pasta) and say which in its name. Figures you leave out stay unknown. Each food shows how glucose went after it before, with the occasions that do not count and why; see [Food responses](#food-responses). Notes hold events (illness, exercise, sensor trouble) and standing facts that help explain your glucose. Both sync, and Claude can read and write them over [MCP](Server/README.md#claude-mcp).

**Plan Meal** (both apps): before eating, enter the meal's carbs and get a **Suggested Dose**. The app computes the dose and shows every part: carbs ÷ carb ratio, plus (current glucose − target) ÷ insulin sensitivity, minus insulin on board, never below zero, capped at your maximum single dose and rounded down to the pen step. There is no suggestion without therapy settings, from a stale Reading, during sensor warm-up or at LO/HI, and when glucose is low the app says to treat the low first. You change any number, optionally split the dose, then **Log dose** (prefilled; for a split, the first part now and the rest shown as a reminder on the plan) or **Save as Plan**. At the table, **Eating Now** on the plan turns it into the eaten meal, where you log what was actually eaten. Target glucose, pen step (1 or 0.5 u) and maximum single dose are under **Dose Settings** (iPhone) and **Settings → Dose Suggestion** (Mac).

**Copy for Claude** (both apps): copies a text snapshot of the range shown on the chart, ready to paste into a Claude chat (claude.ai or the Claude app) and ask for help estimating a dose. See [Copy for Claude](#copy-for-claude). With [Sync](#sync) on, Claude Desktop or Claude Code can also read your data through the sync server's MCP endpoint (see [Server/README.md](Server/README.md)).

**Ask Claude to Review Forecast** (both apps, only with a sync server that has an Anthropic API key): on your tap, sends the next hours' relevant data to Claude, which may suggest a different absorption speed for a meal or a weaker or stronger insulin effect. The app draws the result as a second curve beside the default one, with the reasons. See [Claude review](#claude-review).

Optionally, both apps **sync** Meals, Doses, Readings and settings through a small server you host yourself, so what you log on the phone shows on the Mac and the other way round. Off unless you set it up; each device keeps working offline. See [Sync](#sync).

Both apps can optionally post **low/high alerts** as local notifications (off by default; see [Alerts](#alerts)).

A pure **forecast** module in the core predicts where glucose is heading, and where it settles, from recent readings, bolus doses and meals (Loop-style insulin activity curve, linear carb absorption per meal speed, short-term momentum from the CGM trend, and a retrospective correction of carb absorption). It needs your personal therapy settings — insulin sensitivity and carb ratio, entered under **Therapy Settings** on Mac or iPhone — and stays off until both are set. Once set, the graph continues the line dashed for the next 3 hours on the 4h–24h ranges, inside a shaded uncertainty range that widens with time and when the CGM trend disagrees with the model (then "Forecast uncertain: trend differs from model" shows too), insulin on board and carbs on board show next to the current reading, and alerts can warn early when glucose is heading low or high. The forecast itself is informational; the Suggested Dose under Plan Meal is a separate calculation.

Sensitivity and carb ratio drift from week to week, so the apps also **learn them from your History** and suggest updates ("Carb ratio looks closer to 1 u per 8 g (now 10), from 6 meals in the last 10 days") on the Trends screen, the Mac panel and the Therapy Settings screen, with Accept / Dismiss. Nothing changes until you accept. See [Learned Therapy Settings](#learned-therapy-settings).

The Forecast also **keeps score of itself**: each device logs what it predicted, the details area shows how far off it has been ("Forecast accuracy, last 14 days: ±0.9 mmol/L at 30 min, ±1.6 at 60 min; 5 of 6 low warnings right", tap for the breakdown), and replaying past Forecasts suggests better insulin timing, per-speed meal absorption times and forecast tuning ("Your insulin seems to peak around 60 min, not 75 min, from 21 corrections in the last 28 days"), through the same Accept / Dismiss. See [Forecast feedback](#forecast-feedback).

> Not a medical device. For informational use only. See `CONTEXT.md` for the domain language; roadmap and design decisions live in [GitHub issues](https://github.com/Hammerset/sugarbar/issues) (decisions are labelled `decision`).

## Requirements

- macOS 15 (Sequoia) or later; iOS 26 or later for the iPhone app
- Xcode 26+ (the apps build as Xcode targets). Check with `xcodebuild -version`.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`. The `Sugarbar.xcodeproj` is generated from `project.yml` and is **not** committed.
- A LibreLinkUp account already sharing data from a Primary phone.

## Build

The macOS and iOS apps are Xcode targets; `SugarbarCore`/`SugarbarUI` stay a SwiftPM package that both app targets (and, later, the widget) consume.

```sh
xcodegen generate        # writes Sugarbar.xcodeproj from project.yml
open Sugarbar.xcodeproj   # then build & run the Sugarbar (macOS) or SugarbarIOS scheme
```

The shared core builds and tests on its own with plain SwiftPM — no Xcode project needed (this is what CI runs):

```sh
swift build   # builds SugarbarCore
swift test    # runs the core's tests
```

## Run

The app launches as a menu-bar agent (no Dock icon). A colour-coded glucose number appears in the menu bar; click it for the history panel and **Settings**.

### From source (development)

Open `Sugarbar.xcodeproj` in Xcode (after `xcodegen generate`) and run the **Sugarbar** scheme.

Open **Settings** from the panel and sign in with your LibreLinkUp email + password — they're stored in the Keychain, so you only do this once. Insulin doses from Glooko arrive through [Sync](#sync): the apps never sign in to Glooko, the Sync Server does, with a login set there (`sugarbar-server set-glooko`, on Cloud Run the Glooko credentials secret; see [Server/README.md](Server/README.md#glooko-bridge)).

For a quick start without the UI, you can pass credentials inline. Environment variables take precedence over the Keychain — set them in the **Sugarbar** scheme's Run arguments in Xcode, or build a packaged app and run its binary directly:

```sh
packaging/package.sh
SUGARBAR_LIBRE_EMAIL="you@example.com" \
SUGARBAR_LIBRE_PASSWORD="your-librelinkup-password" \
dist/Sugarbar.app/Contents/MacOS/Sugarbar
```

### As a packaged app (recommended)

```sh
packaging/package.sh
```

Generates the project, builds a release binary, and wraps it in a `Sugarbar.app` (with the app icon, App Group and Keychain entitlements) under `dist/`, signed with the owner's Apple Development team through Automatic signing (team `LFS5XF8RYC` in `project.yml`; building it on another account means changing that team). The team signature stays the same across rebuilds, so the app reads its Keychain items without asking for the login password; it keeps the LibreLinkUp sign-in and sync token in the data-protection keychain, and copies them over once from the login keychain where builds before team signing kept them. It's for personal use — not notarized, not for distribution. Install it so launch-at-login sticks:

```sh
cp -R dist/Sugarbar.app /Applications/
```

Then open it, click the menu-bar item, open **Settings**, and sign in. The launch-at-login toggle only works from the packaged app.

If no credentials are set, the bar shows `—` and the panel reads *"Open Settings to sign in"*.

### iOS app

Open `Sugarbar.xcodeproj` (after `xcodegen generate`) and run the **SugarbarIOS** scheme on a simulator or device.

The iOS app and widget sign automatically with the owner's paid team (`DEVELOPMENT_TEAM` in `project.yml`); to build with another team, change it there (or in Signing & Capabilities). A free personal team works too, but its provisioning expires after 7 days.

To install on a physical device, either pick the iPhone as the run destination in Xcode and run, or build and install from the command line:

```sh
xcodegen generate
xcodebuild -project Sugarbar.xcodeproj -scheme SugarbarIOS -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath .build/ios \
  -allowProvisioningUpdates build
xcrun devicectl list devices    # find the iPhone's identifier
xcrun devicectl device install app --device <udid> .build/ios/Build/Products/Debug-iphoneos/Sugarbar.app
```

To log meals, tap **Log Meal** on the Trends screen. The first meal save asks for Apple Health write access.

The app polls continuously while in the foreground; it signs in with its own LibreLinkUp credentials (Keychain is app-private, per target) and, on each successful poll, writes the shared App Group snapshot and asks WidgetKit to reload, feeding the Home Screen / Lock Screen widget. In the background it also registers a `BGAppRefreshTask` to top up the snapshot between foreground sessions — iOS gives no guaranteed cadence for this, so treat it as a best-effort bonus, not a reliable refresh (see #27, #31).

#### Lock Screen

**Settings → Lock Screen → Show on the Lock Screen** (off by default, needs [Sync](#sync)) keeps a Live Activity on the Lock Screen and in the Dynamic Island: the value with its trend arrow, insulin and carbs on board, the last 4 hours and the 3-hour forecast. The app updates it while open; the rest of the time the Sync Server pushes to it every minute there is a new Reading ([how](Server/README.md#lock-screen-live-activity)). iOS decides when a push is shown.

- **Old data.** From 5 minutes the value turns grey, the arrow, on-board figures and forecast go, and "No Recent Data" shows with the age. The phone does this itself when pushes stop. iOS marks a Live Activity stale no sooner than 2 minutes after an update (seen in the iOS 27.3 Simulator), so an update whose Reading is already over 3 minutes old is drawn grey at once.
- **8 hours.** iOS ends a Live Activity after 8 hours. The server starts the next one after 7.5, which iOS announces with a banner; opening the app restarts one older than 2 hours without a banner.
- **Swiped away**, it stays away until the app is opened. **Force-quit**, the app cannot hand over the next one's push token, so after a renewal it stops updating, and goes grey, until the app is opened.
- In the iOS Settings app, **Live Activities** and **Frequent Updates** have to be on for Sugarbar. Without Frequent Updates the server spends its push budget more slowly and the card is often out of date.

The rectangular Lock Screen widget shows the same things in one colour, but it only changes when the app runs. WidgetKit's own push updates are not used: iOS gives them a small daily budget and no promised timing.

To see it with made-up glucose, launch a Debug build in the Simulator with `-lockScreenDemo live` (or `stale`, `soonStale`, `low`, `noForecast`, `warmUp`).

The poll interval is fixed at one minute on iOS and has no setting: iOS decides when background refreshes run, so a setting would promise a cadence the phone can't keep.

## Alerts

Off by default. Turn them on in **Settings → Alerts** (Mac) or the bell button on the Trends screen (iOS); the first time asks for notification permission. Lows (urgent low and low) are on once alerts are enabled; highs are opt-in per level.

- An alert fires when a fresh Reading enters an enabled Band, and again when it moves from low to urgent low (or high to urgent high).
- While glucose stays out of range it repeats every 20 min for lows and 60 min for highs (adjustable). Coming back into range resets it and withdraws the delivered notification.
- No alert on a stale Reading or during sensor warm-up; a gap in data neither alerts nor counts as back in range.
- **Early warnings** use the forecast (so they need Therapy Settings): *heading low* fires when it predicts crossing the low threshold within 30 minutes (on once alerts are enabled), *heading high* within 60 minutes (off by default); both lead times are adjustable from 10 to 120 minutes. They debounce, repeat and snooze like the threshold alerts, in their own families, and stay quiet while glucose is already low (or high). Once warned, a warning stays on while the predicted crossing is within twice the lead time, so a crossing hovering at the edge does not re-alert every poll.
- **Falling fast** (on once alerts are enabled): when the CGM trend is falling and the forecast, which follows that trend for its first half hour, goes under 4.5 mmol/L within 20 minutes, it notifies "Falling fast: projected under 4.5 within 20 min". Threshold (3.9–7.0) and window (10–45 min) are adjustable. Its own family (`forecast.fallingFast`), repeating at the low repeat interval, time-sensitive on iOS, and silenced by Snooze.
- **Snooze for 1 hour** silences everything until it expires.

Alerts are evaluated after each poll, so they are only as timely as polling: on iOS that means while the app is open plus the best-effort background refresh, which iOS may delay or skip for hours. Keep the Libre app's own alarms on. Alert settings are stored with each device's other settings and follow you across Mac and phone only through [Sync](#sync); each app keeps its own record of what it has already alerted on.

On iOS, lows, heading-low warnings and urgent levels use the time-sensitive interruption level so they can break through a Focus. That needs the **Time Sensitive Notifications** capability on the app's identifier: with Automatic signing, add it under Signing & Capabilities (the entitlement is already in `SugarbarIOS.entitlements`). The Mac app posts at the default level.

## Learned Therapy Settings

`estimateTherapy` in `SugarbarCore/TherapyEstimator.swift` reads the last 28 days of History and logged Meals and looks for clean **Episodes**, using the same insulin action curve and carb model as the Forecast:

- **Correction Episode**: a Bolus (or Boluses within 45 minutes) with no Meal, starting at or above the high threshold. Gives sensitivity directly: glucose drop ÷ insulin that acted.
- **Meal Episode**: logged Meal(s) with their Bolus within 45 minutes. With a sensitivity, glucose change = carbs × sensitivity ÷ ratio − acted insulin × sensitivity gives the carb ratio.
- The window runs from the first event until the carbs are absorbed and at most 15% of the Episode's insulin is still to act (at least 3 h, about 3.5 h with the default curve, at most 7 h). Insulin still on board at the end is accounted for by the curve, and the tail of earlier Boluses is subtracted. A Bolus that lands inside the window joins the Episode and extends it.
- Skipped: another Meal in the window, a Meal in the 3.5 h before (carbs on board), earlier insulin on board above half the Episode's dose, glucose gapped for over 30 minutes or missing at either end, a sensor LO/HI, glucose already moving faster than 2.4 mmol/L per hour in the 30 minutes before, a dip below the low threshold followed by a rise of over 1 mmol/L within an hour (a low treated with unlogged carbs), and a rise of over 1.5 mmol/L that no logged Meal explains (above the starting value for a correction, after the post-meal peak for a meal). Episodes ending in the last 12 hours wait, because pen Doses reach History late. Corrections under 1 u and meals under 10 g or 0.5 u are too small to measure.
- Each Episode gives one value; recent ones weigh more (half-life 7 days). Values more than 3 robust standard deviations (and over 30%) from the weighted median are left out, and the rest are combined as a weighted geometric mean. Each estimate carries the Episodes, the effective sample size, the middle half of the values and a relative standard error, plus a morning / midday / evening / night breakdown when a slot has at least 4 Episodes.
- **Meals alone cannot give a carb ratio.** Each Meal Episode is one equation with two unknowns (sensitivity and ratio), and Boluses are usually proportional to carbs, so the two cannot be separated. The carb ratio uses the learned sensitivity when it has enough evidence, else the working sensitivity, else none is shown and the screen says what is missing.
- A **Suggestion** needs at least 5 Episodes over 3 days, an effective sample size of 3 and a standard error under 12%, and must differ from the working value by more than 10% and by more than twice its standard error (or there is no working value yet). Carb ratio is rounded to 0.5 g, sensitivity to 0.1 mmol/L.

The apps re-estimate in the background at most every 6 hours (and on **Estimate Now** in Therapy Settings, and after a change). Accepting writes the Therapy Settings and appends to the **Change Log**, which also records changes typed by hand; dismissing hides that Suggestion until the estimate moves more than 10% away from the dismissed value. Both are stored with the settings (`therapy.learning` in the App Group). Time-of-day values are shown, not applied: the Forecast uses one sensitivity and one ratio.

## Forecast feedback

- **Forecast Log** (`SugarbarCore/ForecastLog.swift`): every Forecast a device computes is logged, at most one per 5 minutes, as one JSON line in month files (`forecasts-YYYY-MM.jsonl` in `ForecastLog/` next to `History/`): the starting Reading, the prediction every 5 minutes for the first hour plus 90 and 120 minutes, Insulin and Carbs on Board, the CGM trend and its unexplained part, the carb slow-down factor, the Meals (with absorption speed) and Boluses still acting, the Therapy Settings used and the low threshold. Months entirely older than 90 days are deleted. Per device and never synced.
- **Scoring** (`SugarbarCore/ForecastScoring.swift`, pure): each logged Forecast is matched to the Readings at +15, +30, +60 and +120 minutes (a Reading within 90 s, else a line between Readings at most 16 minutes apart; nothing across a gap or at LO/HI) for the mean absolute error and the bias (predicted − actual), overall and split by situation: within 4 h of a Meal by its absorption speed, within 4 h of a Bolus with no Meal near it, overnight (00–06), quiet. Heading-low and falling-fast warnings are re-derived from the logged points with the current alert settings: consecutive warning Forecasts within 15 minutes are one warning, which is right when glucose crosses the threshold within the lead time (+10 min) after it, and a crossing no warning came before while Forecasts were being made is a miss; the lead time is from the first warning to the crossing.
- **Learning** (`SugarbarCore/ForecastLearning.swift`): the Forecast is replayed every 10 minutes over the last 6 weeks of History (leaving out the last 12 hours, since pen Doses arrive late) with nearby values of one parameter at a time, the others at their current values, and scored at 30, 60 and 120 minutes. Insulin peak and duration are judged on the clean Correction Episodes the sensitivity learning finds (first 4 h), each meal speed's absorption time on Meals of that speed with no other Meal near them, the trend blend on all replayed Forecasts grouped by day, and the carb correction limits on Meals where the slow-down hit that limit. Candidates are at most 20% from the current value, on the setting's own step (5 min, 15 min, 0.05×) and valid together with the other settings. A **Suggestion** needs at least 8 corrections, 5 meals of that speed, 8 meals or 7 days, over at least 3 days, a recency-weighted (half-life 14 days) error at least 4% and 0.05 mmol/L lower, and a better result in at least 60% of those events. Because wrong insulin timing also skews how meals seem to absorb, while an insulin timing Suggestion is pending only the strongest one is offered and no absorption Suggestion. Accepting one goes into Therapy Settings and the Change Log like a carb ratio. Runs with the sensitivity learning, at most every 6 hours, in about a tenth of a second on 6 weeks of History.
- **Track record**: the details area on the Mac panel and the iPhone Trends screen shows the last 14 days from the device's own log once it has a day of scored Forecasts, and until then the replay with the current settings, saying which. The Claude Snapshot carries the same scorecard.
- **Therapy Settings** gained fast and slow carb absorption times (they used to be half and 1.5× the normal time, which is what older stored and synced settings still decode to) and, under **Forecast tuning**, the trend blend (how long the unexplained CGM trend steers the Forecast, default 30 min) and the slowest and fastest carb correction (0.25× and 2×).

## Food responses

`SugarbarCore/FoodResponse.swift` finds every eaten Meal with a food in the last 180 days and what glucose did after it, each time from History; nothing of it is stored. It is shown with the food, beside the Suggested Dose and to Claude, and changes neither the Forecast nor the Suggested Dose.

## Claude review

The Forecast is always the app's own calculation from Therapy Settings. A Claude review is a second opinion on its inputs, asked for by hand (`SugarbarCore/ClaudeReview.swift`):

- **What is sent**, through the sync server to Anthropic, each time you ask: the last 3 hours of Readings (one per 10 minutes), Boluses still acting and Basal from the last 36 hours, Meals still acting or planned within 3 hours with their foods, Therapy Settings and Reference Range, the default Forecast, and the notes and food responses that matter now. No name, account or record id. The app explains this the first time.
- **What Claude can change**: a Meal's absorption speed, and how strongly insulin acts (70–130% of the setting), each with a reason and what it rests on. The server and the app both drop anything else. Claude never supplies glucose values; the Forecast code computes the curve. "No change" is a normal answer.
- **What it does not touch**: Alerts, Early Warnings, the widget, the Suggested Dose, Meals and Therapy Settings. When only one of the curves goes low, the app says which.
- **When it goes away**: after 30 minutes, or as soon as a Dose, a Meal, Therapy Settings or the Reference Range changes. Without a fresh Reading, during warm-up, or when Claude fails, there is no review and the app says why.
- **Whether it helps**: each device keeps both curves of every review that changed something for a year and shows how far off each was an hour ahead.

An occasion is listed but left out of the summary when another food or Meal shares it, another Bolus is near, no Bolus is logged, Readings have a gap or go off scale, glucose was moving before, a note or Excluded Day covers it, the Meal's figures differ from the food's, or it is under 12 hours old. A low ends the occasion there, since it is usually treated with carbs.

## Calibration and Therapy Versions

**Calibration** (`SugarbarCore/CalibrationEpisodes.swift`, `CalibrationBacktest.swift`, `CalibrationFit.swift`) fits the Forecast's settings to History as a whole set, where the Suggestions above move one setting at a time. It is in **Therapy Settings** on both apps, runs when that screen opens if the last run is over 6 hours old and on **Calibrate Now**, and never changes a setting on its own.

- **Labelling:** every Reading of the last 90 days is a *correction* (up to 5 h after a Bolus with no Meal near it), a *meal* or a *quiet* stretch (no Bolus or Meal for 5 h), or is left out: on an **Excluded Day**, or while glucose rises more than insulin explains with no Meal logged (carbs nobody logged) and, unless a Bolus corrected the rise, for 2 hours after it.
- **Excluded Days:** days you mark under Therapy Settings as not representative (sick, exercise, alcohol, sensor issue, other). They are left out of Calibration only; the graph, Time in Range and the Suggestions above still count them.
- **Fit:** the Forecast is replayed every 10 minutes and scored at 30, 60 and 120 minutes, using only Forecasts with no excluded Reading and no new Bolus or Meal before the horizon. Insulin peak, duration and sensitivity are fitted on corrections alone; then, with those fixed, carb ratio and the normal absorption time on meals. The last 12 hours are left out (pen Doses arrive late), the 7 days before that are held out, and the older data is fitted.
- **Proposal:** the best values within 15% of the current ones, offered only when they cut the held-out error by at least 3% with enough behind them (8 corrections fitted and 2 held out for the insulin settings, 5 meals and 2 for the carb settings). It shows each change and the held-out error now and proposed. **Approve** applies every change together; **Reject** hides it until Calibration proposes different values. A proposal made against settings that have since changed is dropped.
- The screen also shows how glucose drifts in quiet stretches, by night and by day. The server's MCP `summary` tool reports a waiting proposal, read-only.

Every change to Therapy Settings (typed by hand, an accepted Suggestion, an approved proposal, a rollback) keeps a **Therapy Version**: the whole set of settings from that moment, with where the change came from. The first one stands for the settings in place before versions were kept, and the newest 30 are kept. Each is listed with how the Forecasts this device logged did while it was in use, and **Roll Back** restores its settings as a new version, so a rollback can itself be undone. Excluded Days, versions and a rejected proposal are stored with the Change Log (`therapy.learning`) and sync with it.

## Copy for Claude

On the Mac, the clipboard button next to the range selector copies a snapshot of the selected range (4h…90d); right-click it, or use the gear menu, for **Copy for Claude with a Dose Question**, which puts a short request for a dose estimate and next-meal strategy first, with a line to fill in the meal. On the iPhone, the clipboard menu at the top left of the Trends screen copies either version or opens the share sheet, so it can go straight to the Claude app.

The snapshot (`claudeSnapshot` in `SugarbarCore/ClaudeSnapshot.swift`) is Markdown-ish plain text in local time with the time zone stated:

- **Now**: glucose with trend arrow, rate (mmol/L per min) and age; stale, LO/HI and sensor warm-up when they apply; the band thresholds.
- **Glucose in view**: mean, lowest, highest and time in range, low episodes, then the Readings thinned by range: 5-minute means for 4h, 15-minute means up to 24h, hourly mean (lowest–highest) beyond that. Values below low are marked L, above high H. For views longer than 3 days, days before the last 3 calendar days collapse to one line each (glucose, lows, bolus, basal and carb totals), so a 90-day snapshot stays around 16 KB; a 4h one is about 2.5 KB (well under 1k tokens).
- **Insulin in view**: every Dose with time, units, insulin and source (pen, typed into Glooko, or entered in sugarbar and not yet synced), totals and the last basal.
- **Food in view**: every eaten Meal with carbs, fat/protein/energy, absorption and any dose plan still being taken; open Meal Plans listed apart and not counted.
- **On board and Forecast**: Insulin on Board, Carbs on Board, the Forecast at +30/+60/+120 min with its uncertainty range, where it settles, predicted crossings, and the Forecast's 14-day accuracy when known.
- **Therapy settings**: carb ratio, sensitivity, target, insulin peak and duration, absorption times, pen step and maximum dose, the app's dose formula, and pending learned Suggestions marked as not accepted.

It states the units and that Doses only include pen injections after the pen was scanned (by sugarbar or the Glooko app) plus Doses entered in sugarbar. It carries no names, emails or account ids. Nothing is sent anywhere by the app; you decide what to paste.

## Sync

Off until you configure it: **Settings → Sync** on the Mac, **Sync** at the bottom of the Trends screen on the iPhone. Enter the Sync Server's address and access token (kept in each app's own Keychain, never synced or logged), then **Save**; the toggle turns it off again, and **Sync Now** runs it at once. The status line shows when it last synced, how many local changes are waiting, and the last error. Without an address and token the apps make no sync requests at all. The server lives under `Server/` and its wire contract is in [#47](https://github.com/Hammerset/sugarbar/issues/47).

What is sent: Meals (with Meal Plans), Manual Doses, pens (serial, name, insulin) and their scanned Doses, Foods, Notes, Readings, Glooko Doses, and the settings sections thresholds, Therapy Settings, Dose Settings, alert settings (including a Snooze) and the Change Log with dismissed Suggestions. Poll cadence, the selected LibreLinkUp connection, the disclaimer, sign-ins and each device's record of alerts already posted stay on the device.

The local Docker server (`Server/docker-compose.yml`) speaks plain HTTP and listens on every network interface, so that the phone can reach it over Wi-Fi. Anyone on the same network can therefore reach the port, and the account's access token and all synced data cross that network unencrypted. Run it only on a network you trust; for anything else put TLS in front of it (see [Server/README.md](Server/README.md)).

- **Local first:** each device keeps its own stores and the UI never waits on the network. `SyncEngine` (`SugarbarCore/SyncEngine.swift`) finds local creates and edits by comparing each record with a fingerprint of what this device last synced, so every write path is covered, and queues them in an outbox. A sync pushes the outbox with `POST /v1/sync` and pulls everything after its cursor in the same request, page by page until `hasMore` is false. A queued change leaves the outbox only once the server has answered the request that carried it; the outbox, cursor and index are one file (`Application Support/Sugarbar/Sync/state.json`, per app) written atomically, so an app killed mid-sync resends rather than loses, and the server ignores a change it already has.
- **Conflicts:** latest `updatedAt` wins per record, on the server and on each device. Every local create, edit and delete is stamped with the time it was found (and always later than the version it replaces). The index keeps each record's last `updatedAt`, so a late older change never overwrites a newer one; a deleted Meal or Manual Dose stays in the index as a tombstone, never shown, so a stale local copy is removed rather than uploaded again.
- **Deletions and lost data:** a deletion is synced only when it was recorded where the user deleted (the Meal store keeps the deleted ids until Sync has passed them on; History keeps a line per deleted Dose). A Meal, Manual Dose or settings section that is merely missing (a wiped defaults domain, a Meal that no longer decodes, a torn line in a Dose file) is never sent as a delete or as default settings: the engine marks it lost, starts its cursor over from zero and takes the server's copy back. A wiped settings store is recognised by a token Sync leaves beside the settings. If the server answers that a device's cursor is ahead of anything it has (`reset`, after a database rebuild), the device also starts over from zero.
- **First sync:** Meals and Manual Doses already on the device go up stamped with their own time, so a deletion made elsewhere since still wins. Settings never go up as a fresh install's defaults: a section still at its defaults takes the server's copy, and local settings are uploaded only when the server has none and they differ from the defaults, or when the user changes them afterwards. Therapy Settings, Dose Settings and the Reference Range entered on both sides with different values are put to you.
- **Settings live on the server:** a synced device's settings are a copy for when it is offline, and its edits wait, listed under Sync, until the server has them. Each change says which stored version it was made from (`base`), and the server refuses one made from another version, whatever the clocks say. Therapy Settings, Dose Settings and the Reference Range changed apart then show both values, on the main screen and under **Settings → Sync**, until you pick; the device keeps using its own until then, and the Suggested Dose says so. Alerts are merged switch by switch and the Change Log, Therapy Versions and Excluded Days entry by entry. A server copy the app cannot read whole changes nothing. An app from before this still overwrites by the latest edit, so update both devices.
- **Settings that stay on the device:** the poll interval (battery and rate limits differ), the sensor connection followed and the accepted disclaimer (they go with that device's LibreLinkUp login), LibreLinkUp login, the sync address, switch and token, the push token, launch at login, whether the Mac panel's details are open, which alerts this device already posted, and the Forecast Log.
- **Readings and Glooko Doses** use `/v1/readings` and `/v1/doses`. Readings go up per month in time order, in batches of 5,000, and the engine remembers how far each month got, so a sync sends only new Readings and a broken first upload resumes where it stopped. A month that gains older Readings (a late Backfill) is sent again whole, and the server ignores what it already has. Glooko Doses go up per month whenever the month changes. Downloads cover the last 90 days on the first sync, then what came since with a 3-hour overlap (3 days once a day), going through the History's own de-duplication. Data older than that overlap (a device's first upload, a late Backfill) would otherwise never reach the other devices, so the uploading device also leaves a `historyUpload` record per month with the time range it sent, and the others download that range.
- **When:** a few seconds after a local change, about every minute while the app runs, on launch, foreground and wake, and on **Sync Now**. Failures back off from 30 s to 30 minutes.
- **Apple Health:** only the iPhone writes Health. Every Meal change, made on the phone or arriving through sync, is first put on a pending list, then its Health samples are deleted and written again by Meal id, one Meal at a time, so a Meal is in Health once even if it arrives twice or the app is killed halfway, and a failed write is tried again. The Mac never writes Health.

### Scanning a pen

**Scan Pen** on the iPhone's Trends screen reads a NovoPen 6 or NovoPen Echo Plus over NFC. New doses are in the graph, insulin on board and the forecast as soon as the scan ends, also offline; Sync and Glooko follow in the background. It is also a shortcut ("Scan Pen"), so it can go on the Action button.

- **Which insulin:** the pen does not know. Set a default under Settings → Pens (type and name) and a new pen is set up, imported (last 14 days) and synced in one tap; without a default the first scan asks and shows a preview. It also asks when something looks wrong: Glooko has the doses as the other insulin type, or the pen's clock drifted or started over. The default is kept on the phone; each pen's own setting syncs.
- **Priming shots** are logged by the pen like injections. Up to 2 u is left out when the same pen fires again within 2 minutes, whatever the size of the next shot; of several in a row only the last counts. Everything left out is listed with a switch.
- **When it is unsure, it asks** "Was this priming or a Dose?" right after the scan: more than 2 u with another shot within 2 minutes (half of a split dose, or a new cartridge being flushed), or up to 2 u with another shot after 2 to 10 minutes. The other doses are imported at once. Until you answer, the shot counts in insulin on board, is marked, and is not sent to Glooko. Open questions wait under Settings → Pens and come up again at the next scan. Your answer syncs, and no later scan changes it or asks again.
- **No dose twice:** a scanned dose replaces the same dose from Glooko (within 10 minutes) and the one you entered by hand (within 20 minutes), whichever came first. Reading the pen with the Glooko app too is fine.
- **Interrupted scans** keep what was read, say how far back it goes, and offer to scan again. The next scan fetches the rest.
- **Settings → Pens → Test Read** shows exactly what the pen returned without saving or sending anything. Use it first with a new pen model.

The app's App ID needs the **NFC Tag Reading** capability: with automatic signing, open the SugarbarIOS target's Signing & Capabilities in Xcode, check that "Near Field Communication Tag Reading" is listed and let Xcode update the profile (or tick it for `com.sugarbar.Sugarbar` under Identifiers in the Apple developer portal). The Simulator has no NFC; there, launch a debug build with `-penScanDemo first` (or `default`, `other`, `known`, `priming`, `flush`, `interrupted`, `drift`) for a made-up pen.

The protocol reader in `SugarbarCore/Pen` is derived from [nov-open-reader](https://github.com/lcacheux/nov-open-reader) (Apache-2.0); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

### Send to Glooko

With sync configured, **Send to Glooko** (under the sync rows) asks the Sync Server to send eaten Meals (carbs and description), Manual Doses and scanned pen Doses to Glooko with a Glooko login stored on the server, and to remove its own entry once Glooko has the same Dose from the pen. Scanned Doses show in Glooko as manual entries, not as pen data; those left out are not sent. Carbs logged in the Glooko app come back as Meals. The apps never write to Glooko themselves: the switch is a synced `glookoSettings` record (with the time zone Glooko's wall-clock times are in, which every device then reads Glooko in, wherever it is), and the server reports back through `glookoBridge` (a status line under the switch) and one `glookoStatus` record per item, shown under recent Meals and manual Doses as "In Glooko", "Waiting for Glooko", "Not in Glooko: …", "Removed from Glooko" or "From Glooko". Setting it up on the server: [Server/README.md](Server/README.md#glooko-bridge).

A manual Dose the server wrote to Glooko comes back in the server's Glooko read as a Glooko Dose without a pen. Each `glookoStatus` for a manual Dose lists every version written (`echoes`), the History keeps that list (`glooko-echoes.json` next to the month files), and `reconcileDoses` drops a pen-less Glooko Dose that matches one (same kind and units, within a minute) before pairing manual Doses with pen doses, so the Dose is never counted twice.

## Test

```sh
swift test
```

## Project layout

| Path | What |
|---|---|
| `project.yml` | XcodeGen spec for the Xcode project — the macOS app, iOS app, and widget extension targets. The `.xcodeproj` is generated from this, not committed. |
| `Package.swift` | SwiftPM package exposing the `SugarbarCore`/`SugarbarUI` libraries consumed by both app targets. Source of truth for the core; `swift test` runs against it. |
| `Sources/SugarbarCore/` | Source-agnostic domain + the LibreLinkUp client (auth, region redirect, fetch, polling, staleness), Glooko response parsing and read windows (shared with the server), the file-backed history store, the sync engine and its client, and the Claude Snapshot text. No AppKit/UIKit. |
| `Sources/SugarbarUI/` | Shared SwiftUI presentation (band colours, `BarContent` text/glyph/tint, the history chart, alert settings rows, dose and meal entry fields) and notification delivery for alerts, consumed by both app targets. |
| `Sources/Sugarbar/` | The macOS app: menu-bar item, SwiftUI panel, settings, Log Meal window, view model, app lifecycle. Built by the `Sugarbar` Xcode target. |
| `Sources/SugarbarIOS/` | The iOS app: sign-in, foreground polling, best-effort `BGAppRefreshTask` background top-up, current-reading screen, meal logging (entry, edit/delete, HealthKit write), App Group snapshot + WidgetKit reload, the Live Activity. Built by the `SugarbarIOS` Xcode target. |
| `Sources/SugarbarWidget/` | The WidgetKit extension: Home Screen (`systemSmall`/`systemMedium`, full colour) and Lock Screen (`accessoryCircular`/`accessoryRectangular`/`accessoryInline`, band conveyed by gauge fill/shape) glucose widgets, and the Live Activity's views. Reads the App Group snapshot only — no networking. Built by the `SugarbarWidget` Xcode target, embedded in `SugarbarIOS`. |
| `Tests/SugarbarCoreTests/` | Unit tests for the core, against recorded API responses. |
| `Server/` | The self-hosted sync server (its own Swift package, Hummingbird + Postgres, shipped as a container). How to run, back up and deploy it: [Server/README.md](Server/README.md). |
| `packaging/` | `package.sh` (build the macOS `.app`), `Info.plist`/`Sugarbar.entitlements` (macOS), `SugarbarIOS-Info.plist`/`SugarbarIOS.entitlements` (iOS) and `SugarbarWidget-Info.plist`/`SugarbarWidget.entitlements` (widget extension; the iOS app and the widget share the App Group), and `icon/` — the CoreGraphics source that renders `AppIcon.icns`. |

## Notes

- **Units:** the API returns mg/dL; the app converts to mmol/L (one decimal).
- **App icon:** generated from Swift/CoreGraphics in `packaging/icon/`. Regenerate the macOS `.icns` and the iOS `AppIcon` set (light, dark, tinted) with `packaging/icon/build-icons.sh`.
- **Build artifacts:** `Sugarbar.xcodeproj` is generated by `xcodegen` (git-ignored — regenerate with `xcodegen generate`); `swift build`/`xcodebuild` write to `.build/`, `package.sh` to `dist/` (all git-ignored).
- **App Group & signing:** the iOS app and its widget extension share the `group.com.sugarbar` App Group: the phone's settings, Meals, History and the latest snapshot the widget draws live there. The Mac app does not use it: its builds were once signed ad hoc, whose signature changed on every rebuild and lost the group container, so the Mac keeps settings and Meals in its own defaults domain (`com.sugarbar.Sugarbar`) and History under `~/Library/Application Support/Sugarbar`; wherever this README says "in the App Group", the Mac stores the same keys there. The Mac build still carries the App Group entitlement only so that it can copy, once, what an older build stored in the group. Nothing is shared between the Mac and the phone on disk: data crosses devices only through [Sync](#sync). All three targets use Automatic signing with the owner's paid team; the iOS ones need it to install on a device without the 7-day free-provisioning expiry.
- **Credentials are per-app:** each app target keeps its own LibreLinkUp Keychain entry (Phase 1, [#23](https://github.com/Hammerset/sugarbar/issues/23)) — signing in on the Mac app doesn't sign in the iOS app, and vice versa. On the phone, settings and the latest snapshot are shared between the app and its widget through the App Group; between the Mac and the phone, thresholds and the other synced settings travel through [Sync](#sync), while poll cadence and the selected connection stay per device.
- **API churn:** this rides an undocumented API. If Abbott bumps the LibreLinkUp app version, calls may start failing (`430`) until the `version` header in `LibreLinkUpClient` is updated. Likewise the Sync Server's `GlookoClient` scrapes the Glooko web app's sign-in form and calls its dashboard JSON endpoint; a Glooko web redesign can break it.
- **Meals:** stored as JSON in the App Group (`shared.meals`) — that is what the graph reads on both platforms. `MealStore.upsert`/`delete` edit it by Meal id. The draft, review fields and recent-meal rows are shared SwiftUI in `SugarbarUI/MealEntryFields.swift`. A Meal carries an optional `plan` and a `state` (`planned` or `eaten`; Meals stored before planning decode as eaten), and everything that counts Meals (graph, totals, Forecast, learned settings, Claude Snapshot as eaten, Apple Health) skips planned ones. On iOS each eaten meal is also written to Apple Health as `dietaryCarbohydrates`, plus `dietaryFatTotal`, `dietaryProtein` and `dietaryEnergyConsumed` when known, each sample tagged with the Meal id (`HKMetadataKeyExternalUUID`), which is how an edit replaces them and a delete removes them; HealthKit only lets the app delete samples it wrote itself. Glooko does not import carbs from Health; eaten Meals reach Glooko only through the server's [Send to Glooko](#send-to-glooko).
- **History:** month files under `History/` — `readings-YYYY-MM.tsv` (one `epoch<TAB>mmol/L<TAB>trend` line per reading) and `doses-YYYY-MM.jsonl` — appended to on each poll and read a month at a time, never pruned. `glooko-zones.json` beside them holds the one time zone Glooko's wall-clock times are read in: the Sync Server's from `glookoSettings` when there is one, else the zone the device was in when it first needed one, never the zone it happens to be in. On iOS they live in the App Group container; the Mac app uses `~/Library/Application Support/Sugarbar/History` (see App Group & signing above). History is not cleared by signing out; with [Sync](#sync) on, Readings and Glooko Doses are uploaded and downloaded.
- **Glooko backfill** (on the Sync Server): `GET /api/v3/graph/data` with series `cgmLow`/`cgmNormal`/`cgmHigh` returns 5-minute CGM points whose `value` is mg/dL × 100 (`100` and `200100` are the sensor's LO/HI clamps), with no trend; points flagged `calculated` are skipped. The first read asks for 90 days in 7-day requests (`glookoSyncWindows`); later reads resume an hour before the newest Glooko reading seen, always covering the last 24 hours for late pen syncs. Glooko's CGM data trails the sensor by a few hours.
- **Long ranges:** past 24 hours dose and meal markers are pooled (per 6 h for 3d, per day up to 30d, per week for 90d) and lose their inline labels — hover for totals. Past 7 days the line becomes a low–high band with its mean.
- **Forecast:** `forecast(readings:doses:meals:therapy:thresholds:sensorActivation:now:)` in `SugarbarCore/Forecast.swift`. Insulin follows Loop's exponential model (default peak 75 min, duration 6 h), each meal absorbs linearly over its speed's absorption time (defaults 1.5 h fast, 3 h normal, 4.5 h slow/fatty) at sensitivity ÷ carb ratio mmol/L per gram. The CGM trend is a least-squares slope over the last 15 minutes of 1- or 5-minute Readings, or over the last 20 minutes when only LibreLinkUp's 15-minute graph points and the live Reading are there, or else the live Trend arrow. Momentum adds the part of that trend insulin and carbs do not explain, fading from full weight to nothing over the trend blend (default 30 minutes), so the line starts at the CGM's rate and hands over to the model without double-counting the modelled effects or biasing the settled value. Retrospective correction compares the last 30 minutes' actual change with the model's: while carbs are absorbing, a miss beyond 0.3 mmol/L slows (falling faster) or speeds up (rising faster) the remaining carbs by a factor between the carb correction limits (default 0.25 and 2) that eases back to 1 over the next hour, which shifts carbs later without changing how much they raise glucose. Each point carries an uncertainty range (`lower`/`upper`): ±0.25 mmol/L plus 0.01 per minute ahead, plus half the trend–model disagreement per minute for up to an hour; `isUncertain` is set when that disagreement exceeds 0.06 mmol/L per minute. Points run every 5 minutes until the last dose or meal has finished acting (at least 3 hours, `forecastDisplayHorizon`, which is also what a chart shows), so `eventual` is the settled value. Basal is ignored. Therapy settings are stored with the other settings in the App Group. The apps recompute it after each poll, Glooko sync, logged meal and manual dose (`forecastFromHistory`), and `forecastAlertConditions` in `Alerts.swift` turns its crossings and the falling-fast projection into early-warning alerts (`forecast.low`/`forecast.high`/`forecast.fallingFast`). Dose and meal labels on the chart that would overlap are merged into one ("2 + 3.5").
- **Manual doses:** stored in the same `doses-YYYY-MM.jsonl` files with `"origin":"manual"` and an `entryId` (older lines without `origin` are Glooko doses). Edits append a new copy; deletes append a `{"deletedDoseId":…}` tombstone line, so the files stay append-only. `HistoryStore.doses(in:)` reconciles on read (`reconcileDoses` in `InsulinDose.swift`): a Glooko dose that is only the server's copy of a manual Dose is dropped (see [Send to Glooko](#send-to-glooko)), then a Glooko dose of the same kind and units within ±20 minutes supersedes one manual dose, closest in time first; with different units both are kept. Nothing is written back, so a superseded manual dose stays in the file but is never shown or counted.
- **Suggested Dose:** `suggestDose` in `SugarbarCore/SuggestedDose.swift` is pure and returns the parts or the reasons it is withheld; Insulin on Board comes from the current Forecast. Insulin on Board only counts Doses in sugarbar, so the card always says so with a button to log an earlier Dose, highlighted when the newest pen Dose is over 6 hours old, no pen was fully scanned and none was entered since (`doseCoverage`). Dose Settings are stored as JSON under `dosing.settings` in the App Group. The plan screens are shared SwiftUI in `SugarbarUI/MealPlanSections.swift`.
- **Stacking Warning:** `stackingWarning` in `SugarbarCore/BolusStacking.swift` is pure: Insulin on Board at the Dose's time from the reconciled Boluses with the same `ExponentialInsulinModel` as the Forecast, the previous Bolus, the remaining insulin effect (Insulin on Board × sensitivity) with and without the new Dose, the remaining carb effect of eaten Meals (`Meal.carbsAbsorbed`, the same linear per-Meal absorption the Forecast uses, without its retrospective slow-down), and whether current glucose − insulin + carbs would end below the low threshold. `stackingWarningFromHistory` reads the Doses from History; `StackingWarningView` in `SugarbarUI` shows it in the Mac panel, the Mac meal window's Dose entry and the iOS Dose sheet (which a meal plan's Log dose also opens). The two limits are `stackingInsulinOnBoard` and `stackingInterval` in Dose Settings; older stored settings without them decode to the defaults.
- **Dose timing:** A pen scanned in sugarbar counts at once. Otherwise Glooko only learns about a pen dose when the pen is synced to the Glooko app over NFC, so doses show up with that delay. The Sync Server reads Glooko every 5 minutes, not on the sensor cadence, and the apps get the result on their next sync.
