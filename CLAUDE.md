# CLAUDE.md: Point & Shoot

Working guide for any agent session on this repo. **Read §0 first, then the invariants below.** Keep this file lean — only load the deeper docs below when your task actually touches them.

### When to load other docs
| Doc | What's inside | Load when / why |
|---|---|---|
| `README.md` | Full user-facing feature list, controls, looks, library & editor behavior, build steps | Before changing user-facing behavior or copy (keep it in sync when features change). |
| `docs/film-looks.md` | Complete film calibration history, Chromagraph & Golden 200 fits, engine 1–7 math, grain measurements, tuning loop, pitfalls, cloud Linux `swiftc` tricks | Whenever tuning/adding a film stock, touching `FilmModel`/`FilmPipeline`/`FilmGrain`, changing RAW develop brightness, or running `scripts/print-look.py` / `phromagraph.py` / `roll-match.py`. |
| `docs/film-looks-research.md` | Color science background (Yedlin, subtractive dye density, Vision3/2383, halation, grain) with sources | When designing new film math or questioning why looks use structure/dye density instead of tints. |
| `docs/chromagraph-reference.md` | Observed Chromagraph Camera 1.6.1 UI, controls, flows, and Preferences spec | When making UI/UX decisions on camera, viewer, editor, or Preferences conventions. |
| `docs/looks-contact-sheet.jpg` | Visual contact sheet comparing looks across test scenes | When visually checking look spacing or color signatures. |
| `CLOUD_BUILD.md` | Browser-only TestFlight & App Store Connect secret setup | Only when troubleshooting TestFlight/CI signing or onboarding cloud builds. |

---

## 0. How to work on this repo (UI, code, perf, proof)

Treat this as pointers for how to think, not a rigid checklist. Every change should leave the app **simpler, faster, more real, and closer to what the owner actually wants** — and proven, not assumed.

### Intent & zooming out first
- **North star:** a fast, honest RAW camera with film looks that feels like a real camera when you want control and a point-and-shoot when you don't — plus a clean, non-destructive editor you understand in 2 seconds.
- **Recency bias on owner feedback:** newer owner notes win over older ones. Treat specific mentions (*"like X or Y"*) as pointers to the vibe, not literal orders; if a literal request works against the owner's real intent, say so and explain why.
- **Zoom out before adding:** AI sessions tend to pile layer onto layer without questioning the core abstraction. Before adding a slider, toggle, branch, or fallback, ask whether the underlying abstraction is wrong and whether a simpler design makes most of the work disappear. Fix root causes one level up, never symptoms.
- **Think in options for big changes:** consider genuinely different designs (from safe to radical) before committing, and perfect one small vertical slice end-to-end before scaling.

### UI & editing controls (dead simple)
- **2-second rule:** anyone looking at a screen or panel for 2 seconds should know what's happening and what their choice is. If it needs a paragraph to explain, simplify the UI first — don't patch confusion with more copy or subheaders.
- **Beauty means removing:** one thing per screen, one decision at a time. Put the essential ~20% upfront and keep deep/pro controls behind clean progressive disclosure (one switch, not a wall of toggles). Never stack overlapping controls that fight each other or split one concept across multiple tools/tabs.
- **One visual language everywhere:** one accent color, consistent spacing, icons, slider units, and wording across Camera, Viewer, Grid, Editor, and Preferences. Nothing jumps, flickers, shifts, clips, or overlaps across small and large iPhones.
- **Direct, forgiving controls:** every tappable element needs a full-frame `contentShape` and ≥ 44 pt tap target; double-tap sliders/dials, and the editor's sub-tab pills (all their controls, `EditorView.resetSubTab`; not the tool tabs), to reset to the active look's real default; every edit pushes one Undo step; popups dismiss on outside tap; buttons disable while busy so nothing fires twice.
- **Actually look at it:** check real renders/screenshots across screen sizes like a first-time user before calling UI work done. Watch out for generic "AI slop" layouts, cramped panels, and cringe taglines.

### Coding & architecture (ruthless simplification)
- **Delete > edit > add:** the burden of proof is on *keeping* code, settings, flags, caches, retries, fallbacks, or duplicate paths. If removing something breaks nothing and slows nothing down, leave it deleted.
- **One source of truth:** define each piece of state, slider metadata, default value, and formatting rule in one place; never duplicate arrays or mirror state across views.
- **Strict, obvious types:** prefer enums (discriminated unions) and exhaustive `switch`es over string keys or loose optionals so adding or removing a case is a compile error everywhere it matters. Keep flows easy to trace end-to-end without scattering logic across indirection layers.
- **Back-compat lives in decoding, not dead UI:** keep old saved photos and settings working through `TolerantJSON` and pinned film tunings (`FilmRecipe.tuning`), never by leaving obsolete UI controls or dead production code around.

