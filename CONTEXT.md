# sugarbar

A macOS menu-bar app that displays the user's own FreeStyle Libre 3 glucose data — latest value, trend, colour-coded against a reference range, with a history graph reaching back up to 90 days.

## Language

**Reading**:
A single glucose measurement at a point in time, with a value, a timestamp, and a trend.
_Avoid_: sample, datapoint, measurement (reserve "measurement" for the raw API field).

**Trend**:
The direction and speed glucose is moving at the latest Reading — one of falling-quickly, falling, stable, rising, rising-quickly.
_Avoid_: arrow (that's the glyph), slope, delta.

**Reference Range**:
The glucose band considered in-range (the "green" zone). Consensus adult target is 3.9–10.0 mmol/L.
_Avoid_: target range, normal range, healthy range.

**In-Range / Low / High**:
A Reading's status relative to the Reference Range. Low is below it, High is above it; each has an urgent sub-level.
_Avoid_: hypo/hyper (clinical terms we don't surface), out-of-range.

**Band**:
The colour zone a Reading falls into — one of urgent-low, low, in-range, high, urgent-high — at cutoffs 3.0 / 3.9 / 10.0 / 13.9 mmol/L. Drives the colour of the number in the bar.
_Avoid_: zone, level, severity.

**Primary**:
The phone running the main FreeStyle Libre 3 app that owns the sensor and uploads readings.
_Avoid_: master, sensor app.

**Follower**:
A LibreLinkUp account that receives a share from a Primary. sugarbar reads the Follower stream, never the sensor directly.
_Avoid_: viewer, subscriber.

**Staleness**:
How old the latest Reading is. Beyond ~5 minutes with no new Reading, data is considered stale ("No Recent Data").
_Avoid_: lag, delay.

**Sensor State**:
A non-reading condition the app must show gracefully: warm-up (first 60 min), signal-loss, sensor-error, sensor-ended.
_Avoid_: status, error.

**Alert**:
A notification that the latest live **Reading** is Low or High, raised when it enters an enabled **Band**, escalates to the urgent sub-level, or is still out of range after the repeat interval. Never raised on a **Stale** Reading or during a **Sensor State** without a fresh Reading: a fresh Low or High Reading still alerts inside the warm-up window, where the **Forecast**, **Early Warnings** and **Suggested Dose** stay withheld. Opt-in, off by default. Posted by the app itself (a local notification) or pushed by the **Sync Server** (a **Server Alert**).
_Avoid_: alarm (that's the Libre app's own feature, which sugarbar does not replace), warning.

**Early Warning**:
An **Alert** raised from the **Forecast** instead of the latest Reading: "heading low" when it crosses the low threshold within the low lead time (30 min by default, on once Alerts are on), "heading high" when it crosses the high threshold within the high lead time (60 min by default, opt-in). "Heading low" and "falling fast" are judged on the Forecast without **Meal Plans** whose time has not come: carbs nobody has eaten yet never hide a low, so a Bolus taken well ahead of a planned Meal can warn until the plan's time. "Heading high" uses the Forecast as shown. Quiet while the latest Reading is already Low (or High), since the glucose Alert covers that. Asks the user to check, and for lows to consider carbs; never names an amount. "Falling fast" is the third kind: the CGM trend is falling and the Forecast goes under 4.5 mmol/L (adjustable) within 20 minutes (adjustable); it only tells, it never suggests what to do. Needs **Therapy Settings**, like the Forecast; while there is a live Reading but no Forecast, an Early Warning already raised is kept as it is, neither repeated nor counted as over.
_Avoid_: predictive alarm, prediction alert.

**Server Alert**:
An **Alert** or **Early Warning** the **Sync Server** pushes to the iPhone, so it arrives while the app is closed or asleep. The server polls LibreLinkUp itself every minute with its own login, runs the apps' alert logic on its copy of the Readings, Doses, Meals and synced settings, and keeps which Alerts it has raised, so a condition alerts once and then per repeat interval, as in the app. An Alert no device took is tried again on the next run. Time-sensitive for lows, falling fast and urgent highs, like the app's own.
_Avoid_: remote alarm, push alert.

**Live Activity**:
The Lock Screen card (and Dynamic Island) on the iPhone: the latest Reading with its Trend, Insulin and Carbs on Board, the last 4 hours and the **Forecast**. Opt-in, off by default, needs **Sync**. The app updates it while open; otherwise the **Sync Server** pushes to it from the glucose it polls for **Server Alerts**. A **Stale** Reading is grey, without a Trend, with "No Recent Data" and its age, and Insulin and Carbs on Board and the Forecast are gone; this happens on the phone, also when pushes stop. Because iOS can take 2 minutes to redraw it, a Reading that would turn Stale within those 2 minutes is shown as Stale already. iOS ends one after 8 hours, so the server starts the next before that (a **Renewal**, announced by a banner). Never names a dose.
_Avoid_: widget (that is the separate Lock Screen and Home Screen widget, which only changes when the app runs), notification.

**Snooze**:
A user-chosen window during which no **Alert** is posted. An alert suppressed by a Snooze is not counted as delivered, so it fires once the Snooze ends if still applicable.
_Avoid_: mute, silence.

**Dose**:
One insulin injection with a unit amount, a timestamp (when the pen fired, not when it synced), and a kind — **Bolus** (rapid-acting, mealtime/correction) or **Basal** (long-acting, background). Comes from a **Pen Scan**, from Glooko, or is entered by hand in sugarbar (a **Manual Dose**), never the sensor.
_Avoid_: injection, shot, entry.

**Manual Dose**:
A Dose the user enters in sugarbar right after injecting, so the graph and Forecast have it before the Pen is read. Editable and deletable, unlike a Glooko Dose. A Scanned Dose or Glooko Dose of the same kind and units within 20 minutes **supersedes** it: the Manual Dose is hidden and the Pen's timestamp wins.
_Avoid_: logged dose (Glooko also has typed-in Doses), pending dose.

**Pen**:
A connected insulin pen (NovoPen 6, NovoPen Echo Plus) whose memory is read over NFC, by the iPhone app (a **Pen Scan**) or by the Glooko app. It knows times and units, not its insulin: the user says once per Pen whether it holds Bolus or Basal, or sets a default for every new Pen. A **Dose** from a Pen carries the pen's name; a manually typed Dose carries none.
_Avoid_: device (too generic), smart pen.

**Pen Scan**:
Holding a Pen to the iPhone so sugarbar reads its memory. New Doses count at once, also offline; Sync and the Glooko Bridge follow in the background. A scan broken off keeps what was read and says that Doses may be missing. The first scan of a Pen shows what it would import before saving, unless a default insulin is set and nothing looks wrong. A **Test Read** shows what the Pen returned and saves nothing.
_Avoid_: pen sync (that is reading the Pen with the Glooko app).

**Scanned Dose**:
A Dose from a Pen Scan, identified by the Pen's serial, the Pen's own clock and the units, so scanning again never adds it twice. Not deletable, but it can be **left out**.

**Left Out**:
A Scanned Dose that is kept and shown but not counted anywhere, usually a **Priming Shot**. The user's choice sticks through later scans and on every device.
_Avoid_: deleted, ignored.

**Priming Shot**:
Insulin fired into the air to test the needle. The Pen logs it like an injection. sugarbar takes up to 2 u as one, and leaves it out, when the same Pen fires again within 2 minutes, whatever the size of the next shot, so of several in a row only the last counts; the user can switch it back on. A lone small shot is a Dose. One the user also entered by hand counts, unless the entry belongs to the shot after it.

**Unsure Shot**:
A Scanned Dose that sugarbar cannot tell from priming, so it asks "Was this priming or a Dose?": over 2 u with another shot from the same Pen within 2 minutes (a split Dose, or a new cartridge being flushed), or up to 2 u with another after 2 to 10 minutes. Until answered it counts, is marked and stays out of Glooko. The answer is final for later scans and every device.

**Meal**:
Carbohydrates eaten at a point in time, in grams, with a short description, and fat and protein when the user enters them. Logged by hand on the phone or the Mac, or through Claude, and optionally made of saved **Foods**, which fill in its figures. Each Meal has a **Carb Absorption** speed: fast (about 1.5 h), normal (about 3 h) or slow/fatty (about 4.5 h: pasta, pizza, creamy or fatty dishes), each with its own time in Therapy Settings; normal unless the user picks another. Meals logged by an earlier app version may also carry the carb **Estimate** Claude made then, energy and an absorption class; these are kept but no longer produced. A saved Meal can be edited or deleted. A Meal is either **eaten** or a **Meal Plan**.
_Avoid_: food log, entry, carbs (the number, not the event).

**Food**:
A food the user has saved so its figures need not be looked up again: a name (and other names it goes by), carbs, fat, protein, fibre and energy per 100 g as on a label (per portion only when the weight is not known), optionally what a portion weighs, where the figures come from and free notes. A figure nobody entered is unknown and is shown as unknown, never as zero. A **Meal** can be made of Foods; it keeps its own copy of each Food's name, amount and figures, so editing or deleting a Food never changes a past Meal. Kept as one synced record each.
_Avoid_: recipe, product, ingredient.

**Context Note**:
Something about the user worth knowing when reading their glucose: an event with a time (illness, exercise, stress, alcohol, medication, sensor or injection site trouble, other) or a standing fact (about the user or their therapy). Free text with an optional end. Shown to Claude as the user's own words; it never changes a number by itself, except that a Meal it covers does not count as a clean **Food Occasion**.
_Avoid_: diary, journal, memory.

**Food Occasion**:
One eaten Meal with a Food and what glucose did in the hours after it, worked out from **History** each time and never stored. It is *clean* only when nothing else explains the curve: no other Meal or Bolus near it, a Bolus logged for it, Readings without gaps, steady glucose before, the Food's own figures, no Context Note or **Excluded Day** over it, and old enough that late Pen Doses have arrived. Occasions that are not clean are listed with the reason and left out of the summary.
_Avoid_: experiment, sample.

**Meal Plan**:
A Meal described before eating it, with the dose the user settled on, how much of it is logged, and (for a split dose) when to take the rest. Until its planned time it is not eaten: it is off the graph, the totals, Learned Estimates and Apple Health, and its carbs are not Carbs on Board. The **Forecast** does count it once its planned time is within the 3 hours it shows. At its planned time it turns into the eaten Meal with the same id by itself, with no confirmation, keeping the plan's numbers; a plan the app only sees more than 6 hours late (`mealPlanLifetime`) is taken as never eaten and stays a plan. So a plan the user will not eat after all has to be deleted or moved before its time. **Eating Now** is the other entry mode next to planning ("log this Meal as eaten"), and the title when a plan is opened and saved as eaten ahead of its time, with what was actually eaten.
_Avoid_: draft, pending meal, future meal.

**Suggested Dose**:
The app's calculation of a Bolus for a Meal Plan: carbs ÷ carb ratio, plus (current glucose − target) ÷ insulin sensitivity (negative below target), minus Insulin on Board (never more than the first two add up to), never below zero, capped at the maximum single dose and rounded down to the pen step. Every part is shown. Withheld without Therapy Settings, a fresh Reading, during a Sensor State, at LO/HI, and when glucose is Low (treat the low first). A calculation for the user to check, never logged until they log the Dose. How glucose responded to the Meal's Foods before is shown beside it and never changes it. Its Insulin on Board counts only Doses in sugarbar, so the card always says so and offers to log an earlier Dose, in orange when the newest Glooko pen Dose is over 6 hours old and nothing was entered since.
_Avoid_: recommendation, prescription, bolus advice.

**Dose Settings**:
What the Suggested Dose aims for and how it is rounded: target glucose (default 6.0 mmol/L), pen dose step (1 u or 0.5 u) and maximum single dose (default 15 u), plus when the **Stacking Warning** shows (Insulin on Board above 2 u, a Bolus within 2 h of the previous one). Separate from Therapy Settings, which describe the body.
_Avoid_: bolus settings, calculator settings.

**Stacking Warning**:
Shown inside Dose entry, before saving a Bolus, when Insulin on Board at the Dose's time is above the Dose Settings limit or the previous Bolus was sooner than the Dose Settings interval: Insulin on Board, the previous Bolus (time and units, counting Boluses within 15 minutes of each other as one), what that insulin is still to lower glucose by (Insulin on Board × insulin sensitivity) and over how long, what Carbs on Board are still to raise it by (grams × sensitivity ÷ carb ratio; the same Carbs on Board as the Forecast's: eaten Meals and Meal Plans whose time has come, never a plan still ahead), current glucose and Trend, and where glucose would end with the new Dose added: current glucose − insulin (with the Dose) + carbs, in orange when that is below the low threshold. Without a carb ratio it says the carbs are not counted and ends from insulin alone. A caution says correcting during a post-meal rise can stack and cause a low. Information, never a block or an amount: the save button reads **Save Anyway**. Never for Basal or when editing a Manual Dose.
_Avoid_: stacking alert (it is not an **Alert**), IOB warning.

**Estimate**:
A carb figure Claude proposed for a Meal in earlier app versions, before the user reviewed it. Still stored on those Meals; the apps no longer ask Claude for carbs. What they can ask for is a **Claude Review**.
_Avoid_: result, answer, prediction.

**History**:
The durable record of Readings and Doses kept on each device, never pruned. Fed by every successful poll, by **Backfill** and by **Sync**; the graph and Time in Range read from it. Meals are not part of it — they already persist in the App Group.
_Avoid_: log, archive, cache, database.

**Backfill**:
Readings and Doses the **Sync Server** pulls from Glooko into History for times the app was not polling — the past 90 days once the server has the Glooko login, then whatever Glooko has gained since. Glooko only learns about Readings hours after the sensor, so LibreLinkUp stays the live source and Backfill fills the gaps. Every Glooko read is the truth for its time span: a Glooko Dose that Glooko no longer returns there (deleted, or a Pen dose marked as priming) is removed from History, unless the read failed or came back without any Doses. Each read covers the last 24 hours, and once a day the last 14 days, so later edits in Glooko arrive too.
_Avoid_: import, sync, catch-up.

**Range**:
The span of History the graph shows and Time in Range summarises — 4h, 12h, 24h, 3d, 7d, 14d, 30d or 90d (`HistoryWindow` in code).
_Avoid_: period, zoom.

**Time in Range**:
The share of a Range spent in each Band. Counted in five-minute slots, so a minute-by-minute live stretch weighs the same as a five-minute backfilled one, and time with no Readings counts for nothing.
_Avoid_: TIR in UI copy, score, compliance.

**Therapy Settings**:
The user's personal factors the Forecast needs: insulin sensitivity (mmol/L one unit of Bolus lowers glucose), carb ratio (grams one unit covers), and insulin duration, insulin peak and a carb absorption time per **Carb Absorption** speed, plus the Forecast's tuning: the trend blend and the carb correction limits. Sensitivity and carb ratio are working values: typed in, or accepted from a **Suggestion**, and kept up to date with the user as they drift. They have no defaults; the timings default to 6 h, 75 min and 1.5 / 3 / 4.5 h, the tuning to 30 min and 0.25–2×.
_Avoid_: profile, factors, ISF/ICR in UI text.

**Episode**:
A stretch of History clean enough to learn Therapy Settings from: one Bolus (or several within 45 minutes) and glucose known shortly before and at the end, once the carbs are absorbed and little of the insulin is still to act. A **Correction Episode** has no Meal and starts above range; it measures sensitivity. A **Meal Episode** has logged Meal carbs; given a sensitivity it measures the carb ratio. Episodes with another Meal, a treated low, or a rise no logged Meal explains are skipped.
_Avoid_: event, window, sample.

**Learned Estimate**:
The sensitivity or carb ratio the app infers from recent Episodes, newer ones weighing more, with the evidence behind it (Episodes used, effective sample size, spread) and a time-of-day breakdown. Never applied by itself.
_Avoid_: prediction, recommendation, auto-tune.

**Suggestion**:
An offer to change a working Therapy Setting to its Learned Estimate, shown when the evidence is strong enough and the estimate differs from the working value by more than 10% (or there is none yet); for insulin timing, absorption times and Forecast tuning, when **Replaying** the Forecast with a value at most 20% away predicts clearly and consistently better. Accept writes it; Dismiss hides it until the estimate moves again. A Suggestion belongs to the working value it was made against: once that value changes (by hand, a rollback or an approved calibration) it is hidden and cannot be accepted, until a fresh estimate is made.
_Avoid_: recommendation, advice, alert.

**Change Log**:
The record of changes to Therapy Settings, each with its date, old and new value, and where it came from (a Suggestion's evidence, or entered by hand). Kept with the settings.
_Avoid_: history (that is History), audit trail.

**Forecast**:
Where glucose is predicted to head, in 5-minute points from the latest Reading until every Dose and Meal has finished acting (at least 3 hours): the summed effect of Bolus insulin, Meal carbs (each at its own Carb Absorption speed; a **Meal Plan** counts from its planned time, also one due within the next 3 hours) and recent momentum (the part of the CGM trend that insulin and carbs do not explain, at full weight at first and gone after 30 minutes). A **retrospective correction** slows the remaining carbs when glucose fell faster over the last 30 minutes than predicted, and speeds them up when it rose faster, easing back over an hour. Every point has an uncertainty range that widens with time and when trend and model disagree; past a set margin the Forecast is **uncertain** and says so. Carries the eventual (settled) value and the first predicted crossing of the low and high thresholds, and next to them the same curve without Meal Plans still ahead, which is what the low **Early Warnings** read. Its Carbs on Board are only carbs already counted as eaten. What is remembered about a Meal's **Foods** never changes it. Says where glucose is heading; how much insulin to take is the separate **Suggested Dose**. The graph draws the first 3 hours dashed past the latest Reading on the 4h, 12h and 24h Ranges.
_Avoid_: prediction (fine in prose, not as a type), projection.

**Claude Review**:
A second opinion on the **Forecast** that the user asks for with a button. Claude gets what matters for the next hours through the **Sync Server** and may change two inputs, a Meal's Carb Absorption speed and how strongly insulin acts (70–130% of the setting), each with a reason and evidence, or none. The app's own Forecast calculation then draws the reviewed curve beside the default. Temporary: gone after 30 minutes or when a Dose, Meal, Therapy Settings or the Reference Range changes. Off unless the Sync Server has an Anthropic key.
_Avoid_: AI forecast, prediction (Claude gives no glucose values), Forecast Review (that is the **Track Record**), Suggestion.

**Forecast Log**:
Each device's own record of the Forecasts it made: what each predicted up to 2 hours ahead and what it knew (Insulin and Carbs on Board, trend, Meals and Boluses still acting, the settings used). One per 5 minutes, kept about 90 days, never synced.
_Avoid_: prediction history, audit.

**Track Record**:
How far off the Forecast has been over the last 14 days, per horizon and situation, and how many of its heading-low and falling-fast warnings were right, missed or false. From the Forecast Log, or from **Replaying** until the log has a day of its own.
_Avoid_: accuracy score, performance.

**Replaying**:
Re-running the Forecast at past moments from History as it was then, with the current or candidate Therapy Settings, to see which predicts best.
_Avoid_: simulation, backtest (fine in code).

**Calibration**:
Fitting the Forecast's Therapy Settings to History as one set: insulin peak, duration and sensitivity on stretches after a Bolus with no Meal near it, then carb ratio and absorption time on stretches after a Meal. Done by **Replaying** over the last 90 days, with the most recent 7 days held out to check what the older days fitted. It never changes a setting itself.
_Avoid_: tuning, auto-tune, training; backtest (the code's name for scoring a replay, fine in code).

**Calibration Proposal**:
The changes a **Calibration** offers, to approve or reject together: the best values within 15% of the current ones, shown only when they predict the held-out days at least 3% better and enough Boluses and Meals are behind them. Approving applies all of them; rejecting hides the proposal until a Calibration proposes other values.
_Avoid_: Suggestion (that moves one setting from a Learned Estimate or a replay of one parameter), recommendation.

**Therapy Proposal**:
A new carb ratio and/or insulin sensitivity that Claude proposes through the **Sync Server**'s MCP endpoint (`propose_therapy_settings`), with its reason. Shown at the top of Therapy Settings and in the main screen's attention list until the user approves or rejects it; approving writes the values, a **Therapy Version** and **Change Log** entries with "Proposed by Claude: <reason>". Only the latest one is kept, with what became of it, and a new one replaces one still waiting. Like a **Calibration Proposal** it belongs to the values it was made against and is hidden once they change.
_Avoid_: Suggestion (that comes from a **Learned Estimate**), recommendation, prescription.

**Excluded Day**:
A calendar day the user marks as not representative of how their insulin usually works, with a reason: sick, exercise, alcohol, sensor issue or other. **Calibration** ignores its Readings; everything else still counts the day.
_Avoid_: skipped day, bad day, outlier.

**Therapy Version**:
The whole set of **Therapy Settings** as it stood from one change until the next, with the date and where the change came from. The newest 30 are kept. Rolling back to one restores its settings as a new Therapy Version.
_Avoid_: snapshot (that is the **Claude Snapshot**), revision, backup; Change Log entry (that is one setting's old and new value).

**Insulin on Board**:
Bolus units still to act at a moment, from each Dose's exponential activity curve. Basal is not counted.
_Avoid_: IOB in UI text, active insulin.

**Insulin Activity**:
How hard Bolus insulin is acting at a moment, in units per hour, summed over every Bolus still acting: the rate at which **Insulin on Board** falls. Drawn as a curve in its own lane under the glucose line on ranges up to 24 hours. Basal is not counted.
_Avoid_: active insulin, insulin effect (that is mmol/L).

**Carbs on Board**:
Grams of logged Meal carbs not yet absorbed at a moment, with each Meal absorbing evenly over the carb absorption time.
_Avoid_: COB in UI text, active carbs.

**Claude Snapshot**:
The plain-text account of the chart's selected range that **Copy for Claude** puts on the clipboard for pasting into a Claude chat: glucose now and in view (thinned by range), every **Dose** and **Meal** (open **Meal Plans** apart), **Insulin on Board**, **Carbs on Board**, the **Forecast**, **Therapy Settings**, **Dose Settings** and pending Suggestions, and the Context Notes and Foods in view. Optionally led by a request for a dose estimate. The app sends it nowhere.
_Avoid_: export, report, dump.

**Sync**:
Keeping Meals, Manual Doses, Pens, Scanned Doses, Foods, Context Notes, Readings, Glooko Doses and the shared settings the same on every device through the **Sync Server**. Local-first: each device keeps working offline, and its edits wait in an outbox until the server confirms them. The latest edit of a record wins; a deletion is an edit. Settings are different: the Sync Server's copy is the one that counts, the device's is a copy to use offline, and a change says which version it was made from. Two changes made apart become a **Settings Conflict** or are merged, never dropped silently. Opt-in per device; without it a device's settings are its own, and the app says so.
_Avoid_: backup, cloud, import (that is **Backfill**).

**Settings Conflict**:
Therapy Settings, Dose Settings or the Reference Range changed on this device and on the Sync Server without either change knowing of the other, or found different at **First Contact**. Both apps show the two values and ask; until the user picks, the device uses its own and everything else the server's, and the Suggested Dose says so. The pick is recorded in the Change Log and as a **Therapy Version**. Alerts are merged switch by switch, and the Change Log, Therapy Versions and **Excluded Days** by entry, without asking.
_Avoid_: merge conflict, sync error.

**Sync Server**:
The small server the user hosts (with Postgres behind it) that every device syncs with, reached with an access token per account. It stores records as given and never interprets them.
_Avoid_: backend, cloud, API (too generic).

**Glooko Bridge**:
The part of the **Sync Server** that sends eaten Meals, **Manual Doses** and **Scanned Doses** (as manual entries) to Glooko with the user's Glooko login, removes its own entry there once Glooko has the Dose from the **Pen**, and turns carbs logged in the Glooko app into Meals. Switched on from the apps ("Send to Glooko"); the apps never write to Glooko themselves.
_Avoid_: Glooko sync (that is reading Doses from Glooko), export.

**Echo**:
A Manual Dose as it comes back from Glooko after the **Glooko Bridge** wrote it: a Glooko Dose without a Pen. Never counted, so a Dose is not counted twice.

**First Contact**:
A device's first Sync with a Sync Server. Meals and Manual Doses already on the device go up stamped with their own time; settings go up only when the server has none and they are not the defaults, so a fresh install never overwrites real settings. When both have settings and they differ, therapy values become a **Settings Conflict**; a section still at its defaults, wiped or unreadable takes the server's without asking.
_Avoid_: initial import, onboarding.

## Relationships

- A **Primary** shares to one or more **Followers**; sugarbar authenticates as a **Follower**.
- A **Reading** has exactly one **Trend** and one status (**In-Range** / **Low** / **High**) derived from the **Reference Range**. A backfilled Reading's Trend is always not-determined: Glooko does not carry one.
- **History** holds each **Reading** once: the same sensor Reading arriving from LibreLinkUp and from **Backfill** (timestamps within 30 s) is kept as the first copy seen. A Glooko **Dose** is identified by its kind, its timestamp and its place among Glooko Doses sharing both (ordered by units, so two pen Doses at the same second both stay); a later copy (e.g. units edited in Glooko) replaces the earlier one. Glooko gives no record id, so a Dose deleted in Glooko stays in History. A **Manual Dose** has its own identity, so two entered in the same minute both stay, and an edit replaces it in place.
- A **Scanned Dose** stands in for at most one Glooko Pen Dose of the same kind and units within 10 minutes, whichever arrived first, and for at most one typed into Glooko within 20 minutes. The Scanned Dose wins, so a **Left Out** one also hides Glooko's Pen copy.
- A Glooko or Scanned **Dose** supersedes at most one **Manual Dose** and vice versa, the closest in time first. If the units differ, both are kept. An **Echo** is dropped before that. Everything that reads Doses (graph, totals, Forecast) sees them after superseding.
- A **Reading**'s **Staleness** is independent of its value — a fresh-looking number can still be stale.
- A **Sensor State** can exist with no current **Reading** (e.g. warm-up).
- An **Alert** belongs to a family (low, high, heading low, heading high, falling fast). Each family debounces on its own: one alert on entering, one more on escalation, then one per repeat interval; leaving the family resets it.
- One device posts each **Alert** once. An iPhone registered for **Server Alerts** posts none of its own while the server's status says its last push to that iPhone got through and is less than 20 minutes old; otherwise (server down, its LibreLinkUp login failing, pushes rejected, the token dropped) the iPhone alerts on its own again. Before deciding it asks the server for that status when its copy is more than 5 minutes old, since a background poll does not sync. The Mac never registers for push and always alerts on its own.
- A **Live Activity** shows the same **Forecast**, **Insulin on Board** and **Carbs on Board** as the app, computed by the same core code on the phone and on the server, and withholds them whenever the app does. One the user swiped away stays away until the app is opened. It is independent of **Server Alerts**: a failure in one does not hold back the other.
- A **Dose** is independent of any **Reading**; the graph overlays Doses on Readings by time only.
- Doses are only as fresh as the last **Pen Scan** or the last time the Glooko app read the Pen — there is no Staleness notion for them.
- A **Meal** is independent of any **Reading** or **Dose**; the graph overlays all three by time only.
- A **Meal** may name the **Foods** it is made of. How glucose went after them before informs the user and Claude; it changes no number by itself.
- A **Meal Plan** becomes at most one eaten **Meal** (same id). Logging a Dose from a plan records the units on the plan; the rest of a split dose shows as a reminder until logged.
- A **Stacking Warning** counts the same reconciled Doses with the same insulin curve, and the same eaten Meals with their absorption times, as the **Forecast**, so its Insulin on Board and Carbs on Board match; it leaves out the Forecast's slow-down of carbs fitted to recent Readings and its momentum; unlike the Forecast it needs no Reading, and without insulin sensitivity it shows Insulin on Board and the previous Bolus only.
- A **Suggested Dose** needs complete **Therapy Settings**, a fresh in-range **Reading** above the low threshold, and the current **Insulin on Board**.
- A **Forecast** needs complete **Therapy Settings** and a fresh **Reading**; there is none from a Stale Reading, a LO/HI Reading, or during a **Sensor State**.
- A **Claude Review** never changes the default **Forecast**, **Alerts**, the widget, the **Suggested Dose**, Meals or **Therapy Settings**. Each device logs both curves to compare them with what glucose did; that log is not synced.
- A **Forecast** counts only **Bolus** Doses; **Basal** is assumed to cover background needs. A Dose still only in the Pen is missing from it unless it was entered as a **Manual Dose**, so a Forecast right after an unscanned, unentered Bolus reads too high.
- Only eaten Meals with user-confirmed carbs count toward a **Meal Episode**.
- A carb ratio is only learned given a sensitivity (the learned one when it has enough evidence, else the working one): one Meal Episode cannot separate the two.
- A **Suggestion** changes **Therapy Settings** only when the user accepts it; every accepted or typed change goes in the **Change Log**.
- A Suggestion from **Replaying** moves a setting at most 20% at a time; while an insulin timing Suggestion is pending, no absorption time is suggested.
- A **Calibration Proposal** changes **Therapy Settings** only when the user approves it, and it is dropped once the settings it was made against have changed.
- A **Therapy Proposal** changes **Therapy Settings** only when the user approves it in an app; the Sync Server and Claude can only propose. It is dropped once the values it was made against have changed.
- Every change to **Therapy Settings** (by hand, an accepted **Suggestion**, an approved **Calibration Proposal** or **Therapy Proposal**, a rollback) keeps a **Therapy Version** and goes in the **Change Log**.
- **Calibration** also leaves out Readings where glucose rose more than insulin explains with no **Meal** logged; that is found from History, not marked as an **Excluded Day**.
- The **Forecast Log** stays on its device; **Sync** carries the settings it was made with, not the log.
- A **Claude Snapshot** covers exactly the range selected on the chart; beyond 3 days, days before the last 3 collapse to one line each.
- Meals live in each device's App Group (phone and widget; the Mac on its own). Eaten phone Meals are mirrored to Apple Health (carbs, plus fat, protein and energy when known), and editing or deleting one updates or removes its Health samples; Meal Plans and Mac Meals are not. With **Sync**, a Meal logged on one device reaches the other; the phone mirrors Meals that arrive through Sync to Apple Health too, and the Mac never writes Health. Eaten Meals reach Glooko only through the **Glooko Bridge**, and carbs logged in the Glooko app come back as Meals through it.
- **Sync** carries thresholds, **Therapy Settings**, **Dose Settings**, alert settings (with a **Snooze**) and the **Change Log** with **Excluded Days**, **Therapy Versions**, a rejected **Calibration Proposal** and the latest **Therapy Proposal**; poll cadence, the followed connection, the accepted disclaimer, sign-ins, the Sync Server's address and token, and each device's record of posted **Alerts** stay per device. Push tokens go to the Sync Server directly, not through Sync; the server's record of **Server Alerts** is its own.

## Example dialogue

> **Dev:** "When the sensor is warming up, what does the bar show?"
> **Domain expert:** "There's no **Reading** during warm-up, so you show the **Sensor State**, not a number — and definitely not a stale old value coloured as if it were live."
> **Dev:** "And if the last **Reading** is 8 minutes old but in range?"
> **Domain expert:** "It's **In-Range** by value, but it's **Stale** — surface the age, don't pretend it's live."

## Flagged ambiguities

- "the app" was ambiguous between the **Primary** FreeStyle Libre 3 app, the **LibreLinkUp** follower app, and sugarbar — resolved: name each explicitly.
