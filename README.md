# DualCircuit

**RingConn + Amazfit Helio Strap, together.** DualCircuit is a fork of
[**OpenCircuit**](https://github.com/perezjuanj/OpenCircuit) by **Juan Perez** ([@perezjuanj](https://github.com/perezjuanj)),
the local-first, no-cloud iPhone app that reads the RingConn ring and the Amazfit Helio Strap over Bluetooth and
writes their data to Apple Health. All of OpenCircuit's work, decoding and design is upstream's; DualCircuit adds:

- **Dual-Device auto-sync** — wear the ring and the strap; both are synced one after the other (manually and in the
  background), and an absent device never blocks the other.
- **Gap-filling with zero double counting** — where only one device recorded, its data is used; where both did,
  Apple Health still gets each window once.
- **Priority or Weighted Average blending** — pick one device per metric (Priority), or mix both by per-metric
  weights (Weighted Average).
- **Compare view** — RingConn vs Helio Strap vs the Combined stream, per metric and day, with coverage and the mean
  offset between the two sensors; both devices' sleep timelines side by side.

App name **DualCircuit**, bundle id `com.bayoubrains.dualcircuit`. Source: [Bayou-Brains/DualCircuit](https://github.com/Bayou-Brains/DualCircuit).
Everything below the line is the upstream OpenCircuit README, unchanged except where noted
(its "one wearable at a time" text describes the default, with Dual-Device Mode off).

> ### Dual-Device Mode (RingConn + Amazfit Helio Strap together)
>
> **Off by default**; with it off the app behaves exactly like upstream OpenCircuit.
>
> **Turn it on:** Profile ▸ Device ▸ **Both (RingConn + Helio Strap)**.
> - The ring keeps working as it does now; nothing about its pairing changes.
> - Tap **Amazfit Helio Strap** on the same screen to set the strap up (the Zepp key sign-in or paste, then
>   **Connect the Helio Strap**). In Dual mode this connects the strap *alongside* the ring; it never
>   disconnects the ring or touches its saved pairing, and setting up the ring never touches the strap's key.
> - The **primary device** (the one marked *In use*) only decides whose screens the app shows. Keep the ring as
>   primary for the ring's dashboard; both devices sync either way.
>
> **Syncing**
> - *Pull to refresh / Sync:* the strap, then the ring, one after the other. Each waits at most ~10 s to come
>   into range and then for its own bounded drain, so a strap on the charger or a ring left at home is skipped
>   and never blocks the other. Afterwards both Apple Health passes run.
> - *Background (BGTask, ~30 s):* the device that synced least recently goes first; the second is attempted only
>   if at least 10 s of the budget is left. The Sleep Focus wake runs the strap, then the ring.
> - The ring still clears its buffer when it syncs, so every ring reading is persisted locally first (tagged with
>   its device) exactly as upstream; the strap's "keep" acknowledgement behaviour is unchanged.
>
> **Combining the data (gap-filling + per-metric priority, never double-counted)**
>
> | Metric | Both devices have data for the window | Only one has data |
> |---|---|---|
> | Heart rate, active energy, exercise minutes | Helio Strap (5-min windows) | that device |
> | Steps | Helio Strap (15-min windows) — one device per window, never summed | that device |
> | SpO2, HRV, skin temperature, respiratory rate | RingConn (30-min windows) | that device |
> | Sleep | Helio Strap for a night it staged with native sleep stages; otherwise RingConn. One session per night. | that device |
>
> How double counting is prevented in Apple Health:
> - Each Health write only includes a reading when the other device doesn't win its window.
> - A device's readings wait (are not written yet) until the other device has synced past them, so the winner
>   is known before anything is written. A device that hasn't synced for 4 h (charging, not worn, not set up
>   yet) is treated as absent and never holds the other back.
> - Once a window is in Apple Health it stands: a device that comes back late with the same window yields to it.
> - Steps are stored per window as they arrive (one device per 15-min bucket); a ring bucket the strap later
>   reports is replaced locally before it reaches Health.
> - Nights: a strap night with native stages takes over a ring night that is only stored locally (the ring's raw
>   records stay in its archive); a night already written to Health or edited by hand is never replaced.
>   Naps detected by both devices are written once.
>
> **Weighted Average (optional, instead of Priority).** Profile ▸ Device ▸ *Combining both devices* ▸
> **Weighted Average**. Where both devices recorded the same window, their readings are mixed by per-metric
> weights instead of picking one device; gap-filling is unchanged (a device alone in a window counts 100 %).
>
> | Metric | Default weight | Window |
> |---|---|---|
> | Heart rate | 70 % strap / 30 % ring | 5 min |
> | Steps (window totals mixed, never summed) | 70 % strap / 30 % ring | 15 min |
> | HRV, SpO2, skin temperature | 70 % ring / 30 % strap | 30 min |
>
> - Each metric has a slider (0–100 %, 5 % steps), plus **Reset all to 50/50** and **Restore defaults**.
> - The mix is written to Apple Health **once**, carried by the device with the larger weight (a 50/50 tie
>   goes to the Priority device); the other device's rows for that window are not written. Daily summaries
>   and charts use the same mixed values. Steps: the window's stored rows are rescaled to
>   *strap % × strap total + ring % × ring total*.
> - 0 % / 100 % is exactly Priority for that metric with the 100 % device. Weights apply to what is written
>   from then on; anything already in Apple Health stays (first write stands).
> - Sleep is never averaged (stages are discrete): one device per night, as in Priority mode.
>   Active energy, exercise minutes and respiratory rate keep the Priority rules.
>
> **Compare view.** Trends ▸ **Compare** (top-right), or Profile ▸ Device ▸ *Compare devices*. Pick a metric
> (HR, HRV, SpO2, Temp, Steps, Sleep) and a day (Today, then back up to 30 days with the arrows):
> - Continuous metrics: RingConn (orange), Helio Strap (blue) and the **Combined** stream the app and Apple
>   Health use (purple, dashed), per metric window, with a legend.
> - Summary: coverage % of the windows either device recorded for RingConn, Helio Strap and Combined (100 %
>   means no holes), how many holes each device filled for the other, and the mean offset (strap − ring)
>   over the windows both recorded.
> - Sleep: both devices' stage timelines stacked on one time axis (bedtime, wake, stages), marked with
>   which night was kept and written to Apple Health.
> - With only the ring (before the strap is paired) the ring's data is shown on its own, with a note that
>   the strap's will appear once it's paired.
>
> **Code:** the rules are pure and unit-tested in
> [`OpenCircuitKit/Sources/OpenCircuitKit/DualDevice.swift`](ios/OpenCircuitKit/Sources/OpenCircuitKit/DualDevice.swift)
> (`DualDeviceTests`) and [`DualBlend.swift`](ios/OpenCircuitKit/Sources/OpenCircuitKit/DualBlend.swift) (`DualBlendTests`: weighted mix, gap-fill,
> 0 %/100 % weights, coverage and mean offset); they plug into upstream's decision-28 ownership log (`DeviceOwnershipLog.dual`), so every
> existing "who owns this time" rule sees them. App glue: `Wearable/DualDeviceMode.swift`,
> `Wearable/DualCombineSettingsView.swift`, `Trends/DualCompareView.swift`, `Store/LocalStore+DualDevice.swift`, and small hooks marked `fork` elsewhere. No SwiftData schema change.
>
> **Limits:** written without the strap in hand, so the strap side of Dual mode is untested on hardware. With the
> strap as primary, the ring's foreground Health pass runs from pull-to-refresh rather than its own screen.
> Upstream's "one device at a time" text below describes the default (Dual mode off).
>
> ### Automatic sync and Export All Data (build 113)
>
> - **Auto-sync on open.** Launching or returning to the app syncs the ring (and, in Dual mode, both devices)
>   automatically when the last sync is more than 5 minutes old; it never overlaps a running sync, live
>   measurement or workout. App-open syncs are now held only in the middle of the night (when both the sleep
>   window and the 21:00–07:00 clock floor say night), so evening and morning opens sync without tapping Sync.
>   Cold launches are covered too (SwiftUI sends no `scenePhase` change for the first `.active`).
> - **Background sync** is unchanged in design: BGAppRefresh/BGProcessing tasks
>   (`com.bayoubrains.dualcircuit.bgrefresh` / `.bgprocessing`, re-submitted at launch, after every run and
>   when the app goes to the background), the standing Bluetooth connection with state restoration, and the
>   ring's hourly wake drain. Overnight drains stay deferred to wake to protect the ring's sleep hand-off.
>   Background App Refresh must be on, and a force-quit app is not relaunched by iOS.
> - **Status:** Profile ▸ *Sync & Export* shows the last sync, the last app-open auto-sync decision and the last
>   background run.
> - **Export All Data & Diagnostics** (Profile ▸ *Sync & Export*): one `.zip` through the Share Sheet with
>   `summary.json` (version/build, device mode, blend weights, sync status, firmware, sample counts per metric
>   per device including temperature, Apple Health status), `samples.csv` (every stored reading: ISO-8601 time,
>   `ringconn`/`helio`, metric, value, unit, Health state, including the ring's app-only daytime skin
>   temperature), `sleep.csv`, `health_export_full.csv` (the upstream rich export, 30 days) and
>   `diagnostics_log.txt` (sync/background/BLE breadcrumbs and hourly temperature counts, redacted: no auth
>   keys or tokens).
> - **Skin temperature:** the ring sends it live (about every 30–60 s while connected); it is not in the
>   ring's stored history. Night-window, on-finger readings go to Apple Health as Body Temperature; daytime
>   readings stay in the app (Trends, and now the Compare view's ring line).
>
> **Attribution and license.** DualCircuit is a modified version of OpenCircuit, distributed under the same
> [PolyForm Noncommercial License 1.0.0](LICENSE) — personal, noncommercial use only.
> Required Notice: Copyright (c) 2026 Juan Perez (https://github.com/perezjuanj/OpenCircuit).
> The credits, license and everything else below are upstream's and are kept as they are.

---

**Local-first wearables: RingConn + Amazfit Helio.** No-cloud health data for the
**RingConn Gen 2/3 and Air** smart ring and the **Amazfit Helio Strap**: your iPhone reads the
metrics over Bluetooth LE, decodes them on the phone, and writes them to **Apple Health**.
Inspired by [openwhoop](https://github.com/bWanShiTong/openwhoop), which does the same for the
Whoop 4.0.

One wearable at a time: choose which one you wear on the first run, which shows its setup steps
(for a strap that isn't set up yet, it ends on the strap's setup screen, where saving the key
switches to it), or switch later in the app (Profile ▸ Device). Each device owns the time it was
chosen for, and only its readings for that time reach Apple Health and the daily totals; a night
belongs to the device you went to bed with. What the other device recorded in that time is never
written to Apple Health: the ring's readings are kept in the app, and the strap's are left on the
strap.

> **OpenCircuit** is the user-facing name (home screen / store). The Xcode target,
> the bundle id (`com.standardsoftwaresolutions.opencircuit`), and the `OpenCircuitKit` Swift package
> keep their original internal names for continuity. See [`docs/ROADMAP.md`](docs/ROADMAP.md)
> for status.

> ⚠️ **Not affiliated with RingConn, Amazfit or Zepp.** OpenCircuit is an independent
> interoperability project — not affiliated with, authorized, or endorsed by RingConn, JZ_Tech,
> Amazfit or Zepp Health. "RingConn", "Amazfit", "Helio" and "Zepp" are trademarks of their
> respective owners. OpenCircuit is **not a medical device**. Privacy: [`docs/PRIVACY.md`](docs/PRIVACY.md) · License: [`LICENSE`](LICENSE) (PolyForm Noncommercial 1.0.0).

## Why this exists

The RingConn app sends your data to RingConn's cloud (AWS, UK), and the Zepp app ties the
Helio Strap to a Zepp account. OpenCircuit keeps your data on your devices: the wearable talks
BLE straight to a client you control, which writes into Apple Health. No subscription, no
third-party server.

## See it in action

<p align="center">
  <img src="docs/images/onboarding.jpg" alt="OpenCircuit onboarding welcome screen with a RingConn ring and an Amazfit Helio Strap" width="31%" />
  <img src="docs/images/today-numbers.jpg" alt="OpenCircuit Today tab with HRV, resting heart rate, SpO2, respiratory rate, skin temperature and steps against your usual range" width="31%" />
  <img src="docs/images/sleep.jpg" alt="OpenCircuit Sleep tab with last night's stages, sleep score and sleep need" width="31%" />
</p>
<p align="center">
  <img src="docs/images/sleep-score.jpg" alt="OpenCircuit sleep score breakdown listing each factor and its weight" width="31%" />
  <img src="docs/images/breathing.jpg" alt="OpenCircuit guided breathing exercise with live heart rate" width="31%" />
  <img src="docs/images/trends.jpg" alt="OpenCircuit Trends tab with daily breakdown and all-day heart rate" width="31%" />
</p>

<p align="center"><em>Onboarding, Today, sleep and its score breakdown, guided breathing and trends. Screenshots use the app's built-in demo data, not a real person's.</em></p>

## What you get with a RingConn ring

Every metric below is decoded **on-device** from the ring's own Bluetooth stream and
written to **Apple Health** — nothing is sent to a server.

**Health metrics → Apple Health**

- ❤️ **Heart rate** — live, all-day, and during workouts
- 🫀 **Resting heart rate**
- 📈 **Heart-rate variability (HRV)** — on iOS 27 and later also as Recovery HRV
- 🩸 **Blood oxygen (SpO₂)**
- 🌬️ **Respiratory rate**
- 🌡️ **Skin temperature** (overnight)
- 👣 **Steps** + an active-energy estimate
- 😴 **Sleep** — duration plus an on-device sleep-stage *estimate* (the ring sends no
  stage labels, so staging is computed locally and clearly labeled "est.")

**Ring & charging-case status, live in the app**

- 🔋 Ring **battery %**, raw **voltage**, and **time-to-empty / time-to-full** estimates
- ⚡ **Charging detection** — knows the instant the ring is on the charger
- 🧳 **Charging-case battery %** and whether the case itself is charging
- 🖐️ **Wear detection** — auto-measurement pauses when the ring is off-wrist or charging

**How it connects**

- 🔗 **Standalone, no cloud key** — the ring's per-connection authentication is fully
  reverse-engineered (an SM3 challenge keyed only on the ring's *own* MAC), so OpenCircuit
  connects and streams on its own, with **no RingConn account or app ever needed**.
  Confirmed on a brand-new ring straight out of the box, before the official app had ever
  been installed (Gen 3, firmware FR05.005 — [issue #106](https://github.com/perezjuanj/OpenCircuit/issues/106)),
  as well as on rings already set up with the official app.
- 💍 Works with **any RingConn Gen 2 ring**, and **multiple rings per phone**.
- 🔄 Background sync, keepalive, and periodic auto-measure for continuous tracking.

## Amazfit Helio Strap

The Helio Strap stores its history on the strap and hands it over Bluetooth to an app that
proves it knows the strap's **auth key**. OpenCircuit speaks that protocol itself (Zepp OS,
written clean-room from [`docs/ZEPP_PROTOCOL.md`](docs/ZEPP_PROTOCOL.md)), so after a one-time
key setup the strap syncs with no Zepp app and no Zepp account in the loop. Only the **Helio
Strap** is supported (the app looks for that name; the Helio Ring is not tested).

**What works**

- **History sync → Apple Health.** Heart rate, HRV, SpO₂, sleep respiratory rate, skin
  temperature, steps and the strap's own sleep stages, plus active energy, resting heart rate
  and exercise minutes derived from the heart rate the same way as for the ring. Samples are
  written with the strap named as their device ("Helio Strap", Amazfit). Skin temperature is
  written only for minutes inside the strap's own sleep window when the strap was worn, and
  only between 30 and 42 °C. HRV is written as RMSSD, like the ring's, on Amazfit's statement
  that its devices measure HRV that way.
- **Background sync.** With the strap chosen, it syncs without the app being opened, through
  the same mechanisms as the ring: the app's background refresh and processing tasks, the
  optional "Sync after Sleep Focus" filter, and Bluetooth state restoration. iOS decides when
  background syncs run; hours can pass between them; pull to refresh syncs at once.
- **Nothing is deleted from the strap.** Every history round is acknowledged "keep"; the strap
  keeps its data whatever OpenCircuit does.
- **Find My Strap**: makes the strap vibrate, with Bluetooth signal strength as a distance
  hint. It stops after 60 seconds, and when you leave the screen or the app goes to the
  background.
- **Buzz the strap**: one short vibration.
- **Alarms**: the strap's alarm list, and adding, editing, turning on or off, or deleting one
  alarm at a time. OpenCircuit reads the list first and reads it back after each change.
- **Health alerts** (the strap's own high / low heart rate, low SpO₂ and relax reminders):
  shown read-only; editing them comes in a later version.
- **Live heart rate** for a minute, from the Today card.

The controls appear only when the strap reports that it supports them on that connection.

**What needs the key**

Everything above. Without a key OpenCircuit can show only live heart rate, and only if the
strap broadcasts the standard Bluetooth heart-rate signal without the key; otherwise it shows
nothing live. It never shows made-up data.

**Getting the key**

The key is created by Zepp's servers when you pair the strap in the Zepp app, so you need the
Zepp app once. If you sign in to Zepp with an **email and password**, tap **Get the key from my
Zepp account** in the strap's setup screen: OpenCircuit signs in once, reads the key, saves it and
signs out (your email and password aren't saved). Accounts that use Google, Apple or another
sign-in can't use that button; their one-time steps (a computer is needed) are in
[`docs/HELIO_KEY_EXTRACTION.md`](docs/HELIO_KEY_EXTRACTION.md). Or paste the key's 32
hexadecimal characters into OpenCircuit (spaces, colons and a leading `0x` are fine). It is
kept in the iOS Keychain on this phone only, and never shown again, logged or exported.

**Living with the Zepp app**

- Don't unpair the strap in the Zepp app; unpairing makes the key stop working.
- To let OpenCircuit connect, turn off Bluetooth for Zepp (Settings ▸ Zepp ▸ Bluetooth) or
  delete the Zepp app.

If the strap refuses the key, OpenCircuit says "Key rejected" and doesn't retry it until you
paste a new one. If another phone or app seems to hold the strap, it says "Strap busy" and
waits for you to try again (opening the app counts), or until the app is next launched, which iOS
may do in the background. That one retry per launch is how the strap comes back once Zepp lets go
of it.

**What stays in the app**

- **Stress** and **PAI** are shown in the app only: Apple Health has no type for them.
- The strap's own daily resting heart rate is kept on the phone but not written; Apple Health
  gets one resting heart rate a day, derived from the strap's heart rate like the ring's.

**Limits in this version**

- **One device at a time**: while the strap is chosen, the ring isn't scanned for, connected
  or synced, and the other way round.
- **No sleep stages for nights the strap didn't stage.** OpenCircuit uses the strap's own
  staging; a night the strap has no staging for is not staged, stored or written.
- **The strap's first sync starts when you switch to it.** Only on a phone that never used a ring
  does it reach back 7 days. So switch to the strap before bed if you want it to have tonight.
- Workouts recorded on the strap aren't imported.

## Use it alongside Bevel or Athlytic

OpenCircuit writes **standard Apple Health data types**, so any app that reads from
Apple Health can use your RingConn data — including recovery/readiness apps like
**Bevel** and **Athlytic** (both on the App Store), which normally pull from an Apple
Watch, Oura, or Whoop. OpenCircuit becomes the bridge:

```
RingConn Gen 2  →  OpenCircuit (BLE, on-device)  →  Apple Health  →  Bevel / Athlytic
```

Wear your RingConn, let OpenCircuit sync it to Apple Health, and get Bevel's or
Athlytic's recovery, readiness, strain, and sleep insights on top of **ring** data —
no Oura or Whoop subscription required.

The Helio Strap's data, HRV included, reaches Apple Health the same way.

## Local-first by design

- **Nothing leaves your phone** except the data you choose to write into Apple Health.
- **No RingConn cloud account, no subscription, no third-party server** — the ring talks
  BLE straight to a client you control. The Helio Strap needs a Zepp account once, to get its
  key (the optional in-app lookup is the only time OpenCircuit contacts Zepp); after that
  OpenCircuit talks only to the strap.
- All decoding and analytics run **on-device**; raw BLE captures used for protocol
  reverse-engineering are gitignored and never committed — only decoded *findings* live
  in [`docs/PROTOCOL.md`](docs/PROTOCOL.md) (RingConn) and
  [`docs/ZEPP_PROTOCOL.md`](docs/ZEPP_PROTOCOL.md) (Helio Strap).

## Architecture

```
┌─────────────────────── iOS App (Swift) — Phase 3+ ─────────────────────┐
│  CoreBluetooth  →  RingConn codec | ZeppKit  →  Analytics  →  HealthKit │
│                          ↕                                              │
│                    Local store (SwiftData) ── sync cursor              │
└────────────────────────────────────────────────────────────────────────┘
        ▲ protocol spec produced by ▼
┌──── desktop/  RE workbench (Python + bleak) — Phase 1–2 (current) ──────┐
│  sniff app traffic → dissect → replay commands → decode each metric     │
└─────────────────────────────────────────────────────────────────────────┘
```

Only openwhoop's **analytics** (sleep/HRV/strain detection) port across devices;
its BLE transport and packet parser are Whoop-specific and are rewritten here.
HealthKit only exists on iOS, and iOS BLE must use CoreBluetooth, so the final
data-writing app must be native Swift — the desktop workbench is the throwaway
tool that decodes the protocol first.

## Layout

| Path | What |
|---|---|
| `desktop/` | Python + `bleak` reverse-engineering workbench (Phase 1–2) |
| `desktop/captures/` | Raw BLE capture logs (gitignored) |
| `docs/PROTOCOL.md` | Living protocol spec — the primary deliverable of Phase 1 |
| `docs/ZEPP_PROTOCOL.md` | Amazfit Helio Strap (Zepp OS) clean-room protocol spec |
| `docs/HELIO_KEY_EXTRACTION.md` | Getting the Helio Strap's auth key |
| `docs/REVERSE_ENGINEERING.md` | How to capture and decode traffic |
| `docs/HEALTHKIT_MAPPING.md` | Each metric → its HealthKit type |
| `docs/ROADMAP.md` | Phases and current state |
| `ios/` | Swift app (created in Phase 3) |
| `ios/OpenCircuitKit/Sources/ZeppKit/` | The Helio Strap's protocol (auth, framing, history fetch, controls) |

## Get the code

```bash
git clone https://github.com/perezjuanj/OpenCircuit.git
cd OpenCircuit
```

## Quick start (desktop workbench)

Decoding an existing capture needs **no setup at all** — `decode-log` and the converter are
pure stdlib and run on the Python that ships with macOS:

```bash
cd desktop
python3 -m opencircuit decode-log captures/btsnoop_hci.log   # parse an Android HCI capture
python3 pcap_to_btsnoop.py capture.pcap                      # iPhone/Mac capture → btsnoop
```

Talking to a ring live needs `bleak`, and so needs a virtualenv:

```bash
cd desktop
python3 -m venv .venv-live
.venv-live/bin/pip install --upgrade pip      # macOS seeds pip 21.2.4, which can't
.venv-live/bin/pip install -r requirements.txt  # install the prebuilt pyobjc wheel

.venv-live/bin/python -m opencircuit scan     # find the ring, list services/characteristics
.venv-live/bin/python -m opencircuit listen   # connect and log every notification (hex)
```

> The checked-in `desktop/.venv` is Python 3.9.6 — make your own as above rather than
> reusing it. (On Windows the activate script is `.venv-live\Scripts\activate`.)

## Credits

**Onboarding.** The redesigned first-run flow (welcome, your wearable, getting started,
permissions, before you start) and the Zepp sign-in sheet that gets the Helio Strap's key were
designed by [Afsal (@afsalrahman92)](https://github.com/afsalrahman92), who delivered them as
SwiftUI. The strap's setup screen opens the same sheet. Thank you, Afsal.

## License

OpenCircuit is licensed under the [PolyForm Noncommercial License 1.0.0](LICENSE). You may
use, study, modify and share it for any noncommercial purpose (personal use, research,
hobby projects, education, charities and the like). Selling it, or using it in a commercial
product or service, is not allowed without a separate license from the copyright holder.

Copies released before this change were published under the MIT License and remain
available under it. Third-party code keeps its own license (see
[`docs/THIRD_PARTY_NOTICES.md`](docs/THIRD_PARTY_NOTICES.md)).

## Legal / safety

For interoperability and personal data ownership. You own the wearable and your data.
Don't redistribute RingConn or Zepp firmware or proprietary assets. The BLE protocol facts
in `docs/PROTOCOL.md` are observations of traffic from your own device; `docs/ZEPP_PROTOCOL.md`
is a clean-room specification with the source of every claim.