### Performance ("smooth as butter")
- **Main thread is UI only:** camera session, disk I/O, ZIP/export, and RAW decoding stay off the main thread. Never block interaction with an empty wait; show real progress (`x of N`) on batches.
- **Viewfinder & viewer discipline:** drop preview frames instead of queueing when the GPU is busy. Isolate fast-changing state (`histogram`, `meterOffset`, live exposure readouts, filmstrip scrubbers) inside tiny leaf views so parent screens never re-render on every tick.
- **Editor rendering:** slider drags cost one Core Image GPU pass on a downsampled source; zoom/pan and crop gestures draw a cached bitmap (not the RAW graph per frame); full-resolution RAW renders happen only on zoom-in, save, or export.
- **Measure before caching:** caches, queues, and background jobs are guilty until proven faster. Delete any optimization that doesn't measurably improve frame rate or latency.

### Proof over confidence
- **Proven vs guessed:** for every claim, state whether it is proven (ran tests, measured, saw pixels) or guessed, and state explicitly what wasn't checked (e.g. simulator can't decode RAW or run AVFoundation capture).
- **Lie-detector checks first:** verify obvious invariants (untouched controls produce zero diff, defaults match the active look, numbers/units match across screens, undo restores exact state).
- **Test cold flows, not just a happy path:** run unit tests and simulator UI tests (`scripts/ui-tests.sh`), exercise edge cases (cancellation, double-tap reset, small screen fit, background/foreground), and compare before vs after so quality never regresses.

### Communicating with the owner
- **Plain English, bottoms up:** first sentence summarizes the whole thing; no filler or padding. If using a technical term, explain it plainly first and put the term in parentheses.
- **Hyper-concrete:** cite real numbers, direct quotes, and exact file paths.
- **Numbered lists for decisions:** uniquely number items the owner might react to (so they can reply `"1. yes 2. drop"`), batch fork-in-the-road questions upfront, keep working on anything independent of their answers, and end decision messages with an easy *"Or should I just go ahead?"* escape hatch.

---

## 1. Project & build basics

- **Stack:** native iOS 17+ (Lock Screen / Control Center extension needs iOS 18), SwiftUI + AVFoundation + Core Image on Metal. Stills-only, RAW-only, in-app library (`ShotStore`) with non-destructive grades (`EditRecipe`) and export to Photos.
- **Layout:** `PointAndShoot/` (app), `Shared/` (shared with extensions), `PointAndShootWidgets/` (Control Center / Lock Screen control), `PointAndShootLockedCapture/` (locked capture extension), `PointAndShootShare/` (share extension: copies shared RAWs into the App Group `group.$(APP_BUNDLE_ID)` inbox, `ShareInbox`; the app imports them on activation, `SharedImport`), `PointAndShootTests/`, `PointAndShootUITests/`, `scripts/`, `docs/`.
- **Xcode project rules:**
  - Folders use Xcode synchronized groups (`objectVersion 77`): adding a Swift file needs no `.pbxproj` edit.
  - `Info.plist`s and `PointAndShoot-Bridging-Header.h` live in `Config/` (outside synced folders) to avoid duplicate-output errors. `App/ObjCExceptionCatcher.{h,m}` (`PSCatchException`) is the app's only Objective-C (catches AVFoundation ObjC exceptions).
  - `APP_BUNDLE_ID` drives the app and both extensions. Never override `PRODUCT_BUNDLE_IDENTIFIER` on the command line (it would overwrite the extensions' IDs).
  - Code in `Shared/` touching app-only types must sit inside `#if !APP_EXTENSION`.
- **Commands:**
  ```sh
  scripts/ui-tests.sh          # simulator UI + unit tests (same as CI)
  scripts/deploy-iphone.sh     # pull logs + ML metrics, build Release, sign, install, launch on connected iPhone
  scripts/iphone-logs.sh       # pull diagnostics.log + crashes and update logs/iphone/ml-metrics.md
  # Unsigned device compile (exact CI check):
  xcodebuild build -project PointAndShoot.xcodeproj -target PointAndShoot -sdk iphoneos \
    -configuration Debug CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
  ```
- **ML & Masking metrics:** Every log pull (`scripts/iphone-logs.sh` / `scripts/deploy-iphone.sh`) runs `scripts/ml-metrics-report.py` to generate `<pull>/ml-metrics.md` and update cumulative `logs/iphone/ml-metrics.md` from `[perf] mlperf` lines (see `docs/ml-metrics-guide.md`).
- **CRITICAL — NEVER run `devicectl device copy to --remove-existing-content` (or `devicectl device copy to` / `device uninstall`) on a device:** Despite Apple's `--help` claiming `--remove-existing-content` only applies to directories, iOS CoreDevice wipes the **entire** `appDataContainer` (destroying all user photos and data). Only ever use read-only `devicectl device copy from` / `device info files` or `devicectl device install app` against a live iPhone. `scripts/check-device-safety.sh` enforces this in CI, `scripts/ui-tests.sh`, and `scripts/iphone-common.sh`. To clear logs, use in-app **Preferences → Diagnostics → Clear**.

---

## 2. Load-bearing architecture & invariants

### Threading & language mode
- **`sessionQueue`** (serial): all `AVCaptureSession` / `AVCaptureDevice` setup and `lockForConfiguration` (`withLockedDevice`).
- **`dataQueue`** (serial): viewfinder sample buffers.
- **`PreviewRenderer.renderQueue`**: GPU preview rendering; frames drop when busy. Histograms run on a utility queue every 5th frame.
- **Main thread:** every `@Observable` UI property.
- **`SWIFT_VERSION = 5.0`** is intentional; don't flip to Swift 6 strict concurrency casually.

### Camera & capture
- **Physical lenses, not virtual multi-cam** (except All-lenses mode): manual controls and Bayer RAW are reliable per physical lens; labels are relative zoom (`LensZoom`: 0.5 / 1× / 2 / 3 / 5). Pinch works in relative zoom (`setRelativeZoom`) and switches glass at each lens's number (`LensZoom.lensIndex`: up 3% past it, down as soon as the lens can't zoom out), with a reconfigure blur instead of Apple's seamless virtual-device switch; a pinch during the switch is applied after it. Apple's virtual device also falls back from the telephoto to the main camera when the subject is closer than the telephoto focuses; ours offers it instead (`NearFocusWatch`: autofocus resting at lens position ≤ 0.03 for 0.6 s → `tooCloseLens` → "use 1× lens" chip → `useMainLensForCloseFocus`, the main lens at the same relative zoom).
- **Custom Metal preview** (`PreviewRenderer`) is portrait-fixed (back `.right`, front `.leftMirrored`); `devicePoint(fromViewPoint:)` must stay consistent with that orientation.
- **Orientation under Rotation Lock:** `CameraController.captureRotation` falls back to gravity (`MotionManager.bucket`, swapped for front camera) when iOS's rotation coordinator disagrees. Sign: `bucket` +90 = phone turned counter-clockwise (top to the left, Core Motion gravity x ≈ −1), which is SwiftUI's clockwise `rotationEffect(+90°)` for upright icons and the back camera's 0° (`testTopToTheLeftIsPlus90`; it was flipped until Dec 2026 and numbers read upside down). Restart `motion.start()` whenever the app becomes active (even while the library is open) and when the library closes.
- **RAW-only capture (`PhotoPlanner.decide`):**
  - ProRAW ("Cleaner") is default (multi-frame, zoom works, `.quality`, 12 or 48 MP). `CameraController.proRAWActive` is exactly `shootsProRAW`; never infer capture RAW type from what the output happens to offer.
  - Bayer RAW ("Faster") is opt-in: forces `.speed`, 12 MP, and **locks zoom at 1×** (`zoomLocked = !shootsProRAW`) — AVFoundation throws an ObjC exception on Bayer RAW with `videoZoomFactor > 1`.
  - Non-Pro iPhones learn `proRAWAvailable = false` from the main camera and shoot Bayer RAW with no per-shot toast.
  - All capture decisions live in pure `PhotoPlanner.decide` (tested across hardware × settings × zoom in `PhotoPlannerTests`). Burst is off for RAW.
  - `suspendForBrowsing()` waits for `capturesInFlight == 0` before stopping the session so in-flight captures aren't dropped.
  - Shutter priority (`S`) is our own 15 Hz meter loop adjusting ISO from `exposureTargetOffset` (`gain 0.6`).
- **Control strip:** the owner wants all 6 readouts (`FOCUS / WB / ISO / SHUTTER / EV / LOOK`) visible in one row — don't hide them behind a PRO/More toggle (tried and reverted).
- **Experimental camera features** live in `Preferences → Camera → Experimental`, each behind a `CameraSettings` bool until graduated:
  - **Stacked RAW was removed (Dec 2026).** Its photos still develop the same: `Shot.stackUnderexposure` / `Shot.shadowBiasStops` and `EditRecipe.rawHeadroom` stay in decoding and the develop (shadow bias ÷ `2^k`, film headroom). Don't add capture code back for them.
  - **All lenses at once** (`AllLensesCapture`): virtual device at ultra-wide `1×` zoom so constituent photos aren't cropped; disables ProRAW on output when it blocks constituent delivery.
  - **White balance eyedropper** (`WhiteBalancePick`) and **Exposure warnings** (`ExposureCheck`: live pre-look stats + post-shot `RawExposureCheck` on the actual pixel buffer).

### Screen orientation
- **Info.plist is portrait-only** (the app always launches upright); `AppDelegate` answers iOS from `ScreenOrientation.screen` (`camera` / `viewer` / `editor`). Only the viewer (and its grid, sheets and menus) turns sideways; the camera and editor stay upright.
- `CameraView` sets `.viewer` 450 ms after the viewer opens (once it has slid over the camera, so the camera never lays out sideways) and `.camera` as it closes. `PhotoViewer.edit` sets `.editor` and, when sideways, waits for the turn upright before presenting the editor; the editor's `onDismiss` sets `.viewer` again. Never open the editor by setting `editing` directly. iOS turns by itself only when the current orientation stops being allowed, so `ScreenOrientation.apply` asks (`requestGeometryUpdate`) for upright, and for sideways when the viewer becomes allowed with the phone already held sideways (`UIDevice.orientation`, which iOS stops updating under Rotation Lock).
- Sideways (`verticalSizeClass == .compact`), the viewer's bars are one row each; the pager re-lands on its photo after a turn (`onGeometryChange` → `scrollTo`); the grid uses `RollGrid.columns` (adaptive, 4 upright on every iPhone, ~8 sideways). `LandscapeTests` covers all of it, including every editor tool opened from a sideways viewer. Sideways screenshots use `XCUIScreen.main.screenshot()`; `app.screenshot()` crops a sideways simulator to a turned corner.

### Library & persistence
- **`ShotStore`** (main-actor) is the sole source of truth. RAW originals live in visible Files-app folders under the active library root (`LibraryLocation.shared.activeRoot`: either `Documents/`, `On My iPhone → Point & Shoot`, or a user-picked external folder via security-scoped bookmark that survives deleting the app): `Permanent/`, `Temporary/`, `Recently Deleted/` with clean capture-dated filenames (`PS_YYYYMMDD_HHMMSS.dng`). Keeping, trashing, and restoring are atomic `mv` operations between those three folders; `load()` migrates legacy `Application Support/Shots/<uuid>/original.*` files + legacy JSON sidecars and reconciles manual moves made in Files. Durable metadata (`Library/settings.json` via `PersistedSettingsStore`, `Library/albums.json`, and `Library/Shots/<uuid>/{shot.json, recipe.json, versions.json}`) lives inside `<libraryRoot>/Library/` so moving or reconnecting the folder restores everything; regenerable caches (`capture.jpg`, `preview.jpg`, `thumb.jpg`, `people.mask`, version previews) stay in private `Application Support/Shots/<uuid>/` (excluded from backup). Image caches key on `id + Shot.revision`; renders serialize on `BakeQueue`; deletes run async.
- **Tolerant decoding (critical):** Swift's synthesized `Decodable` fails on missing keys even with default values. Always decode stored settings with `CameraSettings.decodeSaved` and recipes with `EditRecipe.decodeSaved` (`TolerantJSON`), never plain `JSONDecoder`. Make new recipe/settings fields optional or defaulted. Arrays aren't merged by `TolerantJSON`, so recipe masks go through `EditMask.tolerant` (each mask filled from its kind's defaults; an unreadable one is dropped alone, never the recipe).
- **Favorites, albums & tries:** `Shot.favorite` (hearting also Keeps). In-app albums (`Album`, `albums.json` in the shots root, read tolerantly by `AlbumCodec`; Favorites is `Album.favoritesID`, members = hearted photos) hold named tries (`AlbumTry`: a look or copied grade). A try's edit of each photo is that photo's `EditVersion` tagged `tryID` (one place an edit lives; it shows in Versions too), made on first show for photos added later (`ShotStore.tryVersion`). Main is never touched except by Make Main (`applyTryToMain`). "Album" means in-app; exporting to a Photos album is always labelled "Photos Album".
- **Grid selection:** hold-drag and Select-mode sweeps are UIKit recognizers on the grid's `UIScrollView` (`GridSelectGestures`); near the top or bottom edge they scroll the grid (`GridAutoScroll`, a display link) and the run keeps following the finger, like Photos. A finger over the pinned day header counts as the row below.
- **Settle race rule:** a fresh shot's first develop (`ShotRenderer.prepare`) settles RAW defaults and film exposure, but must only write back if `recipes[id]` wasn't edited meanwhile.
- **Retention & Trash:** unkept shots move to Trash 30 days after `retentionStart` (latest of taken/added/restored-past-due); Trash empties after 30 days. `storeForever` ("Store New Photos Forever") works only through Keep: while on, `ShotStore.keepsNewPhotos` tags every photo added (captures, all-lenses, Lock Screen, imports) Keep; photos already there keep their countdown and "N days left". Turning it on asks "Keep All Existing Photos" / "Only New Photos"; off changes nothing already taken. It used to pause the sweep for the whole library (the owner: existing photos lost their countdown), so the first sweep after that update, with it on, gives unkept photos already past due a fresh 30 days once (`graceForStoreForever`). Lock Screen shots park in `sessionContentURL` and import on next launch (`LockedCaptureImporter`).

### Editor, film looks & color pipeline
See `docs/film-looks.md` for calibration math, stock fits, and the tuning loop. Non-negotiable invariants:
- **RAW-only brightness rule:** everything that renders a photo comes from the RAW and its saved camera settings — never from the viewfinder. The viewfinder only *predicts* the photo (`ViewfinderMatch`), and grain stays out of the live viewfinder.
- **Older photos never change:**
  - `FilmRecipe.tuning` pins the full `FilmStock` when picked; `FilmRecipe.engine` pins the math version (currently `7`; `nil` = `1`).
  - Never edit or regenerate `FilmStock+Legacy.swift` (`FrozenTuningTests` checks fingerprints).
  - Never reuse a retired look ID (`Look.retired`).
  - Optional `FilmStock` fields whose absence means "off" must be listed in `FilmStock.offWhenMissing` so `decodeSaved` never backfills them onto old pinned tunings.
- **Stock source of truth:** edit `scripts/{print-stock,phromagraph-stock,film-looks}.json`, run `scripts/print-look.py export-swift` to regenerate `FilmStock+Stocks.swift` (never hand-merge it), then run `scripts/print-look.py parity` (Swift vs `scripts/filmmodel.py`, tolerance `1e-5`). Keep Print and Phromagraph separate; keep `FilmModel.swift` Foundation-only for Linux `swiftc`.
- **LUT & Core Image invariants:**
  - Minimum 3D LUT size is `48³` (`40³` bands). `FilmPipeline.tableCapacity = stockCount + 6` so LOOK-strip previews don't evict viewfinder tables.
  - Force `CIRandomGenerator` alpha to `1` before any `CIColorMatrix` (both film and plain-photo grain — un-premultiplication blows values up to `~10⁵`).
  - Film looks keep the RAW's own sharpness/detail (`EditPipeline.filmTexture`).
  - Film Highlight Recovery, Sky Exposure, darkening People/Foreground, and old protected stacks keep `EditPipeline.recoveryHeadroom` (3 stops) out of `CIRAWFilter` so skies don't clip before film.
  - **Black Point** (`rawBlackPoint`) is clamped `0…100` (past `~1000` Core Image turns white).
  - **On-device ML models** (`MLModelID`) download from a pinned commit (`revision`) and every file must match `MLModelID.sha256` before it's compiled; update both together.
  - **Masks & Apple Tone:** `PeopleMask` prefers ProRAW Apple semantic mattes (`DNGReader.semanticImage`) over Vision and caches `people.mask` per shot. Apple Tone is a switch + Amount blend (`appleToneOn` / `appleToneMix`); old `localTone`, `rawLTM`/`rawBoost`, and `subject*` fields remain in `EditRecipe` for back-compat only.
  - **Photos-style Crop (`CropGeometry` / `CropController`):** gestures and springs transform a cached bitmap (`cropBaseRevision`) without re-running the grade; grade commits once on gesture end.

---

## 3. SwiftUI / iOS gotchas, testing & diagnostics

- **Tap targets:** SwiftUI hit-tests only drawn pixels. Every custom button needs a full-frame `contentShape` and ≥ 44 pt target (`PressScaleStyle` adds `contentShape(Rectangle())`; `.plain` buttons must add their own). Bottom camera controls need a hit-testable background so gaps never fall through to tap-to-focus.
- **One presentation per view (iOS 26):** never chain multiple `.sheet` / `.fullScreenCover` modifiers on the same view (silently blocks later sheets). Hang each off its own button or a dedicated `Color.clear` in `.background { … }`.
- **Haptics:** always go through `Haptics` / `camera.haptic` (reuses pre-warmed generators; never allocate generators per tap).
- **UI & unit tests:**
  - UI tests launch with `-uitest` (`TestHooks`: skips camera/permissions/intro, supports `-uitest-seed N` and `-uitest-intro`; seeded photos are 4:3 wide except every second one, upright 3:4). Add accessibility identifiers to new controls and off-center tap tests for custom buttons. Tests that turn the simulator (`XCUIDevice.shared.orientation`) must turn it back upright in `tearDown`.
  - **Screenshots from CI:** a UI test's `XCTAttachment` with `.keepAlways` (and every failure screenshot) is exported by `.github/scripts/export-screenshots.py` into the `screenshots` artifact (`gh run download <run> -n screenshots`): use it to show the owner visual changes without a Mac.
  - **Simulator limitation:** `CIRAWFilter` cannot decode RAW in the simulator (returns 0×0) and there is no camera. Keep capture/edit logic pure and unit-tested (`PhotoPlanner`, `RollLogic`, `ZoomMath`, `CropGeometry`, `FilmModel`, `ExtraGrades`, `DNGReader`). Every device bug gets a simulator-reproducible test where possible.
- **Diagnostics & Energy (`Diag`, `EnergyLog`):** log meaningful lifecycle, capture, develop, and error events (`Diag.log`/`Diag.error`), never per frame. Logs persist to `Application Support/diagnostics.log`:
  - **Crashes are written as they happen:** ObjC exceptions (`NSSetUncaughtExceptionHandler`) and signals (Swift traps, bad access, abort) via `App/CrashSignals.c`, plain C using only async-signal-safe calls. Never add Swift, allocation, locks or `printf` to that handler.
  - **`diagnostics.state`** records foreground/background/crashed, so the next launch notes an iOS kill while open (memory, watchdog). A new build is ignored, because a redeploy closes the app. MetricKit adds crash stacks and daily exit counts later.
  - **Pulling logs from a phone:** `scripts/iphone-logs.sh` (devicectl copy of the log plus iOS `.ips` reports into gitignored `logs/iphone/`; `live` streams via `PS_LOG_CONSOLE=1`). `deploy-iphone.sh` pulls before each install. The owner can paste or attach a pulled log in chat; never commit one. `DiagnosticsView` uses `UITextView` (SwiftUI `Text` stalled on 3,000 lines). GPS uses 10 m accuracy / 10 m distance / 5° heading filter to limit battery drain.

---

## 4. CI, git & agent workflow

- **Branches & PRs:** one focused PR per fix/feature on `claude/<topic>` from a freshly fetched `origin/main`. Owner has authorized merging your own PRs with merge commits once **Build** is green. Don't put model names in commits or PRs. Update `README.md` and this file when behavior changes.
- **Branch protection & CI (`build.yml` / `testflight.yml`):** `main` requires the `build` check (auto-merge with merge commits works once opened). `build.yml` runs unsigned device compile + full simulator test suite on `macos-15`. macOS runners are scarce on the free plan — batch pushes and cancel superseded runs. A PR with merge conflicts gets no CI run; merge `main` in first.
- **Cloud container / GitHub quirks:**
  - Cloud Linux containers have no iOS SDK (`swiftc` only compiles Foundation-only files like `FilmModel.swift`; UIKit/AVFoundation files are `-parse` only). Say "parses" or "compiles in CI", never "works".
  - If `gh` GraphQL fails, use `gh api` REST (`pulls` POST, `pulls/N/merge` PUT).
  - Clones are shallow/single-branch; fetch other branches by name and push with `-u`.
- **Visual changes:** send before/after contact sheets or screenshots — the owner reacts to pictures. Keep durable scripts in `scripts/`, not scratchpad.
