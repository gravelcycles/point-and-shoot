# CLAUDE.md: Point & Shoot

Handoff and working notes for any Claude session on this repo. Claude Code loads this file
automatically. **Read it fully before changing anything.**

---

## 1. What this is

**Point & Shoot** is a native iPhone camera app (SwiftUI + AVFoundation + Core Image on
Metal, iOS 17+). It's built for someone who thinks like a photographer and
cinematographer.

**The owner's brief:**
- "Smooth as butter."
- RAW on/off, and Apple's computational processing on/off.
- All the normal camera features.
- A Snapseed-style editor that saves back to the camera roll.
- Video for cinematographers.
- GPS that works in airplane mode.
- Updates that land on the phone with no effort (TestFlight).

**Status:** feature-complete first version. It compiles in CI (Xcode 26.3, unsigned). On
2026-11-13 `scripts/deploy-iphone.sh` built, signed (Xcode 26.6, the owner's free Personal
Team `D5STMWZ849`) and installed all three targets on the owner's iPhone 12 Pro (iOS 18.7.3).
**Nothing has been exercised on the device yet.** The next phase is device testing, with one
fix PR per problem. Expect runtime issues even though it builds cleanly; see §8.

Git history: merged into `main` so far:

| PRs | What |
|---|---|
| #1 | the whole app |
| #2 | colour mixer |
| #3 | Lock Screen camera and Control Center |
| #4–#7, #13 | docs, deploy script, icons |
| #8 | tap targets and simulator UI tests |
| #9 | the Print look and Print mode |
| #10 | CI runner usage |
| #11 | top-bar redesign, filters, multi-select |
| #12, #14 | one-row controls, PRO toggle dropped |
| #15 | every filter a film stock, with split toning |
| #16 | silent shutter |
| #17 | the Print/Zero "Couldn't save" fix |
| #18 | crash shooting zoomed in with Bayer RAW (zoom locks at 1×) |
| #19, #23, #29, #30 | deletes in every state, diagnostics log |
| #20 | grainy Print photos: noise reduction and grain |
| #21 | film-look handoff notes (`docs/film-looks.md`) |
| #22 | Print photos match the viewfinder's brightness |
| #24–#26 | RAW pairs save; shots never stuck on "Developing…" |
| #27 | unit, Photos integration and roll UI tests in CI |
| #28 | photos keep the film tuning they were made with |
| #31 | zoom like Photos in the viewer and editor |
| #34 | Phromagraph: a filter fitted to Chromagraph's own renders |
| #36, #38 | engine 2's measured un-render; Looks with structure and named sets |
| #41 | brightness against Chromagraph: editor matching (superseded by #42) |
| #42 | film looks develop from the RAW alone, at a fixed +1.86 EV |
| #43 | Plain live view: video HDR off, global tone mapping in Print/Zero (experimental) |

The film-look work has its own handoff notes: `docs/film-looks.md`.

| #44 | the viewfinder predicts the RAW photo (`ViewfinderMatch`) |
| #48 | per-shot exposure in Diagnostics; film looks develop in SDR |
| this merge | **the redesign becomes the app** (was `claude/raw-studio`, "P&S Studio") |

**The redesign is the app (2026-11-18).** The Chromagraph-style rework built on
`claude/raw-studio` (#32 library, #33 editor, #35/#37 looks, #39 Preferences, #40
import/archive, #45–#47 and #49 device-testing fixes) merged into `main` at the owner's
call: "let's make that the default now. no more 2 apps". Reference for what was copied:
`docs/chromagraph-reference.md`.
- **What it is:** RAW-only capture, an in-app library with Keep/Trash/30-day retention,
  export to Photos, a Looks/Tone/Color/Texture/Crop editor, three-tab Preferences, RAW
  import and zip archives, and the cinematic looks. The Photos-based roll (`RollStore`)
  is gone.
- **Identity:** the Studio-only bundle ID (`….pointandshoot.studio`), name ("P&S Studio")
  and tan icon were reverted, so it installs over the old Point & Shoot. Photos still in
  the separate P&S Studio app stay there: Archive RAW → zip from Studio, then Import
  Archive here. `scripts/deploy-iphone.sh` reads the bundle ID from the project.
- **Branches:** work on `claude/*` from `main` again; `claude/raw-studio` is retired.

**Simplified for release (2026-11-24, `claude/camera-simplify`).** At the owner's call:
- **Video is gone** ("remove video as well. doesn't even show up in photos taken lol"):
  Video mode, `VideoRecorder`, recording UI, the video format panel and settings, the Log
  view LUT, the 180° shutter lock, audio capture and the microphone permission, the "Record
  a Video" shortcut and the "Record Video" control. The video data output stays: it feeds
  the Metal viewfinder.
- **Print is no longer a mode or a look** ("remove print as a main mode and as a look"):
  `CaptureMode` is gone (Photo is the only mode, no mode picker), and Print left `Look.all`.
  Photos made with Print render exactly as before and are still called Print
  (`Look.retired`, `Look.printLook` builds its recipe; `FilmStock.printLook` stays the
  default stock and the base of the others).
- **Old settings still load:** removed keys (`mode`, `printPlacement`, `frameRate`, …) are
  ignored by `TolerantJSON`. A camera saved in Print mode, a Print capture look and a
  Default Grade on Print move to Phromagraph (the grade as Phromagraph is designed, via
  `Look.movingOffRetired`, like any retired look); one saved in Video opens in Photo.
- **Lens chips read 0.5 / 1× / 2 / 3** (zoom relative to the main lens, `LensZoom`), not mm.
- **Phones without ProRAW** (non-Pro): `CameraSettings.proRAWAvailable`, learned from the
  main camera's photo output and saved, makes every photo Bayer RAW with no per-shot toast;
  the pickers show "Bayer RAW" and say ProRAW needs an iPhone Pro.
- **Preferences tidied:** the Film Controls Update section is gone (migration stays on;
  `FilmMigration.enabledKey` is still read), and so are the video and Print settings.

---

## 2. First session on the Mac: start here

### Prerequisites
- **Xcode 16 or newer.** The project uses `objectVersion 77` with synchronized folders;
  CI uses Xcode 26.3.
- **An iPhone on iOS 17+.** The Lock Screen / Control Center features need iOS 18. The
  simulator has no camera, so it's only useful for UI layout.
- **Developer Mode** on the iPhone: Settings → Privacy & Security → Developer Mode. Trust
  the Mac when you first plug in.
- **An Apple ID signed in to Xcode:** Settings → Accounts. A free Personal Team works, but
  installs expire after 7 days. The paid Apple Developer Program enables TestFlight.

### One-time project setup
1. **Bundle ID.** The default is `io.github.gravelcycles.pointandshoot` (was the likely-taken
   `com.pointandshoot.camera`). All three targets derive from one setting:
   - Project → Build Settings → *User-Defined* → `APP_BUNDLE_ID`. Change it only if Xcode says
     the ID is unavailable, e.g. to `com.<you>.pointandshoot`.
   - The extensions automatically become `$(APP_BUNDLE_ID).widgets` and
     `$(APP_BUNDLE_ID).lockedcapture`.
2. **Signing & Capabilities:** pick the team for **all three targets**: `PointAndShoot`,
   `PointAndShootWidgets` and `PointAndShootLockedCapture`. Leave "Automatically manage
   signing" on.
3. Select your iPhone as the destination → **Run**.

### Command-line equivalents (Claude can run these)
```sh
scripts/ui-tests.sh             # simulator UI tests, same as CI, no queue
scripts/deploy-iphone.sh        # finds team + phone, builds Release, signs, installs, launches
                                # overrides: TEAM=… DEVICE=<udid> BUNDLE_ID=… CONFIG=Debug
```
```sh
# Exactly what CI runs: compile everything, no signing
xcodebuild build -project PointAndShoot.xcodeproj -target PointAndShoot -sdk iphoneos \
  -configuration Debug CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""

# Signed build for a connected phone
xcrun devicectl list devices                     # find the device identifier
xcodebuild build -project PointAndShoot.xcodeproj -scheme PointAndShoot \
  -destination 'platform=iOS,id=<DEVICE_UDID>' -allowProvisioningUpdates \
  DEVELOPMENT_TEAM=<TEAM_ID> APP_BUNDLE_ID=com.<you>.pointandshoot \
  -derivedDataPath build/dd

# Install + launch (Xcode 15+ devicectl)
xcrun devicectl device install app --device <DEVICE_UDID> build/dd/Build/Products/Debug-iphoneos/PointAndShoot.app
xcrun devicectl device process launch --device <DEVICE_UDID> com.<you>.pointandshoot
```
For crash logs and console output, use Xcode's debugger (Run from Xcode) or
Console.app with the phone selected. Claude can't tap the phone. **The owner tests and
reports; Claude reads logs, fixes, and opens PRs.**

### Suggested kickoff prompt for the first local session
> Read CLAUDE.md. Build Point & Shoot for my connected iPhone and fix any signing/build
> issues. Then walk me through the device test plan in §8 one section at a time. For each
> problem I report, make a focused fix on a new `claude/fix-…` branch, verify it builds,
> open a PR, and merge it once CI is green.

---

## 3. Repository map

```
PointAndShoot/                    app target (synchronized folder: new files auto-included)
  App/PointAndShootApp.swift      @main; owns CameraController + ShotStore (loads it, runs retention)
  App/Shortcuts.swift             App Intent "Take a Photo" (Action button, Siri); `LaunchRequests`
  Camera/CameraController.swift   ★ the engine: session, lenses, exposure/focus/WB, capture, burst,
                                  metering timer, thermal, Camera Control, ProRAW support
  Camera/CaptureSettings.swift    all persisted settings + enums + photographic stop tables
  Camera/PreviewRenderer.swift    Metal viewfinder: CI pipeline, peaking, zebras, histogram,
                                  live capture Look, lens-switch blur
  Camera/PhotoCaptureProcessor.swift  AVCapturePhotoCaptureDelegate; GPS EXIF; save; bake Look (BakeQueue)
  Camera/PhotoPlanner.swift       pure capture decisions (RAW kind, prioritization, flash, 12 MP) — unit-tested
  Camera/ViewfinderMatch.swift    pure viewfinder exposure correction from the meter (film looks) — unit-tested
  Camera/BayerStack.swift         Stacked RAW: align + robust merge of Bayer frames (pure CPU) — unit-tested
  Camera/DNGPatcher.swift         puts a new Bayer mosaic into the camera's own DNG (keeps all metadata); finds a
                                  ProRAW's semantic mattes (SubIFDs by SemanticName) — unit-tested
  Camera/StackCaptureProcessor.swift  fires the brackets, merges frames as they arrive, saves one shot
  Camera/StackCheck.swift         develops a merged stack beside frame 1 and fits their brightness (`fit` unit-tested)
  Camera/HighlightProtect.swift   Stacked RAW's Protect highlights: stops, frames, shutter/ISO split — unit-tested
  Camera/AllLensesCapture.swift   All lenses at once: format order (pure, unit-tested) + the processor
  App/ObjCExceptionCatcher.{h,m}  `PSCatchException`: AVFoundation's ObjC exceptions → a fallback, not a crash
                                  (the app's only Objective-C; `Config/PointAndShoot-Bridging-Header.h`)
  Camera/ZeroDeveloper.swift      "Zero" processing: neutral CIRAWFilter develop of Bayer DNG
  Camera/LensZoom.swift           lens labels relative to the main lens (0.5 / 1× / 2 / 3) — unit-tested
  Camera/LocationTagger.swift     CoreLocation GPS + compass; EXIF/ISO6709 builders
  UI/CameraView.swift             main screen, top bar, lens picker, shutter (tap/hold-burst),
                                  thumbnail, gestures, launch-request handling
  UI/IntroView.swift              first-run intro: 5 swipeable pages, skippable, shown once
                                  (`intro.v1.seen`); asks camera + location on its last page
  UI/TopBar.swift                 top bar: flash/timer/settings buttons, format pill, format panels
  UI/ControlStrip.swift           FOCUS/WB/ISO/SHUTTER/EV/LOOK readouts + DialPanel
  UI/ScrubDial.swift              haptic tick-mark jog dial (reused in the editor's straighten)
  UI/PreviewView.swift            CAMetalLayer host + UIKit gestures; volume-button interaction
  UI/Overlays.swift               grid, frame lines, level, histogram, meter, reticle, EV slider, toast
  UI/SettingsView.swift           Preferences: General · Camera · Processing (default grade, export,
                                  import, resets); double-tap the viewfinder opens it
  UI/MotionManager.swift          gravity → level + icon rotation (UI is portrait-locked)
  Library/Shot.swift              one photo's record (shot.json) + ShotRetention (the 30-day rules, pure)
  Library/ShotStore.swift         ★ the in-app library: shots, trash, develop queue, grades, retention
  Library/ShotRenderer.swift      develops a shot's DNG with its grade (previews, export, zoom detail);
                                  settles a fresh grade (RAW NR, film exposure matched to the viewfinder)
  Library/ShotExporter.swift      export to Photos (add-only access) / share files; Auto Export
  Library/ShotArchive.swift       Import RAW (system picker), Archive RAW (Photos or zip), Import Archive
  Library/ZipArchive.swift        minimal zip writer (stored) / reader (stored + deflate), CRC-checked
  Library/PhotoViewer.swift       viewer: filmstrip, Keep, trash + Undo, export, zoom (RAW detail render)
  Library/LibraryView.swift       grid by day, Select (export/share/keep/grade/archive/trash), Trash view
  Library/GridSelectGestures.swift  grid hold-to-select and sweep selection (UIKit recognizers on the
                                  grid's UIScrollView) + `GridSweep`, the run rule — unit-tested
  Library/ZoomableImageView.swift Photos-style zoom for viewer pages (UIScrollView: pinch+pan, double-tap)
  Library/PhotoLibrary.swift      Photos helpers (save for export/archive)
  Library/LockedCaptureImporter.swift  moves Lock Screen shots (parked DNGs) into the library
  Library/RollLogic.swift         pure viewer selection + thumbnail handoff rules — unit-tested
  App/TolerantJSON.swift          decodes saved settings/recipes from any app version (missing keys → defaults)
  App/TestHooks.swift             -uitest, unit-test host, -uitest-seed N (library) / -uitest-photos N
                                  (Photos) seeding, -uitest-intro, roll.count probe, viewer gesture probes
  Editor/EditorView.swift         editor: Looks · Tone · Color · Texture · Crop, sub-tabs, GradeSlider
  Editor/EditSession.swift        loads a shot (RAW off main), preview graph, saves the grade to the store
  Editor/EditPipeline.swift       the edit as a Core Image graph (geometry → tone → color → detail → fx)
  Editor/EditRecipe.swift         Codable recipe, Adjustment lists, Looks, ColorBand, CropAspect
  Editor/ColorMixer.swift         8-band HSL → cached 32³ color cube
  Editor/ExtraGrades.swift        colour grading + parametric curve (one cube), dehaze, sky/subject masks
  Editor/AppleToneMap.swift       Apple Tone's gain map math (Foundation only) — unit-tested;
                                  +Image: building it from a RAW, the per-shot cache, applying it
  Editor/PeopleMask.swift         People/Foreground masks: face ellipses, combining, lift colour,
                                  cache file (Foundation only) — unit-tested; +Image: Vision
                                  (person segmentation, faces), the per-shot cache, framing, applying
  Editor/RecipeBaker.swift        applies a recipe to a library asset (capture Looks; film looks from the DNG)
  Editor/FilmModel.swift          Print look math: film curves, LUT builders (Foundation only, testable anywhere)
  Editor/FilmStock+Stocks.swift   GENERATED film stocks: Print + every look (from scripts/*.json)
  Editor/FilmPipeline.swift       Print look in Core Image: halation, neg cube, grain, print cube
  Editor/CropGeometry.swift       pure crop math (fit to canvas, view ↔ frame ↔ photo, clamp, aspect
                                  resize, pinch, turns/flips, straighten, zoom-crop) — unit-tested
  Editor/CropController.swift     the Photos-style crop tool: live geometry, gestures, springs
  Editor/CropOverlay.swift        crop touch surface + chrome (UIKit layers), CropPanel
  Editor/MetalImageView.swift     Metal canvas + pinch/pan zoom; draws the crop tool's placement
  UI/ZoomMath.swift               pure zoom math (anchor, settle, rubber band, double-tap) — unit-tested
PointAndShootTests/               unit + integration tests, hosted in the app (@testable import): settings,
                                  recipe back-compat, capture planner, roll logic, film pipeline, Photos library
PointAndShootUITests/             simulator UI tests (tap targets, tap-through, roll/viewer/delete flows); -uitest
Shared/CameraCaptureIntent.swift  CameraCaptureIntent (compiled into app + both extensions)
PointAndShootWidgets/             ControlWidget extension: the Camera control (Control Center /
                                  Lock Screen / Action button)
PointAndShootLockedCapture/       LockedCameraCapture extension: lean Lock Screen camera
Config/*-Info.plist               NSExtension dicts for the two extensions (merged with generated plist)
.github/workflows/build.yml       unsigned compile on every push + PRs (free: repo is public)
.github/workflows/testflight.yml  sign + upload to TestFlight on push (skips until secrets exist)
codemagic.yaml                    optional alternative CI
scripts/print-look.py             film-look tools: preview on DNGs, fit to reference pairs, export-swift, parity
scripts/filmmodel.py              reference (numpy) implementation of FilmModel/FilmPipeline
scripts/print-stock.json          the Print look's parameters (source of truth)
scripts/film-looks.json           the looks as compact film-stock specs (source of truth)
scripts/phromagraph-stock.json    Phromagraph (fitted to Chromagraph's own renders; source of truth)
scripts/phromagraph.py            fits Phromagraph to Chromagraph DNG+HEIC pairs; measures exposure/grain
                                  (`grain DIR`: Chromagraph's grain vs ours at its five settings)
scripts/roll-match.py             matches a look to film scans with no RAWs (roll statistics vs our DNGs;
                                  macOS): how Golden 200 was fitted (docs/film-looks.md §1⅞)
scripts/raw-develop.swift         macOS CIRAWFilter develop exactly as the app does (for the Python tools)
scripts/film-render/main.swift    macOS: a DNG through the app's own FilmPipeline.swift → 16-bit PNG (grain measuring)
scripts/filmlooks.py              builds full stocks from film-looks.json (tone curve derivation)
scripts/cssgram.py                the 26 Instagram-style CSSgram filters, browser-exact: the yardstick
                                  for how far apart our looks are (`print-look.py spread --cssgram`)
docs/looks-contact-sheet.jpg      the looks on 8 test images (Original, Print, Punch, then the 2026-11-17 set)
docs/film-looks-research.md       ★ why film looks read as film (Yedlin, subtractive colour, stocks, labs), with sources
docs/film-looks.md                ★ handoff notes for the film looks: history, tuning loop, pitfalls,
                                  unknowns, test images, environment tricks
CLOUD_BUILD.md                    browser-only TestFlight setup for the owner
```

---

## 4. Architecture & invariants

### Threading (important)
- **`sessionQueue`** (serial): all `AVCaptureSession` / `AVCaptureDevice` configuration,
  plus `lockForConfiguration` via `withLockedDevice`.
- **`dataQueue`** (serial): the viewfinder's sample buffers.
- **`PreviewRenderer.renderQueue`**: GPU rendering. Frames are **dropped, never queued**,
  while the renderer is busy. Histograms run on a utility queue every 5th frame.
- **Main thread:** every `@Observable` UI property. The controller hops back with
  `DispatchQueue.main.async`.
- **Language mode:** `SWIFT_VERSION = 5.0` on purpose. Strict Swift 6 concurrency would
  flag this design everywhere. Don't flip it casually.

### Key design decisions (and why)
- **Physical lenses, not the virtual multi-cam device.** Manual controls and Bayer RAW are
  reliable per physical lens. Each lens's 35 mm-equivalent focal length is computed from the
  FOV and snapped to marketing values (13/24/48/77/120); the picker labels it relative to
  the main lens (`LensZoom.relative`: 0.5, 1×, 2, 2.5, 3, 5). The "2" crop option is the
  main lens at 2× zoom on 48 MP sensors.
- **Custom Metal preview** (video data output → Core Image → `CAMetalLayer`) instead of
  `AVCaptureVideoPreviewLayer`. This is what makes peaking, zebras, histogram and live
  Looks possible. Orientation is fixed portrait: back camera `.right`, front
  `.leftMirrored`. `devicePoint(fromViewPoint:)` maps taps to sensor coordinates and must
  stay consistent with that orientation.
- **Photo orientation comes from gravity when iOS disagrees.**
  - What it does: `CameraController.captureRotation` uses the rotation coordinator's angle
    unless it disagrees with `heldOrientation`, the camera screen's `MotionManager.bucket`.
    In that case gravity decides: back camera 0° when held counter-clockwise, 180° when
    clockwise; the front camera is swapped.
  - Why: the coordinator follows iOS's device orientation, which stays portrait with
    Rotation Lock on, so landscape shots came out portrait while the icons showed
    landscape.
  - Motion updates restart whenever the app becomes active, even with the library open,
    and again when the library closes. Leaving the app from the library used to stop them
    for good (the owner: "sometimes dies after closing screen or switching to another app").
  - Each shot logs both angles ("orientation at the shutter").
- **RAW only.** Every photo is a RAW the app develops itself (`PhotoPlanner.decide`):
  - **ProRAW is the default ("Cleaner").** `CameraSettings.prefersProRAW` = `rawMode !=
    .bayer` (`.off` from older settings counts as ProRAW), and `shootsProRAW` =
    `prefersProRAW` && `proRAWAvailable`. `CameraController.proRAWActive`
    (= `CameraSettings.proRAWOnOutput`) must be true whenever it is: when it wasn't, every
    "ProRAW" shot silently came out Bayer. A change reconfigures the session.
    - It's also true, beyond `shootsProRAW`, only for Stacked RAW's ProRAW comparison
      (`stackComparesProRAW`). That direction is safe: enabling ProRAW only adds formats to
      the output, and `PhotoPlanner` names the RAW of every request, so Bayer-mode shots
      (and the stack's frames) stay Bayer (`StackCompareTests`). Zoom stays locked. Never
      pick the RAW from what the output happens to offer.
  - **No ProRAW on the phone** (non-Pro iPhones): `proRAWAvailable` is learned from the main
    camera's `isAppleProRAWSupported` after each reconfigure and saved
    (`learnProRAWSupport`). False → Bayer RAW for every shot with no fallback toast, zoom
    locked like any Bayer RAW, and the pickers show "Bayer RAW" with
    `proRAWUnavailableReason` instead of the choice.
  - **Bayer RAW ("Faster")** (the sensor's single frame) is the opt-in. The
    pickers say the trade-off (`RawMode.choice`, `.tradeoff`): ProRAW is cleaner (Apple's
    multi-frame merge, zoom works) but takes ~1–3 s per shot on an iPhone 12 Pro; Bayer is
    ready in under half a second, noisier, zoom locked at 1×.
  - **Fallbacks, each with a toast:**
    - zoomed Bayer → ProRAW;
    - no ProRAW on the lens → Bayer;
    - no RAW at all (some front cameras, or zoomed with only Bayer) → a processed HEIF
      stored as the original.
  - The old processing levels (Apple/Balanced/Natural/Zero) are gone from the UI.
- **Bayer RAW forces `.speed` prioritization and 12 MP dimensions** (avoids
  `NSInvalidArgumentException`). ProRAW uses `.quality`, at 12 MP or max.
- **Zoom is locked at 1× only with Bayer RAW** (`zoomLocked` = `!shootsProRAW`).
  AVFoundation throws on Bayer RAW when `videoZoomFactor > 1` (crashed on device). ProRAW
  zooms normally; the planner never requests Bayer while zoomed.
- **No burst:** RAW can't burst. `CameraController.burstEnabled` is false; the code stays.
- **The camera's quick preview is kept.** Each capture keeps a 1440 px preview
  (`capture.jpg`): the instant thumbnail, the RAW stand-in where it can't decode (the
  simulator), and a film look's brightness reference when there's no viewfinder key.
- **Exposure modes** are P / S / M. S (shutter priority) is implemented by us: a 15 Hz
  meter loop adjusts ISO from `exposureTargetOffset` in custom mode, with gain 0.6.
- **`suspendForBrowsing()`:** opening the roll waits for `capturesInFlight == 0` before
  stopping the session, so a shot still being processed is never dropped.
- **Edits are a grade.** A shot's edit is its `EditRecipe` in `recipe.json`; the RAW is
  never touched, and "Reset This Image" / "Reset to Original" are always available.
  - Export renders it into Photos.
  - **When adding recipe fields, make them optional or defaulted so old grades still
    decode** (see `mixer: [Double]?`).
- **Settings persistence:** `CameraSettings.load()` merges the saved JSON over the defaults,
  so new fields never wipe the user's setup. Keep it that way.
- **Saved data is decoded tolerantly.** Swift's synthesized `Decodable` fails on any missing
  key, even for properties with defaults. Decode stored settings with
  `CameraSettings.decodeSaved` and stored edits with `EditRecipe.decodeSaved` (both via
  `TolerantJSON`), never plain `JSONDecoder`. Tests remove each key in turn to enforce it.
- **Capture decisions live in `PhotoPlanner.decide`** (pure). `makePhotoSettings` only
  applies them. Change rules there, and `PhotoPlannerTests` checks every combination of
  settings × hardware × burst × zoom against the crash invariants.
- **Bundle IDs:** the project-level `APP_BUNDLE_ID` drives the app and both extensions.
  CI overrides `APP_BUNDLE_ID`. Never override `PRODUCT_BUNDLE_IDENTIFIER` on the command
  line: that would give the extensions the app's ID.
- **`APP_EXTENSION` compile condition** is set on both extension targets. Code in `Shared/`
  that touches app-only types (e.g. `LaunchRequests`) must sit inside `#if !APP_EXTENSION`.
- **Project file:** `PBXFileSystemSynchronizedRootGroup` folders. Adding a Swift file to
  `PointAndShoot/`, `Shared/` or an extension folder needs no `.pbxproj` edit. Info.plists
  live in `Config/` (outside the synced folders) to avoid "multiple commands produce
  Info.plist".
- **The library is `ShotStore`** (main-actor), the only source of truth for the viewer, the
  grid, the filmstrip and the camera thumbnail.
  - **Files:** a shot is a folder `Application Support/Shots/<uuid>/` holding `shot.json`,
    `original.dng`, `recipe.json`, `capture.jpg`, `preview.jpg` (2048 px) and `thumb.jpg`
    (360 px). `shot.json` is written last and atomically.
  - **Caches:** image caches key on id + `Shot.revision`, which is bumped after every
    render.
  - **Developing:** renders run one at a time (`BakeQueue`). `developing` lasts until a
    shot's last queued render finishes.
  - **A fresh shot's first develop settles its grade** (`ShotRenderer.prepare`): the
    camera's RAW noise reduction (floored for film looks), and a film look's fixed RAW
    develop exposure for its scene and RAW type (`withFilmDevelopExposure(for:)`: natural,
    see §4 "Brightness") where the grade lacks one. Photos come from their RAW alone; nothing is
    borrowed from the viewfinder. Shots made before keep their matched value.
  - **A settle never overwrites a grade saved meanwhile.** It is applied only if
    `recipes[id]` is unchanged.
  - **Editor saves only settle the RAW develop.** Brightness comes from the grade: picking a
    film look pins the fixed exposure, and the default grade keeps it.

### Library, trash and retention (every state)
| Where / when | What happens |
|---|---|
| Capture | `ShotStore.add` writes the files and inserts the shot at once (the camera's preview shows), then develops it. A failed write removes the folder. A failed save clears `lastSavedShotID`, so the viewer never sticks on "Saving…". |
| Viewer / grid trash | Asks first ("Delete this photo?" → Move to Trash; the owner wants the "are you sure"), then `moveToTrash`. The viewer lands on the neighbour, and a banner offers Undo. |
| Trash view (grid → Trash) | Tap to put back; Empty deletes the files for good (with a confirmation). |
| Retention | Each shot's 30 days run from `retentionStart` = the latest of taken, added (imports) and restored from the Trash past due. Then, unless tagged Keep or Store New Photos Forever is on, `applyRetention` (at launch and every return to the app) moves it to the Trash. Trash older than 30 days is deleted. An Undo keeps a shot's remaining days. |
| Store Forever | Turning it off asks first if photos would move to the Trash right away. Reset General Settings leaves it alone. |
| Editor open when the shot is trashed | Save reports "moved to the Trash" instead of saving. |
| Edit while developing | Edit waits only for a RAW shot's first settle (`awaitingFirstSettle`). Export waits for the develop (up to a minute), then settles itself if needed. |
| Launch | `load()` merges with shots added meanwhile (Lock Screen imports race it). Folders with no `shot.json` and over an hour old are swept. Shots without a preview (backgrounded mid-render) re-develop, and do again on every return to the app. |
| Lock Screen shots | The extension parks a Bayer DNG (embedded preview, atomic write). On next open the app imports each one once, with the default grade. An unreadable parked file keeps its folder. |
| Import RAW / Import Archive | Imported shots get `added` = now, so older RAWs aren't trashed on arrival. An archive skips shots already in the library and puts back ones in the Trash. Parsing runs off the main thread. Preferences shows "Importing 3 of 12" with a bar under the button (`BatchProgress`). |
| Batch export / share / archive / zip (grid Select) | A `ProgressPill` shows "Exporting 3 of 12" (Preparing, Archiving, Zipping) with a bar; each batch function takes a `progress(done, total)` callback. |
| Auto Export | After the first develop; skipped if the shot was trashed meanwhile. |

### Film looks: Print and every other look
- **Every look except Original is a film stock** in the same model, and is meant to read
  as a film or a movie grade, never an Instagram filter (the owner's brief, 2026-11-17:
  "as original looks as 'print'"). Print is the original; Phromagraph is Chromagraph
  measured; Punch is kept as is.
  - **Named sets** (`LookSet`, `Look.set`; `set` in `film-looks.json`). The camera's LOOK
    strip (stack button, `CameraSettings.lookSet`, nil = all) and the editor's Looks tool
    (`@AppStorage("editor.lookSet")`) show one set or all; the guide groups by set. The
    owner compares whole families on the phone.
    - Essentials: Original, Phromagraph, Punch, Noir (Print left the pickers, 2026-11-24).
    - Film Stocks: Portrait 400, Portrait 400+ (Portrait 400 with Highlight Recovery 60), Evergreen, Slide, Lush, Vivid 100, Metro 400, Mint 400,
      Glow 800T (the last four from datasheet curves, 2026-12-09).
    - Golden 200: Golden 200 (matched to the owner's scanned roll) and its variations,
      Golden Neutral, Golden +2, Golden Pushed, Golden 400 (2026-12-09). The owner's way
      with looks: "yes and" until they pick favourites; overlap is fine if a look is better.
    - Movie: Three-Strip, Blockbuster, Night 800, Bleach Bypass.
    - Grades: PR #35's first pass, with its ids and tunings untouched (Neon Night, and #35's
      Slide and Bleach Bypass, renamed "Slide 70s" and "Bleach Grit" but still ids `slide` /
      `bleach`). The new Slide and Bleach Bypass are `classicslide` / `bleachbypass`: an id
      always means one look, or saved choices, default grades and the editor's highlight
      would point at the wrong one. #35's Desert, Pastel, Amber Haze and Sodium were retired
      on 2026-11-24 (the owner: "remove desert through sodium looks"; see "Retired looks").
    - Adding a look: give it a `set` in both places. `export-swift` refuses a JSON set that
      disagrees with `Look.all` (or a look with no stock), and `SettingsTests` pins the
      Essentials and checks every film look's stock exists.
  - **What makes them film and not filters is structure, not tint** (the owner: nothing
    "super faded / just turned up the tint"; research and sources in
    `docs/film-looks-research.md`): dense blacks (`floor` 0), colour that depends on hue
    and brightness, and saturated colours that get *darker*.
  Each has its own:
  - tone curve: grey placement, contrast slope, shoulder, white, black floor
  - printer-light balance and crossover (per-channel print gamma: casts that differ in
    shadows and highlights and die out at black and white; preferred over split toning)
  - **hue twists** (`FilmStock.hueTwists`, `FilmLUT.twist`): the film's colour rendering
    by hue.
    - Each twist is `[hue°, width°, rotate°, saturation, stops]`, applied on scene light in
      log(x + 0.01) before the sensitivity matrix, so it's the same at every brightness
      and neutrals are untouched.
    - `filmlooks.py` refuses twists that fold or squeeze the hue order: d(hue out)/d(hue in)
      must stay ≥ 0.2 all round (a twist's steepest slope is rotation·π/(2·width), and
      overlapping twists add). Blockbuster's first greens twist (+70° over ±60°) reversed
      the hue order of foliage; `PipelineTests` checks the shipped stocks too.
    - Examples: Evergreen's emerald greens, Blockbuster's skin lock with teal greens and
      skies, Three-Strip's pull to pure primaries.
    - Built only into the negative cube (~35 ms per stock vs ~14), so nothing changes per
      frame.
  - **dye saturation** (`FilmStock.dyeSaturation`, `FilmLUT.dyeSaturate`), in print
    density:
    - > 0 pivots on each colour's least dense channel, so richer colours get *darker*, as
      with real dyes.
    - < 0 pulls toward the mean density: retained silver, a bleach bypass.
    - Spreading about the mean, like the Saturation slider, would *brighten* saturated
      colours.
    - Stocks that use it take a per-cell path in `printCube` (~5–9 ms), since the pivot
      isn't a product of per-axis terms.
    - A grey with three equal densities is untouched, but printer lights and crossover give
      a stock's greys a cast, which dye saturation scales by 1 + amount, and it darkens
      grey a little (Slide's by ~0.08 stop against the same stock without it). The looks
      were tuned on the real output, so `grey` is approximate: Lush lands ~0.12 stop and
      Night 800 ~0.21 stop under their `grey` targets.
  - interlayer saturation, an optional scene channel mix (`channel_mix`, folded into the
    sensitivity matrix), dye crosstalk, and Technicolor's key black (`key_black`, folded
    into crosstalk; Three-Strip). None of these three needs app code.
  - halation and grain (Night 800's red halation is wide, with a low threshold)
  - split toning (`shadowTint` / `highlightTint`): luminance-neutral offsets added to the
    print's *encoded* output with weight (1 − Y)² / Y².
    - It gave the first filters their own shadows; without it every film black converged
      to the same neutral.
    - It reads as a tint, so the new looks use crossover and hue twists instead (at most
      a trace).
  - **Film engines** (`FilmLUT.currentEngine`, pinned per photo in `FilmRecipe.engine`;
    `renderEngine` reads nil as 1):
    - 1: the original.
    - 2 (#36): the measured un-render of processed and viewfinder input.
    - 3: adds the subtractive Saturation slider (`FilmControls.subtractiveSaturation`).
      More saturation pivots on each colour's least dense channel, as dye saturation does.
      Engines 1–2 spread about the mean and *brightened* rich colours: a yellow at +50
      went from 0.34 to 0.57 luminance.
    - 4: Highlights and Shadows go about twice as far (`FilmControls.strongTone`:
      0.42 D ≈ 1.4 stops at the bright end, 0.75 D ≈ 2.5 stops at the dark end, from
      0.22 / 0.45), the owner's "do more, go further". At 0 it renders exactly like engine 3.
      The grey ramp stays monotonic at every slider extreme for every look, except a 0.16%
      dip on Pastel where its blue hits the floor first (`testStrongToneKeepsEveryGreyRampMonotonic`).
    - 5 (now): Chromagraph's ranges (`FilmControls.toneRegions`), from the owner's
      screenshots of its editor on one scene (2026-11-19). Still "much further" after
      engine 4: its Highlights +1 lifts everything but the deepest shadows ~3 stops, its
      Shadows −1 crushes ~1.7 (+1 lifts ~0.5–1), and its Contrast turns about a Pivot.
      - Highlights/Shadows no longer shift print density at the ends of the scale: they
        re-expose the *negative* before printing, by `FilmControls.exposureShift(x)` of
        the cell's neutral scene level x (stops from grey; inverse negative curve, shift,
        forward curve). Logistic masks: Highlights ±3 stops (half at −3 stops, width 1);
        Shadows +1 / −2.2 stops (half at +0.75, width 1). The film's curve, colours, grain
        and hue protection see an ordinary exposure, so it reads like more light, not a
        curve hack.
      - It can't fold: the shift's slope stays above −0.75, so the grey ramp rises for
        every look at every combination of extremes (`testToneRegionsKeepEveryGreyRampMonotonic`).
      - Measured against Chromagraph (display stops at scene −1.5…+2.4): Highlights +1
        +3.7…+0.5 (Chromagraph +3.5…+0.2), Shadows −1 −2.5…−0.3 (−2.3…−0.7), +1 +1.5…+0.1
        (+1.0…0). Highlights −1 wasn't shown; it's the mirror image (darkens everything
        above ~−3 stops), check it on the device.
      - Contrast: print gamma ×0.59…2 (was ×0.71…1.41). Pivot (`EditRecipe.contrastPivot`,
        0…100 like Chromagraph's 0…1, nil = 35 ≈ where grey prints) → stops
        (`FilmControls.pivotStops`, −3.5…+2.3) → a constant pre-shift of pivot·(1/K − 1),
        so the pivot is the level that stays put. Pivot does nothing at Contrast 0.
      - At every default (Highlights, Shadows, Contrast 0) it renders exactly like engine 4,
        and `canonical` gives table caches the same keys.
      - The print cube takes the per-cell path while it re-exposes (a 2048-step shift table
        and an 8192-step print-density table per channel; parity < 1e-6).
      - **Older photos are migrated, not kept on old controls** (the owner: "can't you pick a
        setting in the new version that matched the old version?"): `FilmMigration.migrate`
        moves an edit to the current engine with the sliders that match its old look, at
        launch for every shot (`ShotStore.migrateFilmEngines`, re-rendering those whose
        sliders changed), on paste and import (`setRecipe`, `add`), for the Default Grade
        (`startingGrade`), and in the editor before a slider moves.
        - Exact: Contrast (old 2^(c/2) print gamma = new c/2, or 2c/3 below 0), engine 1 → 2
          for photos developed from RAW.
        - Grain to engine 7 (`FilmMigration.matchGrain`): at a 4032 px export, the Grain Size
          whose grain is as fine (lag-1 autocorrelation of the old filter vs the new kernel),
          then the Grain that gives the same luminance std on the stock's grey (through the
          print's Jacobian). Engines 1–5 (σ ≈ ½ px) land near the smallest size and match
          both; engine 6's grain (σ ≈ 2 px Gaussian at Size 1) is coarser than engine 7's
          largest, so it gets Size 3 at the same strength (Phromagraph/Print at 50 → ~30–34,
          300). Pixel Size Grain keeps its size.
        - Fitted on the stock's grey scale (−7…+5 stops, encoded luminance; hue protection
          off): Highlights/Shadows on a 21×21 grid then ±10 at 2, each with the tone curve's
          four sliders solved by least squares where the edit has no curve. Shadows land
          within ~1–4%; strong old Highlights stay ~5–20% off at the very ends (different
          shapes). Saturation from engines 1–2 on six rich colours. The fit error is logged
          per shot ("grey-scale fit error").
        - A processed photo (no RAW) on engine 1 keeps its engine (its un-render changed).
        - **Recoverable:** before a shot's grade is first migrated, it's saved next to it as
          `recipe.before-migration.json` (never overwritten by a later migration).
          `FilmMigration.enabledKey` (on by default; off, nothing migrates anywhere) and
          `ShotStore.restorePreMigrationGrades` (puts every backup back, re-renders, and turns
          migration off so it isn't redone) remain, but their Preferences section ("Film
          Controls Update") was removed for release (2026-11-24). A fit that yields a
          non-finite number leaves the edit as it was.
    - 6: grain sized to the frame and as strong at every size, like Chromagraph's
      (`FilmPipeline.addGrain` `frame`): σ = stock grain size × 3 (‰ of the long side) ×
      the Grain Size slider, std = grain density × 0.88 × amount, no averaging down for
      smaller renders. Before, grain was ~½ px at 4032 px and scaled down with resolution,
      so on screen it all but vanished ("they look totally different"). Calibrated on the
      owner's screenshots of Chromagraph at amplitude 1.25: σ ≈ 0.5‰ (autocorrelation 0.44
      at 1 px on a 1230 px tall photo), ~3.7/255 high-passed in the mid-tones, fading to
      black and white; Phromagraph at 50 lands there. "Pixel Size Grain" (Chromagraph's
      Force Pixel Size Grain, `FilmRecipe.pixelGrain`) makes it ½ px at any size. The film
      math (tables) is engine 5's; at grain 0 engine 6 renders exactly like 5. Those
      screenshots were the weak link: engine 6's grain was ~4× coarser than Chromagraph's
      exports (lag-1 0.90 vs 0.245) and its Size slider did something else (engine 7).
    - 7 (now): Chromagraph's grain, measured on its full-size exports (`FilmGrain` in
      FilmModel.swift, `FilmPipeline.addMeasuredGrain`). The owner's data (2026-11-20, folder
      "Chromagraph RAW grain 2026-11-20", git-ignored): one of our ProRAW DNGs and
      Chromagraph's 2160×2880 HEICs of it at grain off, Amplitude 1.25 / Size 1, Amplitude 5
      (two exports), 1.25 / Size min and 1.25 / Size max, a flat wall and a grey canvas.
      Identified from the pixels (no settings in the metadata): `phromagraph.py grain DIR`.
      | Chromagraph | std /255 (luminance, wall) | lag-1, lag-2 | ours (engine 7) | engine 6 |
      |---|---|---|---|---|
      | 1.25 · Size 1 | 3.37 | 0.245, −0.088 | 3.44; 0.252, −0.053 | 3.20; 0.90 |
      | 5 · Size 1 | 13.50 (4.0×) | 0.241 | 13.55 | 12.70 |
      | 1.25 · Size min | 1.74 (×0.52) | 0.242 (same shape) | 1.79 | 3.24; 0.06 |
      | 1.25 · Size max | 4.78 (×1.42) | 0.609, 0.050 | 4.88; 0.611, 0.060 | 3.17; 0.99 |
      - Linear in Amplitude. HEIC compression is transparent at these qualities (checked by
        encoding synthetic grain), so the spectrum is the grain's own: flat to ~¼ cycle/px,
        ~⅓ power at Nyquist, a small negative lobe at 2 px.
      - Shape: per-pixel white noise filtered by a Catmull-Rom kernel stretched to a cell of
        0.417‰ of the long side × Size^0.336 (1.20 px at 2880 px at Size 1, 1.735 at Size 3),
        never under 1.2 px (Size min at 2880 px is at that floor: Chromagraph's Size min has
        Size 1's spectrum and only gets weaker). Two 9-tap passes
        (`CIConvolution9Horizontal/Vertical`); the noise is made zero-mean (after forcing
        alpha to 1) so the kernel's negative lobes work.
      - Strength by Size: exp(0.387·ln S − 0.0614·ln² S): ×0.52 at 0.25, ×1.42 at 3.
      - Colour and brightness: Chromagraph's grain std is one function of each channel's own
        value for R, G and B (19.4/255 at Amplitude 5 from 100 to 145, falling to 10.9 at
        214), neutral on greys (channel correlation ~0.98). Engine 6's monochrome density
        grain came out R 20 / G 18 / B 14 on grey (the print's per-layer slopes). Engine 7
        still adds grain in negative density but weighs each layer by J⁻¹·(1, 1, 1), J the
        print cube's Jacobian (encoded output, split toning included) at 18% grey
        (`FilmGrain.layerGains`), so a grey's channels move together, and `grainDensity`
        means encoded std on grey per channel: × 1.07 × amount × strength(Size). G and B fade
        toward white like Chromagraph's; our red fades less (69% of its peak at 214/255 vs
        56%: Phromagraph's red shoulder), so warm highlights carry ~20% more red grain.
      - Strength per pixel is the same at every render size (engine 6's policy); the cell is
        a share of the frame. Chromagraph exports only at 2880 px, so its behaviour at other
        sizes is unmeasured; its on-screen preview (engine 6's screenshots: same ~3.7/255,
        coarser) suggests it renders grain per preview pixel, which our 1.2 px floor
        approximates on small renders.
      - Pixel Size Grain: one uncorrelated pixel (no filter), Size does nothing.
      - Grain 0 renders exactly like engine 6 (`GrainTests`). Measure and render with
        `scripts/phromagraph.py grain` (it runs FilmPipeline.swift itself through
        `scripts/film-render`, macOS); before/after sheets come from the same renders.
    - Slider labels use Chromagraph's scales: Contrast ±4.00 (our +100 measured like its
      S-Curve 4.00), Highlights/Shadows ±1.00, Grain 0…5.00 (our 50 = its 1.25), Exposure
      ±6.0, Pivot 0…1.
    - Engines 2+ share engine 2's un-render and its tables (`FilmLUT.unrenderEngine`). At
      Saturation 0, engine 3 renders exactly like engine 2.
    - `freezeFilmTuning` pins engine 1 on unversioned edits, never the current engine.
    - With the slider above 0 on engine 3, the print cube takes the per-cell path.
    - Hue twists and dye saturation are stock fields (off when absent), so they need no
      engine.
  - **Table caches** (`FilmPipeline.tableCapacity` = stock count + 6, ~1.8 MB a table).
    The LOOK strip's "All" previews touch every stock every 2 s (on their own queue), so a
    cache smaller than the stock count would evict the viewfinder's tables, which then
    rebuild on the render queue and stall it. Adding stocks grows it automatically.
  - **Older photos:** `hueTwists` and `dyeSaturation` are optional, and nil means off.
    `EditRecipe.decodeSaved` never fills them in from today's stock
    (`FilmStock.offWhenMissing`), so tunings pinned before they existed render as they did.
  - B&W looks are color stocks followed by the existing mono mix, so the color mixer
    still works like darkroom filters. The stock's `monoTone` gains tone the result: Noir
    is cold.
  - Signatures are deliberately far apart. Each look owns 2–3 axes that survive a
    thumbnail: brightness (key), contrast, chroma, shadow tint, highlight tint and
    vignette. Grain and structure don't show at thumbnail size, so they never carry a
    look on their own.
    - **Caveat:** mean ΔE rewards tints. Most pixels are near-neutral, so hue-selective
      looks measure closer than they read. Meet the rule with key, contrast, dye density
      and hue signatures, never casts or lifted floors (`docs/film-looks.md` §4,
      pitfalls).
    - **Rule:** within each set (measured together with the essentials), every look's
      nearest neighbour is ≥ 0.06 mean ΔE (Oklab) in
      `scripts/print-look.py spread IMG… [--cssgram] [--sheet out.jpg] [--looks OLD.json]`,
      which prints one table per set (each with the essentials; one table if the JSON
      has no sets), flags offenders, and can add CSSgram's table and a contact sheet. The
      tuning loop and pitfalls are in `docs/film-looks.md`.
    - Today (engine 2's un-render for the JPEGs) the nearest within-set pairs are
      0.060–0.079 (Three-Strip–Punch 0.060 is the closest). The exception is
      Print–Phromagraph (0.023): the same rendering by design, never retuned from each
      other. CSSgram's 26 Instagram-style filters have a nearest-neighbour median of
      0.050 and a minimum of 0.021.
  - **Retired looks** (Natural, Warm 400, Skin, Cool Air, Cine, Chrome, Faded, Mono 400,
    Silver; 2026-11-17. Desert, Pastel, Amber Haze, Sodium; 2026-11-24) are out of
    `Look.all` and `FilmStock.all` but every photo made with one renders exactly as before:
    pinned tuning, else `FilmStock.Legacy.v2` (`resolved(for:)`; `namedOrRetired` fills gaps
    in an older pinned tuning from that retired stock, not from Print). `Look.retired` keeps
    their names (`displayName`, the editor's info row) and moves a saved camera choice on:
    Chrome → Slide (`classicslide`), Skin → Portrait 400, Cool Air → Evergreen, Cine →
    Blockbuster, Mono 400 / Silver → Noir, Desert / Pastel → Portrait 400, Sodium → Night
    800, the rest → Original (`CameraSettings.decodeSaved`). Never reuse a retired id for a
    different look.
    - Looks retired after pinning existed (#35's four) keep their spec in `film-looks.json`
      with `"retired": true`: `export-swift` still writes their stocks, byte-identical, but
      into `FilmStock.retiredStocks`, never `FilmStock.all`, so the prewarm, the LOOK strip,
      `tableCapacity`, `spread` and `scope` skip them. `namedOrRetired` reads
      `retiredStocks` first, then the frozen history. `export-swift` refuses a retired look
      that's still in `Look.all` or missing from `Look.retired`.
    - A Default Grade on a retired look moves on with the camera's choice
      (`Look.movingOffRetired`, in `CameraSettings.decodeSaved`): the successor as designed,
      or no default grade.
  - Vignette, structure and so on stay as ordinary recipe extras (`Look.film(_:_:)`).
- **Only Phromagraph (and the retired Print) capture RAW** (`Look.capturesRAW`). The others apply to
  whatever Photo mode's processing produced, and develop from RAW when the shot has a DNG.
- **Phromagraph** (`phromagraph`, a look, never a mode) is a separate stock *fitted* to
  Chromagraph Camera's own exports of its own ProRAWs, where Print was calibrated from
  public samples. Keep the two separate: don't retune Print from Phromagraph's data or
  vice versa. Details, numbers and caveats: `docs/film-looks.md` §5½.
  - Mean ΔE (Oklab) to Chromagraph 0.0070 on 12 pairs (Print: 0.019).
  - Its stock `exposure` is 0 on purpose: the fixed RAW develop (`filmRAWExposure`,
    +1.86) supplies Chromagraph's develop exposure. A non-zero stock exposure would also
    scale the viewfinder's display-referred input.
  - Grain starts at 0 (`Look` sets `grain = 0`, Chromagraph's default); slider 50 =
    Chromagraph Amplitude 1.25 and Size 1 = its Size 1 (engine 7, measured on its exports;
    `grainDensity` 0.017 = encoded std on grey ÷ 1.07).
  - Halation is a third of Print's: Chromagraph shows no measurable red glow.
- **Signal path:** scene-linear light → exposure → halation → shaper → negative cube →
  + grain → print cube → Display P3. See the header of `FilmModel.swift`.
  - Halation and grain are spatial, so they sit outside the two 3D LUTs.
  - Grain is added in *negative density*, so the print curve shapes it the way a real
    print does; from engine 7 each layer is weighted so it's neutral on grey.
  - The grain path keeps every image opaque, because `CIRandomGenerator`'s alpha is
    random and any filter that un-premultiplies would turn the grain into speckle.
    Before engine 7, grain under 1 px is softened with an explicit 3×3 Gaussian
    (`CIConvolution3X3`), whose effect on amplitude is known exactly; Core Image's blur
    isn't guaranteed at sub-pixel σ. Engine 7 filters with explicit 9-tap kernels
    (`FilmGrain.kernel`), so its amplitude is exact at every size.
    - `CIColorMatrix` un-premultiplies: force alpha to 1 *before* any matrix on the
      generator's output, or values blow up to ~10⁵ (seen on macOS Core Image).
- **Highlight hue protection** (`huePreserve`, per stock): film's per-channel shoulder
  turns bright warm colors yellow, because red compresses first. Bright skin goes gold.
  - The print cube blends toward the scene's own color, with the interlayer saturation
    undone, as luminance rises.
  - The scene color is carried by the stock's own neutral cast at that exposure
    (`neutralTable`), so warm or cool looks keep their cast in the highlights instead
    of being pulled back to neutral.
  - Print keeps 0 to stay faithful to Chromagraph. Most color looks use 0.2–0.8;
    desaturated ones (Bleach Bypass) use 0, because hue protection restores
    the scene's colour (it undoes the interlayer and any `channel_mix`).
- **Source of truth:**
  - `scripts/print-stock.json` holds Print (fitted).
  - `scripts/phromagraph-stock.json` holds Phromagraph, written by
    `scripts/phromagraph.py fit` (a full stock, not a compact spec).
  - `scripts/film-looks.json` holds the other looks: compact specs, with anything left out
    inherited from Print. `scripts/filmlooks.py` derives each stock's print curve from
    its tone target.
  - `FilmStock+Stocks.swift` is generated from all three: `scripts/print-look.py export-swift`.
  - `derive_print_curve` used to deduplicate exactly tied knots after an unstable
    `np.argsort`, so a different numpy picked a different last knot (Natural's print cube
    moved by up to 23/255). It now sorts with `kind="stable"`; regenerating keeps Print,
    Phromagraph, Punch and Noir byte-identical. Still compare the stocks you didn't mean
    to change after any regenerate.
  - `scripts/filmmodel.py` mirrors the Swift math exactly.
  - After touching either side, run `scripts/print-look.py parity`. It compiles
    FilmModel.swift with `swiftc`, works on Linux too, and fails on any difference
    above 1e-5.
- **Where the numbers come from:**
  - Negative curve: Kodak Vision3 5219 datasheet.
  - Dye crosstalk: Kodak 2383 dye densities.
  - Print curve: derived so the neutral scale matches Chromagraph Camera's tone response,
    recovered from its in-app exposure sweep (a near power law, slope ≈ 1.44, into a
    shoulder capped at 0.83 white).
  - Printer-light balance, crossover and interlayer saturation: fitted to public
    Chromagraph samples (neutral-axis tint vs. lightness, ColorChecker chroma ≈ 0.85×).
  - Grain (mostly monochrome, ~0.5 px) and halation: matched by eye/measurement to the
    same samples.
- **Tables** (per stock):
  - The negative cube (48³, 1.8 MB) is fixed per stock and source, built once (~15 ms,
    ~35 ms with hue twists). At launch every stock's viewfinder cube is prewarmed in the
    background (~0.7 s of CPU for 28 stocks), so the LOOK strip's live previews never
    stall the viewfinder.
  - Both caches are LRUs sized `FilmPipeline.tableCapacity` = stock count + 6 (1.8 MB a
    table, ~61 MB each at 28 stocks). Print-cube keys use `FilmControls.canonical`, so
    prewarmed tables serve engine-3 looks. Tables with an edit's exposure baked in have
    their own 4-slot cache, so an Exposure drag can't evict the viewfinder's (unless the
    viewfinder's own look carries an exposure, as a default grade can).
  - LOOK-strip thumbnails render on their own utility queue and Metal command queue from
    a small copy of the frame (`PreviewRenderer.filterThumbnails`), never on the
    viewfinder's, and stop refreshing while the session is stopped (roll or editor open).
  - The print cube (48³) depends on `FilmControls` (contrast, saturation, crossover,
    highlights, shadows) and is cached. It rebuilds in ~2 ms (Print) to ~7 ms (hue
    protection + split toning), only when a film slider moves, so editor sliders don't hitch. `printCube` factors the math into per-axis terms (crosstalk and saturation
    are linear in density), with a 1-D table for highlights/shadows and a √-space table
    for the sRGB encode.
  - Don't shrink below 48³: at 40³ the grey ramp stops being monotone (banding).
  - The interpolation error of the two-table path vs. direct math is < 0.007 ΔE (Oklab)
    on the grey scale.
- **Sources:**
  - `.sceneLinear` is a RAW develop with `boostAmount = 0`, no local tone mapping, no
    sharpening and `extendedDynamicRangeAmount = 0` (SDR, as `scripts/raw-develop.swift`
    fitted it; the app used to leave iOS's default) — `EditPipeline.configure` does this
    whenever `recipe.film != nil`.
  - `.displayReferred` (viewfinder, processed HEIFs) is un-rendered first, inside the
    negative cube, **on luminance** (`FilmLUT.sceneFromDisplay(rgb:engine:)`). Inverting
    per channel read saturated display reds as stops over: they turned orange and faces
    yellow.
    - **Engine 2 (and 3, which shares it):** Apple's rendering, *measured* on the owner's ProRAWs
      (`FilmLUT.unrender*` tables; `docs/film-looks.md` §5¾).
      - The curve is the median scene light behind each display level (anchored
        display 0.20 = scene 0.18).
      - Apple's saturation boost (×3.4 in the toe to ×1.1 in the shoulder) is divided
        out.
      - Exposure is applied *after* the un-render, in the table (one cached table per
        1/100 stop).
      - The viewfinder now matches the saved RAW photo ~35% better (median ΔE 0.043 →
        0.028 across looks); what's left is Apple's local tone mapping, which no global
        inverse can undo.
    - **Engine 1** (edits pinned before it, and `engine == nil`): a guessed curve
      `display = 1.273·s/(1+0.808·s)`, channel ratios kept (so Apple's saturation stacked
      under the film's), and exposure applied *before* un-rendering (+1 EV clipped
      everything above display 0.5). Kept bit-exact for older edits.
- **Print is retired from the pickers** (2026-11-24, the owner: "remove print as a main mode
  and as a look"). It used to be both a mode (PHOTO · PRINT · VIDEO) and a look. Now:
  - It's in `Look.retired` (name "Print", successor Phromagraph), not `Look.all`: the LOOK
    strip, the editor's Looks tool, Apply Look and the Default Grade picker don't offer it.
  - Its photos render from their pinned tuning (or `FilmStock.Legacy`) and the viewer and
    editor still call it Print (`Look.displayName`). `FilmStock.printLook` stays in
    `FilmStock.all`: it's the default when `film.stock` is nil and the base the other
    stocks inherit from in `film-looks.json`.
  - `Look.printLook` builds the recipe picking Print did, for tests and older-photo code.
  - Saved settings move on (`CameraSettings.decodeSaved`): capture look Print → Phromagraph,
    `mode` "print" → Phromagraph, a Default Grade on Print → Phromagraph as designed (`Look.movingOffRetired`).
- **Capture:** every photo keeps its DNG; `RecipeBaker` / `ShotRenderer` render the edit
  from it.
  - **Noise.** A Bayer RAW is a single frame with none of Apple's multi-frame noise
    reduction, so the develop has to clean it up.
    - The baker starts from the camera's own luminance NR for the shot, never below
      `EditRecipe.filmMinimumNoiseReduction` (50).
    - Film looks also get ≥ 0.5 chroma NR.
    - Print used to force 15%. Indoor shots came out "super grainy" on device: sensor
      noise, amplified by the film's contrast, with the synthetic grain on top.
  - **Brightness: the photo comes from the RAW alone.** Film looks develop the RAW at a
    natural exposure from the photo's own saved settings
    (`EditRecipe.filmRAWExposure(bayer:ev100:)`, `Shot.ev100`): about where Apple's
    camera puts the scene, a touch under, never brighter than Chromagraph.
    - natural = min(1.83 + 0.122·(EV100 − 10) − 0.2, +1.86), with EV100 clamped to 3…15
      (EV 10 without metadata); develop = natural + 0.5·(1.86 − natural) − (Bayer ? 0.63 : 0).
      The 0.5 (`chromagraphPull`, 2026-12-13) is the owner's "let's get 50% closer to
      chromagraph on exposure", after a side-by-side of one ProRAW in both apps: ours was
      0.55 EV under Chromagraph, and that alone predicted every tone of ours from
      Chromagraph's within ±0.02 (colour within a few levels). Photos still on the natural
      rule's value for their scene move once (`naturalPinnedExposure`); the viewfinder
      correction follows the photo (`ViewfinderMatch.correction`). The 1.83 + 0.122·(EV100 − 10) is
      where Apple's rendering lands, measured on 12 ProRAWs (correlation 0.81); −0.2 is the
      owner's "def not too bright"; +1.86 is Chromagraph's fixed ProRAW develop; 0.63 is how
      much brighter a Bayer RAW develops than a ProRAW of the same scene (estimate).
    - History: #42 fixed +1.86 for every RAW (Chromagraph's ProRAW develop: bright and
      lifted in dim scenes, "an overexposed monstrosity" indoors); #52 +0.54 for Bayer
      (Chromagraph's develop of Bayer files: dark and flat). Photos still on either value
      move to natural once when the library loads (`ShotStore.settleFilmExposures`,
      `EditRecipe.earlierFixedExposures`); any other value stays.
    - **Rule (the owner, 2026-11-18):** everything that renders the photo comes from the
      RAW file or camera settings saved with it, never from the viewport. The viewfinder
      may *predict* the photo (below); nothing ever flows from the viewfinder into it.
    - Chromagraph, measured (`phromagraph.py develop-ev`, reference shoots in
      `Chromagraph RAW 2026-11-18/`, git-ignored): its own ProRAWs at +1.86 (ours matched to
      0.01 EV), this app's Bayer DNGs at +0.54. The owner: "chromagraph sucks for RAW", so
      we follow Apple's per-scene brightness instead, capped at Chromagraph's.
    - Picking (or pasting) a film look leaves `rawFilmExposure` nil; whatever knows the
      photo's RAW settles it (`withFilmDevelopExposure`: `ShotRenderer.prepare`,
      `ShotStore.setRecipe`, the editor) and keeps it, like the tuning: a photo keeps its
      brightness, and picking the look again brings the current one. The editor settles it
      in `EditSession.recipe`'s didSet, so the preview is always what Save stores (#53).
      `EditPipeline.configure` adds it to the RAW exposure.
    - **History, so nobody rebuilds it:**
      - #22 matched each shot to the viewfinder's measured brightness.
      - #41 also matched unmatched photos in the editor.
      - #42 removed both at the owner's call: "the inputs for the photo should just be the
        raw photo". Per-shot borrowing from another image isn't how RAW converters work,
        and the matched brightness drifted with Apple's video rendering, not the scene.
      - Photos baked in between keep their matched values. Photos from before #22 have
        none (developed ~2 stops dark): the editor opens them at +1.86 as an unsaved change
        (`EditRecipe.withFilmDevelopExposure`), and Save keeps it.
    - **The viewfinder predicts the photo** (`ViewfinderMatch`, `CameraController.viewfinderLook`).
      iOS gives apps only Apple's processed video live, never RAW, so the viewfinder
      un-renders it (engine 2). That undoes Apple's *average* curve, not its per-scene
      choice: Apple renders dim scenes darker and bright scenes brighter, so the
      viewfinder ran ~1 EV under the photo at night and up to ~0.6 EV over on bright days.
      - The choice follows the scene's light, which the meter knows: EV100 from aperture,
        shutter and ISO, plus `exposureTargetOffset` and `exposureTargetBias`, so manual
        ISO/shutter and EV compensation don't move it (they already change the preview
        exactly as they change the RAW).
      - Correction = 0.03 − 0.122·(EV100 − 10), ±0.75 EV, in ⅙-stop steps with hysteresis.
        Fitted on 12 Chromagraph shots (correlation 0.81): the gap goes from ±0.53 to
        ±0.32 EV, the night alley from −0.96 to −0.28. What's left is Apple's local tone
        mapping.
      - It's the viewfinder look's exposure, baked into its negative table (engine 2+).
        Each step's table is built on a background queue first
        (`FilmPipeline.prewarmViewfinder`); until then the look shows uncorrected, so the
        render queue never builds one. LOOK-strip thumbnails stay uncorrected.
      - Measured with CIRAWFilter's default render standing in for the live video: check
        on the device (`docs/film-looks.md` §5⅞).
    - **Plain live view** (Preferences → Camera → Experimental, `CameraSettings.plainLiveView`,
      off by default, experimental). Every photo comes from the RAW alone
      (`wantsPlainLiveView`), so when it's on `CameraController.applyPlainLiveView` turns video HDR off and
      global tone mapping on (`isGlobalToneMappingEnabled`, where the format supports it).
      That's one tone curve for the whole frame instead of Apple's local brightening.
      - It's re-applied after every reconfigure, because a format change resets it.
      - Apple's defaults return elsewhere, and the state is logged in Diagnostics.
      - Its global curve still adapts to each scene, so it narrows the per-region drift,
        not the per-scene one.
      - The engine-2 table was measured with Apple's local tone mapping on, so it may need
        re-measuring for this mode.
      - The `ViewfinderMatch` correction was fitted the same way (local tone mapping on).
        Plain live view narrows the drift within a frame; the correction handles the drift
        between scenes. Re-measure both if the owner keeps Plain live view on.
- **Photos keep the tuning they were made with.** `FilmRecipe.tuning` stores the whole
  `FilmStock` (~4.2 KB), pinned the moment a look is picked (`Look.film`) and kept through
  every save. Rendering uses `FilmStock.resolved(for:)`, so retuning a stock in code (or
  regenerating `FilmStock+Stocks.swift`) never changes an older photo, even when it's
  reopened and re-saved in the editor.
  - **Photos from before pinning** (no `tuning`) resolve to the exact tuning they were made
    with, from the frozen history in `FilmStock+Legacy.swift`:
    - a stock id (film-stock looks, #15+) → the stocks as shipped from #15/#20 (this is
      also how the retired looks keep rendering);
    - no stock id is Print, which never stored one before pinning: luminance NR under 50
      (#9's Print set 15%) → Print as shipped in #9 (grain 0.012); otherwise (the #20+
      baker floors NR at 50) → Print as shipped from #20 (grain 0.008).
    - Saving such an edit pins that same tuning. **Never edit or regenerate
      `FilmStock+Legacy.swift`**; `FrozenTuningTests` checks its fingerprints.
  - Picking the look again in the editor pins its current tuning: that's how a photo moves
    to the newest version.
  - `FilmRecipe.engine` records the film-math version (`FilmLUT.currentEngine`, now 7;
    `renderEngine` treats nil as 1, and `freezeFilmTuning` pins nil as 1). Pinning
    freezes a stock's numbers, not the code: a change to the math that would alter older
    photos must keep the old behaviour for older engines (engines 2 and 3 did: see
    "Sources" and "Film engines").
  - Table caches key pinned tunings by id + value hash (`FilmPipeline.cacheKey`), so they
    never share LUTs with the current stock.
  - A pinned tuning missing fields that stocks gained later decodes with those fields taken
    from the current stock (`EditRecipe.decodeSaved`), except `FilmStock.offWhenMissing`
    (hueTwists, dyeSaturation), which stay nil = off. Give new `FilmStock` fields values
    that keep older photos looking the same where possible, or make them optional and add
    them to `offWhenMissing`.
- **Recipe:** `EditRecipe.film` (optional, so old edits decode).
  - Tune's exposure, contrast, highlights, shadows and saturation act inside the film
    model; grain is the film grain.
  - Halation and crossover are `FilmRecipe` fields.
- **Refit to real pairs** (most accurate):
  1. Put `NAME.dng` (from Point & Shoot) and `NAME.jpg/heic` (the reference) in a folder.
  2. Run `scripts/print-look.py fit DIR`. Add `--same-raw` if both come from the same DNG,
     which also fits the grey placement.
  3. Run `scripts/print-look.py export-swift` and then `scripts/print-look.py parity`.

### Tunables that are educated guesses (tune on device)
| What | Where | Value |
|---|---|---|
| Peaking edge intensity / threshold | `PreviewRenderer.peakingOverlay` | 5.0 / 0.2 |
| Zebra threshold (default) | `CameraSettings.zebraThreshold` | 0.95 display, converted with gamma 2.2 |
| Exposure warnings: blown / crushed, badge on/off | `LiveExposureStats`, `ExposureWarning` | ≥ 250/255 any channel, luma ≤ 6/255; ▲ 2%/1%, ▼ 45%/35% |
| RAW check flags | `RawExposureCheck` | clipped ≥ 98% of white; shown from 1%; dark ≥ 6.5 stops under clipping |
| Shutter-priority ISO gain / deadband | `shutterPriorityStep` | 0.6 / 0.08 EV |
| EV drag sensitivity | `CameraView.handlePan` | 170 pt per EV, snapped to ⅓ stop |
| Editor swipe sensitivity | `EditorView.adjustGesture` | full range over 860 pt |
| Zero develop NR / sharpening | `ZeroDeveloper.configureNeutral` | chroma NR 0.3, sharpness 0.1 |
| GPS "good" / max staleness | `LocationTagger` | ≤ 50 m / 10 min |
| Film looks: RAW develop brightness | `EditRecipe.filmRAWExposure(bayer:ev100:)` | natural: min(1.83 + 0.122·(EV100 − 10) − 0.2, 1.86), minus 0.63 for Bayer (`naturalBias`, `brightestFilmExposure`, `bayerScale`), settled per photo. `print-stock.json` `exposure` (0) still sets the look's own grey placement (~11.5% display for scene grey) |
| Print: halation strength / radii | `print-stock.json` `halation`, `halation_spread` | R 0.15, G 0.04, B 0.005; σ 2 + 6 ‰ of long side |
| Print: grain | `print-stock.json` `grainDensity`, `grain_size`, `grainChroma` | 0.008 (engine 7: encoded std on grey ÷ 1.07; was 0.012, "super grainy" on device), 0.13 ‰ (engines ≤ 6 only), 15% color |
| Film grain shape and strength (engine 7) | `FilmGrain` | cell 0.417‰ × Size^0.336, floor 1.2 px; strength ×0.52…×1.42; gain 1.07; measured on one Chromagraph scene at 2880 px |
| Film looks: RAW noise reduction | `RecipeBaker`, `EditPipeline.configure` | camera default, floored at 50 luminance / 0.5 chroma |
| Viewfinder correction under film looks | `ViewfinderMatch.correction` | 0.03 − 0.122·(EV100 − 10), ±0.75 EV, ⅙-stop steps; fitted on 12 shots with Apple's still render standing in for the video |
| Film looks: inverse of Apple's rendering (viewfinder, processed photos) | `FilmLUT.unrender*` (engine 2) | measured from CIRAWFilter's default render of 13 iPhone 12 Pro ProRAWs, a stand-in for the video feed; refit with real viewfinder frames when possible |
| People / Foreground: colour per stop of lift, faces' extra, feather | `PeopleMask.saturationPerStop`, `faceExtra`, `featherPerMille`, `growX`/`growY`/`raise` | 15% per stop (lifts only), +25% on faces, final feather σ 2‰, face box ×1.35 × 1.55 raised 12%; untuned guesses |
| People: matte edge (guided filter) and light falloff | `PeopleMask.guideRadiusPerMille`, `guideEps`, `glowDilatePerMille`, `glowBlurPerMille`, `glowWeight` | guide = the photo's luminance, radius 10‰ (1%), eps 1e-3; falloff: dilate 15‰, blur σ 40‰ (4%), 40%; untuned guesses |
| People / Foreground: brightness shaping | `PeopleMask.taperFromStops`/`taperFullStops`/`taperPower`, `holdFrom`/`holdTo` | no lift at −7 stops from grey, full from −3 (on luminance^0.25); Original's lifts fade from 0.35 to white; untuned guesses |
| Looks' tone, color, split toning and texture | `scripts/film-looks.json` (+ vignette/structure in `Look.all`) | designed on two RAW files and two Apple-processed photos, spaced with `print-look.py spread`; tune on device, keep nearest ≥ 0.06 |

---

## 5. Feature inventory (what exists)

- **Photo:**
  - RAW only: ProRAW (default; 12 MP or max) or Bayer RAW (12 MP, zoom locked at 1×). Kept
    in the app's library until exported; export is HEIF/JPEG at 1920/2880/3840 px or
    actual size, at a chosen quality (default HEIF, 2880, 100%).
  - Flash, self-timer, responsive capture and zero shutter lag.
  - Silent shutter by default: `CameraSettings.shutterSound = false` sets
    `isShutterSoundSuppressionEnabled` (iOS 18+, only where
    `isShutterSoundSuppressionSupported`; `camera.canSilenceShutter` drives the Settings
    toggle). The Lock Screen extension is always silent where allowed. The app plays no
    other sounds.
  - Capture **Looks**: film stocks and movie grades (§4 "Film looks"), previewed live.
    New shots start from the **Default Grade** (a look plus sliders, Preferences →
    Processing) while its look is the one picked; the viewfinder shows it too.
    Settings shows and edits the grade for the camera's current look
    (`defaultGradeForActiveLook`); it used to edit a grade saved for another look, which
    new shots then ignored. `startingGrade` drops grain when there's no film look (grain
    is an editor choice on plain photos; Settings hides it there).
  - Film looks develop the RAW with its own sharpness and detail
    (`EditPipeline.filmTexture`, 2026-12-13); they used 0/0, which smoothed fine mid-tone
    texture Chromagraph keeps (docs/film-looks.md §6).
  - Plain-photo grain (`EditPipeline.addPlainGrain`, no film look): monochrome, zero-mean,
    `FilmGrain`'s cell size and strength (`plainGrainStd` 0.018 on grey at 50), added in
    encoded sRGB with weight min(1, 5·Y(1−Y)). Keep every Core Image intermediate opaque:
    CIColorMatrix un-premultiplies, and on CIRandomGenerator's random alpha that made
    sparse bright speckle that washed the photo out (the old `addGrain`).
  - No burst (RAW can't burst).
- **Controls:**
  - One control row: FOCUS/WB/ISO/SHUTTER/EV/LOOK (LOOK in Photo only). The owner wants
    all of them visible at once; don't hide them behind a "more"/PRO toggle (tried in #12,
    reverted). White = auto, yellow = manual.
  - Scrub dials for ISO (⅓ stops), shutter (⅓ stops), EV, Kelvin WB and manual focus.
  - Tap to focus/meter, hold to lock AE/AF, drag ↕ for EV, pinch
    to zoom.
  - Remembers the last lens used.
- **Assists:** peaking (4 colors), zebras, RGB+luma histogram (default off), level (shown
  only within ~12° of level), grid, frame lines
  (1:1, 4:5, 16:9, 1.85, 2.39). Frame lines follow the phone's held orientation.
- **Experimental features** sit in Preferences → Camera → **Experimental**, each with its
  own switch (the owner, 2026-12-09: "pls remember options to turn on off these features.
  use experimental section for now"). Every new feature goes there with a `CameraSettings`
  bool until the owner graduates it. Today: Exposure warnings, White balance eyedropper,
  Plain live view, Stacked RAW, All lenses at once.
- **Stacked RAW** (`CameraSettings.rawStack`, `rawStackFrames` 4/8/16, default 8; off by
  default). The owner asked for "multiple shots … ms apart … a la burst mode". What it does:
  - `PhotoPlanner.decide`: stack only for Bayer RAW at 1×, no flash, on a lens whose photo
    output brackets (`maxBracketedCapturePhotoCount` ≥ 2); otherwise the usual shot with a
    note saying why. ProRAW is already Apple's multi-frame merge and can't bracket.
  - Capture (`CameraController.captureStack`): N frames at the exposure the camera has at
    the shutter, as manual-exposure brackets (`RawStackFrames.brackets`: 8 at a limit of 3 →
    3+3+2) fired back to back from `didFinishCaptureFor`. Lens stabilization on where
    brackets support it. Bracket creation and each `capturePhoto` go through
    `PSCatchException`: a refused first bracket falls back to one ordinary frame.
  - Merge (`BayerStack`, written from Hasinoff et al. 2016, the HDR+ paper; no code taken
    from hdr-plus-swift, which is GPL): tile alignment on the 2×2-binned mosaic, 4-level
    pyramid, even-pixel offsets (CFA phase kept, no resampling); merge in 32 px sin² tiles,
    each frame's tile weighted 1 → 0 between 1.5× and 3× the noise expected at its
    brightness (`k·√(signal + c)`, k = the frame's median tile). The reference always
    counts fully, so moving things show once, from the first frame. ~0.25 s per 12 MP frame
    on an M-series Mac with -O (expect ~0.5–1 s on a 12 Pro), merged while the next frames
    arrive; each waiting frame is a 24 MB copy, so one stack at a time (`stackBusy`).
  - Output (`DNGPatcher`): the first frame's DNG with the merged mosaic appended
    uncompressed (16-bit), its raw IFD pointed at it (compression 1), black/white levels
    ×2–4 to keep the average's precision (`usableScale`), and NoiseProfile divided by the
    effective frame count. Everything else (matrices, opcodes, EXIF, GPS, preview) is
    Apple's. The old compressed data stays unreferenced in the file (~+24 MB a shot).
  - **Checked against frame 1 before saving** (`StackCheck`, `checkedMerge`). On the phone
    stacks came out stops too bright, washed out to pale pink, mostly in dark scenes (the
    owner's first tries, 2026-12-10). Nothing says the camera's pixel buffer is in the DNG's
    units (the old test divided only when the buffer peaked above the white level, which a
    dark scene never does) or linear when the DNG has a LinearizationTable. So the merged DNG
    and the camera's own frame 1 are both developed plainly (CIRAWFilter draft, ~192 px,
    no boost/tone map/NR) and fitted pixel by pixel (linear luminance, least squares):
    - a slope off by a power of two → the samples are rescaled by it and measured again;
    - with a LinearizationTable, the identity table (`replacingRaw(identityLinearization:)`)
      is tried too; the best fit is kept;
    - each try logs `stack check: … slope … (±x EV), offset …`, and the last line says
      which was kept and whether the DNG has a table. Levels come from the raw IFD itself
      (`DNGPatcher.levels`), ImageIO's DNG dictionary only as a fallback.
    - ⚠️ The cause is still unconfirmed: the log will say which try matched.
  - Falls back to the first frame, with a toast, if the buffer and the DNG disagree on size,
    the buffer isn't a plain mosaic, or fewer than two frames arrive. `Shot.stackFrames`
    records it; the viewer's badge reads "RAW ×8".
  - **Also shoot ProRAW to compare** (`CameraSettings.rawStackCompare`, default on while
    Stacked RAW is experimental; shown only where `proRAWAvailable`). The owner: "for the
    stack, can we also shoot a normal proraw so we can compare". Each stacked press also
    saves an ordinary ProRAW of the same moment, against Apple's own multi-frame merge.
    - ProRAW is on in the photo output while it's on (`proRAWOnOutput`, see "RAW only"),
      so no press reconfigures. The planner still picks Bayer for the frames
      (`PhotoDecision.compareProRAW` marks the companion; `PhotoPlanner.comparison` is its
      request: `.quality`, the chosen resolution, no flash, the camera's own exposure).
    - `CameraController.captureStack` queues it right behind the last bracket
      (`StackCaptureProcessor`'s `fire` says which is last), so the frames stay back to
      back. Refused there (`PSCatchException`) or the stack ended early → fired once the
      frames are in (a fresh copy of the settings); refused again → a toast. It counts in
      `capturesInFlight`, so the session waits for it.
    - Brackets refused with ProRAW on: at plan time (`maxBracketedCapturePhotoCount` < 2)
      or when building/firing the first bracket, the press saves the ProRAW alone with a
      toast ("…saved the ProRAW only"), never a crash or a lost shot.
    - Library: its own shot with `Shot.compareOf` = the stack's id (chosen up front,
      `PhotoPlan.shotID`), `captured` at its firing, so it sorts just before the stack
      (stored once merged). The viewer's badge reads "PRORAW (COMPARE)" (`Shot.badge`).
      The camera thumbnail and `lastSavedShotID` stay the stack's; Auto Export exports
      both. Archives carry `compareOf` and `stackFrames`. The name avoids the grouped
      shots' `groupID`.
    - Log: `brackets on …` now adds "ProRAW on output" and the RAW formats; `stack: …
      ProRAW on output yes, compare yes`; `stack compare: ProRAW queued behind the last
      bracket`; `stack compare: ProRAW captured N ms after the stack's first frame (M ms
      after its last)` (`StackCompareClock`, `AVCapturePhoto.timestamp`); `saved ProRAW …
      to compare with stack …`.
    - ⚠️ Unknown until the device: whether Bayer brackets still run, and the bracket limit,
      with ProRAW on in the output (that also applies to stacking in ProRAW mode, which the
      planner already allowed), and how long the ProRAW lags the frames.
  - **Protect highlights** (`HighlightProtect.swift`, `CameraSettings.rawStackProtect`:
    `HighlightProtect.auto` = −1 by default, 0 off, 1–3 stops; an Int so any saved value
    decodes). The owner: "any way to have the stack help us out with over or underexposed
    elements", "will this help with things that are very dark and very bright in the same
    photo". Google HDR+'s approach: underexpose every frame, and let the merge pay the
    noise back.
    - k: Auto reads the live view's blown share (`LiveExposureStats.clipped`, the pre-look
      video frame; measured whenever Auto is on, `measuresLiveForStack`, not only with
      exposure warnings): < 0.1% → 0, < 2% → 1, < 8% → 2, else 3 (`autoThresholds`,
      untuned; the video's tone mapping hides highlights the RAW clips). Logged at each
      press: `protect highlights: Auto → k stops (live view x% blown)`. k = 0 is the stack
      exactly as before.
    - Frames: always the count chosen in Preferences (`HighlightProtect.frames`). It used
      to force 8 for k = 1 and 16 for k ≥ 2; the owner: "it only does 16 frames. setting
      to 8 doesn't work".
    - Exposure (`HighlightProtect.split`): the metered shutter shortened first, then the ISO
      lowered once the shutter hits the format's minimum; `achieved` (≤ k at the limits) is
      what's recorded and paid back. Logged: `stack: protect highlights k stops: metered … →
      shot … (−x EV)`.
    - DNG: `DNGPatcher.withBaselineExposure` raises BaselineExposure by the achieved stops
      (in place if the tag exists, else IFD0 is copied to the end with the tag added), on
      the merged DNG or the first-frame fallback, so every develop (CIRAWFilter applies it;
      `developReport` prints "DNG baseline") is back at normal brightness. If the patch
      fails the shot is saved dark, with a toast. The quick preview is brightened by k.
    - `Shot.stackUnderexposure` records it; the badge reads "RAW ×16 · −2 EV".
      `Shot.sceneEV100` (= `ev100` − k: the EXIF holds the shorter shutter) feeds
      `filmRAWExposure`, so the film develop isn't nudged 0.122 EV/stop brighter.
    - Film looks keep the headroom: `withFilmDevelopExposure(for:)` sets
      `EditRecipe.rawHeadroom` on a protected stack, and `recoversHighlights` includes it,
      so `rawExposureSplit` keeps `recoveryHeadroom` (3 stops) out of the SDR develop
      whatever the sliders say. The first develop (`ShotRenderer.prepare`) also settles a
      starting Highlight Recovery where the grade has none
      (`HighlightProtect.startingRecovery`: k=1 → 30, 2 → 50, 3 → 70).
    - Original (non-film) looks get the baseline but no headroom: CIRAWFilter's own render
      rolls off highlights with its tone curve, and whether the protected sky survives that
      SDR render is unknown until the device. The classic Apple Tone (`printsAppleRender`, older
      edits) still reads the EXIF EV100 in `appleToneExposure`, so a protected stack under it
      develops ~0.12 EV/stop darker (known, small); the Apple Tone strength doesn't.
    - **Shadow bias follows the frames down** (`Shot.shadowBiasStops`, stacks saved from
      2026-12-10). CIRAWFilter subtracts a black offset of its own, `shadowBias` (16 on the
      12 Pro's Bayer DNGs at ISO 32, 13.75 at ISO 250, 0 on ProRAW), in sensor units,
      *before* the DNG's baseline exposure. On frames k stops under, the baseline lifts the
      picture back but the offset stays put, so it eats k more stops of shadow: blue goes
      negative first, so the shadows come out darker, warmer and about twice as saturated.
      That was the owner's first protected stacks' look (FDC1A6D5, k = 2, next to its compare
      ProRAW: 25th percentile luminance ~0.006 vs 0.026, blue < 0 in 72% of the develop vs 0%).
      Proven with no stacking at all: a plain Bayer's own samples, relabelled 2 stops under
      (black 2112, white 16380, baseline +2: an ideal converter gives the same picture)
      developed with everything below ~0.1 crushed and blue negative in 32% of the frame;
      with `shadowBias` ÷ 4 it matched the plain frame within ~1–3% at every level. Not
      the black level (the merged mosaic's floor sits at the declared 2112 and is linear
      against the ProRAW per channel within ~3% from −4 to 0 stops), not the NoiseProfile
      (no effect), not #87's units (slope 1 against frame 1: same exposure, same bias).
      `EditPipeline.readDefaults(raw, shadowBiasStops:)` divides the camera's bias by
      2^k and `configure` always applies `RAWDefaults.shadowBias`. Stacks saved before keep
      the camera's bias, and their look.
    - Diagnostics: `RAW exposure: … (stack frame 1)` and `RAW exposure: … (merged stack, N
      frames)`: the clipping the protected frames recorded. The shot's viewer note uses the
      merged check, its "dark" measure less k.
  - The log has everything: the bracket limit per lens at each reconfigure, the split,
    every frame's gap in ms, each merge's time, median shift and weight, and the write.
  - ⚠️ Never run on a device. Unknowns: whether Bayer brackets work at all on the 12 Pro,
    whether the pixel buffer's units match the DNG's (the processor rescales a buffer that
    peaks above the white level), whether Apple's DNG uses tiles, and whether
    `CIRAWFilter` likes the patched file (developing it is the real test).
- **All lenses at once** (`CameraSettings.allLenses`, off by default; the owner: "a way to
  take a .5/1/2 x shot all at the same time?"). One press, one photo per back camera, from
  the same instant (AVFoundation's constituent photo delivery on a virtual device).
  - The back camera runs as the virtual device with the most lenses (triple, else dual
    wide, else dual: `CameraController.virtualLens`, found in `discoverLenses`), at the
    zoom where the main camera's frame is (`AllLenses.mainZoom`: the first switch-over when
    there's an ultra wide). `resolvedLens` swaps it in for any back lens while the setting
    is on and back out when it's off; it's never saved as `lastLensID`. The front camera
    is unchanged.
  - No zoom (pinch toasts why, Camera Control gets no zoom slider, `enforceZoomLock`
    leaves the virtual device alone: its 1.0 is the ultra wide). The lens picker shows one
    yellow ALL chip (`lens.all`).
  - `configurePhotoOutput` turns `isVirtualDeviceConstituentPhotoDeliveryEnabled` on and
    logs what the phone offers: constituent delivery, RAW formats (ProRAW? Bayer?), max
    size. Apple has said Bayer RAW is single-camera only (WWDC 2021), so:
  - `captureAllLenses` tries ProRAW (when ProRAW is on), then HEIF (or JPEG). A format
    that throws (caught by `PSCatchException`) or comes back with no photos is skipped
    until the next reconfigure (`allLensesFailed`); if all are refused it takes an ordinary
    photo. Flash and burst don't apply.
  - `AllLensesCaptureProcessor` saves each lens's photo as its own shot (ProRAW → `.proRAW`,
    else `.processed`), widest first a millisecond apart (`AllLenses.captureDates`), sharing
    `Shot.groupID` with `Shot.groupZoom` (0.5, 1, 2). The viewer's info line says
    "0.5× of all". The camera thumbnail opens the main lens's shot. The grid doesn't group
    them yet.
  - ⚠️ Never run on a device. Unknowns: whether the 12 Pro delivers all three lenses (some
    developers report constituent photos always at the highest resolution), whether ProRAW
    works with it, whether manual exposure/WB/focus behave on the virtual device, and how
    the viewfinder looks at the switch-over zoom.
- **White balance eyedropper** (`WhiteBalancePick.swift`, `CameraSettings.wbEyedropper`;
  the one piece of the Lumen experiment worth keeping). The WB dial's eyedropper arms
  `CameraController.pickingWhiteBalance`; the next viewfinder tap (`CameraView.handleTap`,
  before focus) calls `pickWhiteBalance`: `PreviewRenderer.sampleClean` averages the live
  frame (before the look, linear) in a square 6% of the short side, refuses blown (≥ 0.92)
  or dark (luma < 0.012) patches, and corrects today's device gains by g/r and g/b
  (smallest gain 1, clamped). It then re-samples after 0.6 s and refines up to twice while
  the spot is > 2.5% off neutral. The result is stored as `WhiteBalanceMode.picked(kelvin:
  tint:)` (temperature + tint, so it carries over to another lens); the dial moves it back
  to plain Kelvin. Device gains are the RAW's As Shot white balance, so the develop follows.
  Closing the WB dial disarms it. UI tests pretend the lens takes custom WB.
- **Exposure warnings** (`ExposureCheck.swift`, `CameraSettings.exposureWarnings`, on by
  default). The owner: "better recognition of over/underexposed … but with less crowding on
  the screen". A local experiment (branch `claude/lumen-archive`, never merged) drew
  "RAW-recoverable" vs "sensor-clipped" zebras from the *video*, which can't know either;
  the owner found it "kinda trash". So this one is honest about its source:
  - Live: `LiveExposureStats` on a 90×120 sRGB copy of the camera's frame before the look
    (the film looks' shoulders never reach white): any channel ≥ 250/255 = blown, luma ≤
    6/255 = crushed. `ExposureWarning` adds hysteresis (▲ on at 2% blown, off under 1%; ▼
    on at 45% crushed, off under 35%). The only UI is `ExposureBadge` on the EV readout.
  - Hold EV (≥ 0.3 s, simultaneous gestures; the lift's tap is swallowed via `heldEV`):
    `PreviewRenderer.blinkOverlay` flashes blown red / crushed blue every 0.35 s.
  - After the shot, the truth: `RawExposureCheck.measure` reads `AVCapturePhoto.pixelBuffer`
    (Bayer mosaic, or ProRAW's 16-bit RGBA) against the DNG's BlackLevel/WhiteLevel: share
    of 2×2 cells with a sample ≥ 98% of white, and the median in stops below clipping.
    Stored on `Shot` (`rawClipped`, `rawStopsUnder`); the viewer shows "N% clipped" from 1%
    and "dark" from 6.5 stops under; the camera thumbnail gets a red dot.
  - Every shot logs the live reading at the shutter and the RAW check (with the brightest
    sample, to confirm the buffer and the DNG agree on units). ⚠️ Untested on device:
    compare the two and tune the live thresholds; check `brightest` ≤ `white`.
- **Hardware:**
  - Volume buttons fire the shutter (`AVCaptureEventInteraction`).
  - iPhone 16 Camera Control gets system zoom and EV sliders.
  - The Action button works via App Shortcuts or the Control.
- **GPS:** works offline. Written to EXIF (position, altitude, speed, compass heading),
  and `PHAsset.location` on export.
- **Library** (§4 "Library, trash and retention"):
  - The viewer opens on the newest shot. A shot still saving gets its "Developing…" page
    at once (over the camera's preview once it arrives), never the previous photo
    meanwhile. Newest on the **right** (like Photos): the pager and the filmstrip run
    oldest → newest, so older shots are to the left. Paging, swipe down to dismiss.
  - Header: camera, share · ⋯ (Copy/Paste Grade, Archive RAW…), Keep (bookmark), trash.
    An info line shows RAW type, date, the look (tan, after the date), exposure and days left. Bottom: grid (left, above
    the filmstrip), edit and export (tan).
  - The grid is its own screen inside the viewer (not a sheet), with a camera button
    straight back to shooting; tapping a photo opens it, and swiping that photo down
    returns to the grid, scrolled to that photo (`RollGrid.focus`). Like Photos, oldest at
    the top and newest at the bottom right; it opens at the bottom.
    - The viewer keeps the grid built behind the photo (`visible` false: opacity 0, no
      hit testing, hidden from accessibility, no nav bar), following the current photo,
      so it appears at once. Rebuilding it each time lagged, and `defaultScrollAnchor(.bottom)`
      on the lazy grid with pinned headers left it black until the first scroll: it scrolls
      explicitly (`RollGrid.scroll`).
    - Going back to the grid (swipe down, or the grid button) flies the photo from where it
      is on screen into its cell (`PhotoViewer.returnToGrid`, `Flight`; the cell stays empty
      until it lands: `hiding`), like Photos.
  - Zoom like Photos (`ZoomableImageView`, a UIScrollView): pinch anchored under the
    fingers with pan at the same time, rubber-banding, double-tap fit ↔ 2.5×, up to 2×
    native pixels (4–8×). At 1× the scroll view has nothing to scroll, so swipes page and
    swipe-down dismisses; zoomed in, drags pan and never dismiss. A full-size copy (long
    side ≤ 4096), rendered from the RAW with its grade, loads once zoomed past 1.3× and is
    dropped when the page leaves.
  - **Zoom-to-crop** (iOS 17 Photos' Crop button when zoomed): past 1.2× a Crop pill fades
    in at the top right (`viewer.zoomCrop`). Tapping it crops the grade to exactly what's on
    screen (`ZoomingScrollView.visibleRegion`, composed with any crop the grade has:
    `CropGeometry.composed`; crops live in the turned/flipped/straightened frame the viewer
    shows, so they simply nest), saved through `ShotStore.setRecipe` (re-renders; Edit →
    Crop → Reset takes it back). The visible piece flies back to fit at once, and the page
    keeps showing that piece, not "Developing…", until the re-render loads (`PinnedCrop`).
  - Grid by day; Select → export, share, Keep, Apply Look… (a sheet; any look onto every selected
    photo, as the editor's Looks tool would: `EditRecipe.withLook`), copy/paste grade,
    Archive RAW, trash; Trash view.
  - Selecting like Photos (the owner: "hold to select multiple photos needs to work as well.
    in select mode press to select as well"): hold a photo to start Select mode with it
    selected (a haptic); in Select mode a tap toggles a photo and a hold does too; keep the
    finger down and drag, or sweep sideways in Select mode, to select (or, starting on a
    selected photo, deselect) the run between (`GridSelectGestures`, `GridSweep`).
    - The hold and the sweep are UIKit recognizers on the grid's own `UIScrollView`, found
      from a view inside its content; SwiftUI long-press/drag gestures in a `ScrollView`
      block scrolling or get cancelled by it, depending on the iOS version. The scroll
      view's pan waits for the sweep to fail, which it does at once unless the drag is
      sideways in Select mode, so a vertical drag still scrolls. Cells report their
      `.global` frames into `GridCellFrames` (a plain reference: no re-render while
      scrolling); a long press's lift is never also a tap (`pressEnded`).
    - No auto-scroll at the edges yet: a run is limited to what's on screen.
- **Intro** (`IntroView`, first launch; Preferences → General → Show Introduction brings it
  back over the camera, which pauses meanwhile): what the app is, shooting gestures, looks
  and the Default Grade, the library and editor, then camera and location access, each
  with why. The camera screen isn't built until the first intro is done, so its permission
  prompt never sits under the intro; Skip leaves the prompts to the camera as before.
  UI tests never see it unless launched with `-uitest-intro` (`IntroTests`).
  - Import RAW Photos (system picker, no permission) and Import Archive in Preferences →
    General.
- **Editor:**
  - Tools: Looks (15 plus Original, in named sets; the Apple Tone slider under the
    strip) · Tone (Exposure ±6 stops, Contrast +
    Pivot under film looks / + Fade otherwise, Shadow/Highlight, Whites/Blacks, Fade (film),
    Highlight Recovery (film), Light (People, Foreground), Sky) · Color (Balance, Saturation + B&W, Crossover, Mixer) · Texture (Grain amount 0–200
    = up to 4× the look's + Grain Size 0.25–3×, Halation, Detail, Vignette, Noise) · Crop.
    Ranges follow Chromagraph's (the owner's screenshots, 2026-11-19); film engine 5 has
    the tone details.
  - **Optional controls** (the owner: "let's work on all the ideas. allow turning them on
    off in settings"): `EditorExtra`, each switchable in Preferences → Processing → Editor
    Controls (`@AppStorage("editor.hiddenControls")`, hidden ids; all on by default). Every
    one is nil = off in the recipe, so older grades decode and render unchanged (no engine).
    - **Film tool** (film looks only; its own tool on the bar): Printer Lights (warm/cool,
      magenta/green: ±2 printer points of log exposure per print layer, `printerR/G/B`),
      Push/Pull (negative contrast ×2^(0.2·stops) about grey, grain scales with it; fog was
      tried and brightened everything) and Flashing (a pre-exposure up to 8% of grey's, in
      log exposure), Silver Retention (dyes pulled −0.35 toward their mean + 0.1 × neutral
      density; per-cell print-cube path) and Grain Colour (`FilmPipeline.grainChroma`),
      Halation Size and Colour (`halationStrengths`). Printer/push/flash/silver are
      `FilmControls` fields in the film math, mirrored in `filmmodel.py` and covered by
      parity (`ctl6`, `ctl6b`); the recipe → controls glue is `FilmControls.withFilmTool`
      in EditRecipe.swift (FilmModel.swift stays Foundation-only).
    - **Every look** (`ExtraGrades`): Colour Grading (Shadows/Midtones/Highlights Tint: hue +
      amount, luminance-neutral tints weighted by luminance) and the parametric Tone Curve
      (Highlights/Lights/Darks/Shadows, monotone, black and white fixed) baked into one 33³
      sRGB cube; Dehaze (wide unsharp mask + black point + saturation, or a blue-grey veil);
      the Sky mask with exposure (±2 stops) and saturation (`EditorExtra.masks`, shown as
      "Sky"). The sky is found by colour (bright, not warm, not green) and position (top),
      blurred. The Subject sub-tab was removed (2026-11-24, the owner: "remove
      tone->subject"); `subjectExposure` / `subjectSaturation` still decode and render
      (Vision's foreground mask, `ExtraGrades.subjectMask`) for grades that used them.
    - **People and Foreground** (Tone → Light, the tab before Sky; same `EditorExtra.masks`
      toggle, now "People, Foreground & Sky"; `EditRecipe.peopleExposure` /
      `foregroundExposure`, 50 per stop, ±2, nil = off; slider ids `editor.slider.peopleExposure`
      / `editor.slider.foregroundExposure`; `PeopleMask`). The owner, on a ferry photo of two
      people against a bright sky: "any way to brighten the faces in this photo without the
      sky?", then, on a faces-only mock-up, "looks a tad fake when it's just the face … the
      whole people in the foreground, not just the face, in a very natural way". Light and
      Sky are two tabs because the panel fits two sliders.
      - Masks, measured once per shot (`PeopleMask.masks`, off the main thread: the editor's
        `loadPeopleMasks`, `ShotRenderer.render`) on an upright image in the develop's frame
        before the edit's geometry: the RAW at the camera's own develop (1536 px), else the
        processed original or the camera's preview. 512 px long side, cached in
        memory (4) and as `people.mask` in the shot's folder (keyed by the original's size and
        date; not archived). `EditPipeline.apply(…, people:)` stretches them over the develop
        and runs them through `orient` and `crop` like the photo (`PeopleMask.framed`), so they
        follow rotation, flip, straighten and crop (Apple Tone's pattern). Until they arrive,
        People renders nothing and Foreground uses the sky alone.
        - **Apple's mattes first.** An iPhone ProRAW carries Apple's own mattes as SubIFDs of
          IFD0 (half the photo's size, 8-bit, lossy JPEG: Compression 34892, Photometric
          52527, NewSubfileType 65540), named by SemanticName (tag 52526):
          `urn:com:apple:photo:2018:aux:portraiteffectsmatte` (people),
          `…2019:aux:semanticskinmatte` (skin) and `…2020:aux:semanticskymatte` (sky). They're
          far better than Vision's after the fact (the owner's ferry photo: whole bodies with
          soft edges, a sky that follows the mast). `PeopleMask.appleMatte` tries ImageIO
          (`CIImage(data:options:)` with the auxiliary matte options) and else finds the SubIFD
          with `DNGPatcher.semanticImage(named:)` and decodes its JPEG strips or tiles
          (`PeopleMask.decode`), then applies the DNG's Orientation (`DNGPatcher.orientation`)
          so it matches CIRAWFilter's oriented develop. People = the portrait matte, faces' extra
          = skin matte × people, Foreground's "not sky" = 1 − the sky matte (kept in the map's
          `sky` channel; our colour-based sky isn't computed then). Bayer RAWs and processed
          photos have none and fall back to Vision and our sky mask, below. Untested on a
          device: whether ImageIO exposes them for DNG, and whether the matte frame matches the
          develop's default crop exactly (both are stretched over the whole frame).
        - Otherwise people: Vision's person matte (`VNGeneratePersonSegmentationRequest`, `.accurate`) at
          full weight, then the faces (`VNDetectFaceRectanglesRequest` boxes grown 1.35 × 1.55,
          raised 12% for the forehead, feathered ellipses, × the matte) get `faceExtra` (25%)
          more of the amount, as a second pass.
        - The matte's edge (the owner, on a mock-up: "can we smooth the edges somewhat? looks a
          bit unnatural"): refined against the photo with a guided filter (He et al. 2010,
          `PeopleMask.guidedFilter`, on the CPU at mask size: guide = the develop's sRGB
          luminance, radius 1% of the long side, eps 1e-3), so it follows the real silhouette
          and hair. People then lifts max(refined matte, 40% × the matte dilated 1.5% and
          blurred σ 4%): a light falloff, so the lift fades into the surroundings instead of
          stopping at the outline. Foreground's people and the faces use the refined matte
          without the falloff (no halo into the sky). Then a 2‰ feather. ~100 ms at 512 px
          (measured with -O on Linux).
        - Foreground: max(1 − sky, person matte), softened 3‰. The sky is the same mask Sky
          Exposure uses (computed once when both are on).
      - A lift adds colour (`PeopleMask.saturationPerStop`, 15% per stop, inside the same
        mask; darkening adds none), luminance-preserving in linear Rec.709
        (`saturationMatrix`): a pure gain looked flat and grey.
      - Shaped by brightness (`PeopleMask.liftWeight`, multiplied into the mask on the GPU by
        `PeopleMask.weight`): none at 7 stops under 18% grey and below, all of it from 3 stops
        under up, a smoothstep on luminance^0.25 between, so beards, caps and jacket shadows
        stay near black while skin lifts (the owner: the AI edit looked crisp because of
        that; a flat gain washed the blacks). On Original a lift also fades out from 0.35
        linear luminance to white (`holdFrom`/`holdTo`); under film looks the film's
        shoulder and Highlight Recovery hold the highlights. In between, the mask blends the
        full lift (a weight of ½ is half the gain, not half the stops).
      - Where: under film looks on scene light just before the film (after Sky Exposure, like
        a graduated ND), so the film prints the lifted people with its own curve and colour.
        On Original at the same point, before Shadows/Highlights and the tone curve, so those
        shape the lift the same way (Original's Sky Exposure stays after the curve).
        Never in the live viewfinder (`animateGrain`).
      - Headroom: only darkening (either below 0) keeps the film develop's
        `recoveryHeadroom` (`recoversHighlights`). A lift never needs it: what's under the
        develop's white stays under it until the film's shoulder takes it, so a lift alone
        develops exactly as before.
      - A look change clears both, like the sky's; Copy/Paste and the Default Grade carry them.
      - Diagnostics: `people mask <id>: built in N ms (512×384), people from Apple's portrait
        matte | Vision, faces from Apple's skin matte | Vision (N found), sky from Apple's sky
        matte | the colour-based sky mask, person x% of the frame (read portrait matte
        2016×1512 via ImageIO | DNG SubIFD, …)` or `(no Apple mattes in the file)`; on failure
        `people mask <id>: person segmentation failed …`. The develop report adds `People ±x,
        Foreground ±y stops`.
    - **Black Point** (Tone → Black Point, RAW photos, any look; `EditRecipe.rawBlackPoint`
      0…100, nil = 0; `EditorExtra.blackPoint`; slider id `rawBlack`). The owner loved the
      colour of the first protected stacks and wanted it "cheaply". That look was
      CIRAWFilter's own black offset (`shadowBias`) eating k more stops of shadow (fixed for
      new stacks by #88, see Stacked RAW → "Shadow bias follows the frames down"), so this
      is that offset as a control: `EditPipeline.shadowBias(defaults:recipe:)` = the
      camera's bias (scaled for a protected stack) + Black Point × the same scale, set in
      `configure` before white balance and the colour matrix. It works on ProRAW too (its
      bias is 0 by default; same units).
      - Matched on the owner's scene: its ProRAW best matches the stack at +50 (mean encoded
        error 0.029 vs 0.126 at 0). Through the film pipeline, ProRAW + 50: saturation 0.52,
        25th-percentile luminance 0.0023; the stack as shot 0.51 and 0.0023; ProRAW plain
        0.20 and 0.051.
      - It's a sensor-level black, so a darker or underexposed scene is affected more, and
        a Bayer RAW (camera bias ~16) crushes a little more at the same setting than ProRAW.
        Past ~1000 Core Image breaks (the picture goes white), so it's clamped to 0…100.
      - Kept through a look change (`resetTone`), like the rest of the RAW develop.
      - `scripts/film-render` takes `--bias`, `--headroom`, `--recovery` and `--nr` to render
        a DNG the way the app does.
    - **Highlight Recovery** (Tone → Highlight Recovery, film looks; `EditRecipe.highlightRecovery`,
      `FilmControls.recovery`; not an optional extra). The owner: "the sky oftentimes goes
      white... I haven't really found a group of settings that works to fix this consistently".
      - Two causes:
        - The plain develop is SDR, so it clips scene light above its white, about 2.5
          stops over grey.
        - Every look's print is near white by ~+3 stops (encoded luminance at +3 / +4 / +6:
          Punch 0.96 / 0.98 / 0.99, Phromagraph 0.86 / 0.91 / 0.94).
      - None of the existing controls could recover the sky:
        - Highlights − darkens nearly everything above −3 stops.
        - Whites and the old post-film Sky Exposure only turn flat white into flat grey.
      - The fix has two parts:
        - The develop keeps `EditPipeline.recoveryHeadroom` (3 stops) out of the RAW filter
          and applies it after, in float (`rawExposureSplit`), so nothing clips up to
          ~+5.5 stops.
        - The print cube re-exposes scene levels above `recoveryKnee` (+1 stop) by
          −recovery·0.75·softplus((x − 1)/0.5)·0.5 (`exposureShift`, the engine-5 per-cell
          path; hue-preserving; slope > −0.75, so it can't fold).
      - Results at 100: +3 → +6 stops print 0.81 → 0.91 on Punch, 0.69 → 0.80 on Phromagraph.
        Grey and shadows stay within ~0.01.
      - It's a `FilmControls` field that is 0 when off: no engine. It's mirrored in
        `filmmodel.py` and covered by parity (`ctl7`, `ctl7b`). The monotonic test covers
        it with every tone extreme.
      - Apple Tone (the strength, a gain on the plain develop) keeps the headroom like any
        film photo. The classic Apple Tone switch gets the shoulder but no headroom: Apple's
        render has its own highlight roll-off.
    - **Sky Exposure under film looks acts before the film** (`EditPipeline.filmSkyMask`), like
      a graduated ND, so the film renders the darkened sky's clouds below its white.
      - The mask comes from the film's own rendering of the photo at quarter size (no grain
        or halation) and is scaled back up.
      - Sky Saturation, and Original's Sky Exposure, still apply after.
      - Sky Exposure also gets the develop headroom (`EditRecipe.recoversHighlights`).
        Without it the sky was already clipped to colourless white in the develop, and
        darkening it gave flat grey even before the film. The owner: "sky just goes grey
        instead of getting its color back".
      - This changed how film photos edited with Sky Exposure in the two days after #61
        render.
    - **Apple Tone is a switch plus an Amount slider again** (2026-12-10, the owner: "it
      should be Apple tone on off and then a slider for it ... like the old control. The old
      control used to work, the new control does not"). `EditRecipe.appleToneOn` (toggle id
      `appleToneOn`, `editor.toggle.appleToneOn`; `EditSession.setAppleTone`) and
      `appleToneAmount` (`Adjustment.appleToneAmount`, `editor.slider.appleToneAmount`,
      shown only while on). Under a film look, on = the classic path below
      (`printsAppleRender`: Apple's whole render, un-rendered by engine 2, at the viewfinder's
      brightness); turning it on restores the camera's local tone mapping (if it was 0) and
      the camera's `rawBoost`. On Original, on/off = `rawLocalTone` > 0, Amount the same
      field. The gain-map strength below is no longer offered: edits that have it read as on
      at their strength and render as before until Amount moves, which puts them on the
      classic render (`testAppleToneSwitchAndAmount`). Why the gain map did nothing on the
      phone is unknown (its `Apple Tone map …` Diagnostics line would say).
      - **Amount under a film look blends off → on** (`EditRecipe.appleToneMix`, nil = 100;
        2026-12-10, the owner: the slider "doesn't go b/w before apple tone and after apple
        tone"). It was `rawLocalTone`, Apple's LTM inside the Apple render, so 0 was still
        Apple's tone curve and brightness, never the photo with Apple Tone off; and on a Bayer
        DNG (plain or a stack) `CIRAWFilter.isLocalToneMapSupported` is false (checked on two
        of the owner's DNGs), so it did nothing at all. Now `EditPipeline.develop` takes both
        develops from one filter (a CIRAWFilter's output image keeps the settings it was made
        with: checked on macOS), and `apply(…, appleToneOff:)` renders the photo with Apple
        Tone off (`withoutAppleTone`) and on, and dissolves between them in linear light
        (`testAppleToneAmountBlendsOffAndOn`). At 100 nothing extra is rendered; at 0 only the
        off photo. Between, every render does both graphs (twice the work while dragging).
        Turning Apple Tone off forgets the Amount. `rawLocalTone` stays at the camera's in
        the Apple render, with no control.
    - **Apple Tone** (in the Looks tool, under the looks strip, on a RAW; `EditorExtra.localTone`
      (stored id kept) hides it; the row's ⓘ shows the `local` help; slider id
      `editor.appleTone`). The owner noticed the viewfinder under Phromagraph looked better
      than the saved photo: the face lifted out of a hat's shade, clouds in the sky. That's
      Apple's local tone mapping, baked into the live video, which engine 2's un-render can't
      undo (it removes only Apple's *average* curve). The flat RAW develop has none.
      - **Film looks: a 0…100 strength** (`EditRecipe.appleToneStrength`, nil = 0;
        `usesAppleToneMap`; `AppleToneMap`, AppleToneMap+Image.swift). It borrows *only*
        Apple's local tone mapping, as a gain map measured from the RAW:
        - Two develops at 640 px long side, identical except `localToneMapAmount` (the
          camera's own vs 0; the rest at the camera's defaults, SDR, no sharpening). Each
          one's luminance goes to scene light through engine 2's un-render curve (the same
          curve for both, so Apple's global curve cancels): map = log2(scene on / scene off).
        - Smoothed (Gaussian σ 3 ‰ of the long side), its median subtracted (regions move
          relative to each other; overall brightness stays with the film's natural develop
          exposure), clamped to ±3 stops. A floor of 0.002 scene light keeps black noise out.
        - Applied on the plain scene-light develop, before `EditPipeline.orient` (the map is
          measured on the unrotated develop, so it follows rotation, flip, straighten and crop),
          before Local Tone and the film: develop × 2^(map × strength/100) (`AppleToneMap.apply`:
          the map upsampled, `CIGammaAdjust` power = strength, `CIMultiplyCompositing`). 0 adds
          nothing to the graph: exactly the plain develop. Not in the live viewfinder (it
          already shows Apple's version).
        - Cached per shot: memory (4 maps) and `appletone.map` in the shot's folder (UInt16 over
          ±3 stops; keyed by the original's size and date, so a replaced RAW rebuilds it; not
          archived). Built off the main thread by `ShotRenderer.render` and
          `EditSession.loadAppleToneMap` (the preview renders without it until it arrives).
        - Diagnostics: "Apple Tone map …: built in N ms (w×h), p5 …, p95 … stops"; the develop
          report and `developSummary` carry the strength.
        - Untuned: Apple's LTM at its default amount is the 100 point. The map is computed
          from the camera's own develop, so it doesn't follow the edit's exposure or white
          balance (it's the rendering the viewfinder showed).
      - **Original: Apple's own local tone mapping** (`rawLocalTone`, `Adjustment.appleToneOriginal`,
        default and detent the camera's amount). `rawBoost` stays at the camera's default
        with no control.
      - **Why the old model misbehaved** (the owner: "i don't get how apple tone and local tone
        work together", "the RAW apple tone slider seems to be doing a lot more than scaling
        between turning apple tone on or off"). The classic Apple Tone was a switch that printed
        Apple's *whole* rendering (`printsAppleRender`: the RAW developed with `rawLocalTone`
        and `rawBoost`, fed in `.displayReferred`, with `ViewfinderMatch.correction` as its
        exposure). engine 2's un-render was measured at Apple's defaults, so the RAW tab's
        Apple Local Tone and Film Contrast sliders changed contrast, saturation and brightness
        as well as the local adaptation, and LTM 0 wasn't Apple Tone off.
      - **Classic edits keep their path** (2026-12): `appleTone == true` with no strength still
        renders exactly as before (`printsAppleRender` checks `appleToneStrength == nil`), with
        no UI for its two sliders. The slider shows 100, labelled "Apple Tone · Classic"
        (`appleToneSlider`, `Adjustment.appleToneClassic`); moving it (or double-tapping it to
        0) sets the strength and clears `appleTone`. Kept on a look change (`resetTone`).
      - **Removed controls** (2026-12, the owner: "let's also remove our own local tone, put this
        apple tone slider in the main looks page to replace it and remove the other RAW feature
        we had"): **Local Tone** (`EditRecipe.localTone`, `ExtraGrades.localTone`, our dodge and
        burn: luminance^0.25 blurred at 60 + 15 ‰, gain (average / region)^(0.6 × amount),
        ±2.5 stops) and **Tone → RAW** (Apple Local Tone `rawLTM`, Film Contrast `rawBoost`).
        Their recipe fields still decode and render, so older edits look the same; Local Tone
        is cleared by a look change or a reset, like Subject. No ⓘ entries
        (`testEveryControlIsExplained` checks they're gone).
  - Each tool has
    sub-tab pills and labelled `GradeSlider`s: a default mark and detent, double-tap to
    reset, one undo step per drag.
  - **ⓘ on every tab** (`EditorHelp`, `ControlHelpSheet`): what each control does (film and
    Original wording where they differ) and how the tab's controls work together. Every
    slider and toggle must have an entry (`testEveryControlIsExplained`). Rewritten
    2026-11-24 from the implementation (the owner: "update descriptions for what each
    editing setting does"): one to three plain sentences for a photographer, no
    implementation detail; update the entry whenever a control's behaviour changes.
  - The Mixer shows one slider at a time (a Hue / Saturation / Luminance switch): all three
    didn't fit an iPhone 12 Pro's panel. It reaches full strength from 12% saturation
    (was 22%, invisible on muted film-graded photos), hue ±40°, luminance ±0.4.
  - ✓ saves the grade. ⋯ offers Copy/Paste Grade, Set as Default Grade, Reset This Image,
    Reset to Original and Discard. The export button sits in the tool bar. Undo,
    hold-to-compare: press and hold the photo (or the compare button) for the untouched
    original (`EditSession.untouchedPreview`: no look, no sliders, no crop, the RAW with
    the camera's own develop settings); it used to show the camera's processed preview.
  - Zoom: pinch + two-finger pan (UIKit recognizers on `MetalImageView`), double-tap fit ↔
    2.5×; one finger pans when zoomed. Zoom is a transform in the renderer, so Core Image renders
    only the visible region; zoomed in, `EditSession` switches to a sharper source
    (`loadDetail`, long side ≤ 4096, RAW at the matching scale). Off in Crop (it has its own).
    Zoom and pan frames draw a bitmap of the edit (rendered once it stops changing for
    0.25 s, keyed by `EditSession.recipeRevision`), never the RAW develop + film graph per
    frame, which lagged on device. Slider drags still render the graph live.
  - A discard guard for unsaved changes.
  - **Crop like Photos** (the owner: "poke around and see how iphone does cropping (i.e.
    animations after you crop, how to uncrop, zoom crop, etc. let's try to replicate it";
    `CropController`, `CropInteractionView`, `CropPanel`, math in `CropGeometry`):
    - The box always fills the canvas (centred, as large as it fits inside 26/24 pt
      margins); the rest of the photo shows dimmed around it (55% black at rest, 25% while a
      finger is down), a thin white border and thick L corners. Entering, the cropped photo
      opens out to the whole photo with the box where the crop was; leaving (another tool,
      ✓), the box's piece grows to fill the canvas and the dim fades, ending exactly where
      the cropped photo is drawn.
    - Drag any corner or the whole of any edge (≥ 48 pt touch zones): only the box moves;
      a rule-of-thirds grid shows while touching; minimum 60 pt; stops at the photo's edge
      (a light haptic) and the canvas's; aspect lock (a corner follows the finger's larger
      move, an edge resizes the other way about the centre line). Drag outward to uncrop.
    - Release: after a 0.45 s beat the box and the photo spring together (response 0.42,
      damping 0.86) so the box is centred and full-size again, the same piece of photo under
      it throughout (the animation interpolates the frame and the crop, and the box is
      derived from both).
    - One finger inside the box moves the photo under it; a pinch zooms it about the
      fingers (in = tighter crop, out = looser, down to the whole photo). Both rubber-band
      past the photo (or past the whole photo / 4% of it) and spring back on release.
    - Straighten (±45°, ½° detents, a heavier tick at 0°, an 8×8 grid while dialling): the
      photo turns about the box's centre and grows by the pipeline's auto-fill while the
      box stays still (`CropGeometry.straightened` moves the crop's centre to the same piece
      of photo, then keeps it inside the frame). Any crop inside the unit square is valid,
      because the auto-fill always covers the whole frame.
    - Aspect presets (Photos' list plus 2.39, with a portrait/landscape toggle; `CropAspect`
      is editor state only, never stored): the box animates to the largest centred rect of
      that aspect inside the current crop, then the fill. Rotate (a quarter turn
      counter-clockwise, like Photos) and Flip animate on the old image, the box turning (or
      flipping like a card) with it, and swap to the new image when the canvas gets it
      (`CropGeometry.equivalentPlacement`; `CanvasPlacement.contentChanged`). A flip negates
      straighten so the whole picture mirrors. Reset (shown only when something differs)
      animates everything back. **Auto** (yellow) shows when Vision's `VNDetectHorizonRequest`
      on the camera's preview (turned and flipped) finds a horizon > 0.5° off; tap animates
      the straighten. Its sign (Vision's angle → clockwise straighten) is reasoned, not yet
      seen on a device.
    - Smoothness: the canvas draws `EditSession.cropBasePreview()` (the grade without crop
      and straighten) and turns, scales and moves it itself (`CanvasPlacement`, a
      `CropPlacement` per frame, no SwiftUI updates); its content key is
      `cropBaseRevision`, which crop and straighten never bump, so gestures and springs
      always draw the bitmap. The grade is written (`onCommit`) when a gesture ends, one
      undo step per edit. Reduce Motion: no springs. The rendered grade is computed on the
      straightened frame as before (a vignette or grain in the crop tool's preview is the
      unstraightened one's, turned; the saved photo is unchanged).
    - UI tests: `crop.box`, `crop.handle.<topLeft|top|…>` (UIAccessibilityElements on the
      overlay), `crop.reset`, `crop.auto`, `crop.rotate`, `crop.flip`, `crop.orientation`,
      `crop.aspect.<rawValue>`, and the probe `crop.state` (the stored crop).
- **iOS 18 Lock Screen camera + Control Center control:**
  - The extension writes to Photos when allowed. Otherwise it parks files in
    `sessionContentURL`, which the app imports on launch.

---

## 6. CI/CD

- **`build.yml`:** unsigned `xcodebuild build -target PointAndShoot -sdk iphoneos` on PRs and
  on pushes to `main` (feature branches build only through their PR: one run per change),
  using the newest Xcode on `macos-15`. The same job (one Mac, one queue wait) then runs
  every test on the newest iPhone simulator (`.github/scripts/pick-simulator.py`):
  - `PointAndShootTests` (unit + integration, hosted in the app): settings and recipe
    back-compat, the capture planner's crash invariants, viewer/thumbnail logic, every
    look through the film pipeline on the simulator GPU, and the real Photos library
    (save, RAW pairs with a generated DNG, Zero develop orientation, baking a look).
  - `PointAndShootUITests`: tap targets, the Bayer RAW zoom lock, settings, and the roll flows
    (viewer, delete with iOS's confirmation, Don't Allow, grid batch delete) against
    photos seeded with `-uitest-seed N`.
  - Photos access: the seeding app asks for full access and `LibraryFlowTests` taps
    "Allow Full Access" (the warm-up's `simctl privacy` grant didn't reach the app in CI).
    The scheme runs the UI tests first, so the integration unit tests inherit that access.
    `TEST_RUNNER_CI=1` makes both fail rather than skip without it.
  - When it fails, the errors appear in the run summary. The `build-log` artifact holds the full log; grep it for
  `SwiftCompile` / `in target '…'` to confirm what was actually built.
- **macOS runners are scarce on the free plan** (a few concurrent Mac jobs per account).
  Don't add Mac jobs that could run on Linux, and cancel superseded runs; queued Mac jobs
  can wait many minutes.
- **`testflight.yml`:** a tiny Linux job checks for the Apple secrets first; the Mac job
  runs only when they exist. On push to `main` or `claude/**`, it archives with automatic signing
  through an App Store Connect API key and uploads to TestFlight. The build number is
  `run_number.run_attempt`.
  - **It skips cleanly until these repo secrets exist:** `ASC_KEY_ID`, `ASC_ISSUER_ID`,
    `ASC_KEY_P8`, `APPLE_TEAM_ID`, `BUNDLE_ID`.
  - Setup for the owner is in `CLOUD_BUILD.md`.
  - **It has never run with real secrets.** The first run may need fixes (cloud-managed
    certificates need an Admin key, and the two extension App IDs must register).
- **The repo is public,** so GitHub Actions macOS minutes are free. Secrets stay secret.
- **The owner's Apple Developer Program status is unknown.** If they don't have it, local
  free-team installs (7-day) are the path.

---

## 7. Working conventions

- **One focused PR per fix or feature,** on a `claude/<topic>` branch, branched from
  up-to-date `main`. Push, wait for the green **Build** check, then merge.
- **The owner has authorized merging your own PRs once CI is green.** Use merge commits.
  If you stack PRs, retarget each to `main` before merging it.
- **`main` requires the `build` check** (branch protection, 2026-12-09; branches needn't be
  up to date, and admins can bypass). So GitHub's auto-merge works: enable it with
  merge commits and the PR lands when Build goes green. A merge before then is refused.
- **Verify, don't assume.** A green CI run means it compiles; it doesn't mean it works. Say
  which one you know.
- Keep `README.md` (user-facing features) and this file updated when behaviour changes.
- **Commit messages:** a short imperative subject, plus a bullet body explaining what
  changed and why. Don't put model names in commits or PRs.
- **Style:** small views, `PressScaleStyle` for tappable controls, yellow as the accent for
  "you're in control", haptics on meaningful events (through `Haptics` / `camera.haptic`, which reuse
  pre-warmed generators; don't allocate feedback generators per tap), springs for motion.
  Keep the default screen uncluttered: rarely changed options go behind the format pill or
  Settings, and every hidden state should be visible at a glance. Never block the
  main thread.
- **Tap targets (learned the hard way on device):** SwiftUI hit-tests only what's drawn, so
  transparent padding inside a button is dead space. Taps there fall through to the
  viewfinder's UIKit recognizers and trigger focus.
  - Every custom button needs a full-frame `contentShape` and at least a ~36–44 pt target.
    `PressScaleStyle` adds `contentShape(Rectangle())` automatically; `.plain` buttons must
    add their own.
  - The bottom controls have a near-invisible hit-testable background so gaps between
    controls never reach the viewfinder.
- **One presentation per view:** never chain several `.sheet` / `.fullScreenCover` modifiers
  on the same view. On iOS 26 that silently stopped the Settings sheet from appearing.
  Attach each one to its own anchor: the button that opens it, or a `Color.clear` in a
  `.background { … }` (see `PhotoViewer`).
- **Re-render discipline:** values that change several times a second (histogram, meter
  offset, ISO/shutter in auto) must be read inside small leaf views, e.g.
  `LiveHistogram(camera:)`, never in `CameraView`'s body. Reading them there re-renders the
  whole screen on every tick and makes controls feel sticky.
- **UI tests:** `PointAndShootUITests` runs in the simulator with the `-uitest` launch
  argument (`TestHooks.isUITest`). That mode skips the camera session, permission prompts
  and the intro (unless `-uitest-intro`), and loads default settings.
  - Tests find controls by accessibility identifiers (`strip.*`, `topbar.*` incl. `topbar.format`, `format.done`, `grid.*`, `viewer.*` (incl. `viewer.photo`, `viewer.edit`), `editor.*` (`editor.canvas`, `editor.save`, `editor.tool.<tool>`),
    `mode.*`, `dial.auto`, `viewfinder`, `focus.reticle`, `intro.*`). Probes: `roll.count`,
    `grid.selection` (photos selected), `intro.page`.
  - New controls should get an identifier and, if they're custom, an off-center tap test.
  - **Run them locally first: `scripts/ui-tests.sh`** (a few minutes, no queue). Pass
    `-only-testing:PointAndShootUITests/<Class>/<test>` to run a single test. CI runs the
    same tests after the device build.
- **The simulator can't decode RAW** (CIRAWFilter returns an empty image, native size 0×0),
  so the Zero/Print *develop* is device-only; its tests skip there. Saving RAW pairs, the
  capture decisions and baking from processed photos are all tested in the simulator.
- **Diagnostics log (`Diag`, App/Diagnostics.swift).** While the app is in development,
  log every meaningful event and every failure with `Diag.log(area, …)` /
  `Diag.error(area, …, error)` (errors carry the NSError domain and code). Never per frame.
  - Lines go to the unified log (category = area) and to a ring buffer persisted at
    `Application Support/diagnostics.log`, so the run before a crash survives.
  - Uncaught ObjC exceptions (AVFoundation's instant crashes) are written synchronously
    before the app dies; MetricKit crash/hang reports are added on a later launch.
  - **Brightness reports:** every shot logs the camera's exposure at the shutter (ISO,
    shutter, aperture, meter offset, EV bias, scene EV100, video HDR and global tone
    mapping state), and every RAW develop logs its EXIF exposure, the DNG's baseline
    exposure and the develop exposure (`EditPipeline.developReport`). Compare with another
    app's RAW of the same scene to tell a capture difference from a develop difference.
  - Already logged: launch (build, device, permissions), foreground/background, memory
    and thermal, session errors and interruptions, each shot's capture plan, capture and
    save results (incl. the RAW-pair fallback), Zero develop time, every bake with timing
    and errors, roll size changes, deletes (outcome, error code, access), editor errors,
    Lock Screen imports, and every toast/banner the user sees.
  - **Energy:** every two minutes while the camera screen is open, an `energy:` line
    (`EnergyLog`): battery %, change and rate per hour, charging, thermal state, Low Power
    Mode, and what's running (look, all lenses, stacked RAW, exposure warnings, histogram,
    zebras, GPS). Ask for a session's lines when the owner reports battery drain, and
    compare intervals with features switched off. GPS runs at ten-metre accuracy with a
    10 m distance and 5° heading filter (it was "best" at 3 m: the GPS at full power
    whenever the camera was open).
  - **The Diagnostics screen** shows the log in a `UITextView` (lazy layout, selectable,
    opens at the newest lines). A SwiftUI `Text` of 3000 lines took about a minute and
    blocked the screen. Copy and Share read straight from `Diag`, never from the view.
  - **Asking the owner for logs:** Preferences → General → Diagnostics → Share (AirDrop the
    .txt to the Mac and attach it), or Copy. Preferences → General → Version shows when the
    installed build was made.
- **Every device bug gets a test** where the simulator can reproduce it: a pure-logic
  rule (extract it, like `PhotoPlanner` / `ViewerSelection`), a Photos-library
  integration test, or a UI flow with seeded photos. The simulator has no camera, so
  AVFoundation capture itself stays device-only; test the decisions around it instead.

---

## 8. Device test plan (do this first)

**The library, editor and Preferences (the redesign), check these first.** ⚠️ = most likely
to be wrong.

1. **Capture.** ProRAW is the default and zoom works. Bayer RAW (Preferences → Camera)
   locks zoom at 1×. ⚠️ The first shots after launch show the camera's preview, then the
   developed look.
2. **Viewer.** The filmstrip follows paging. Keep tags the photo. Trash + Undo works.
   Export puts a 2880 px HEIF in Photos with the look. Zooming in sharpens from the RAW.
3. **Editor.** Each tool and sub-tab works; ✓ saves, and the viewer and grid refresh.
   Set as Default Grade, then new shots and the viewfinder use it. ⚠️ Film looks develop at
   a natural exposure from each photo's ISO/shutter/aperture (§4 "Brightness"): dim rooms
   stay dim, sun no brighter than Chromagraph. Shoot one scene as ProRAW and as Bayer: they
   should be equally bright (if not, tune `EditRecipe.bayerScale`). The Diagnostics log has
   every develop's numbers (`look …, develop +x EV (film, slider)`). Also try Preferences →
   Camera → Plain live view.
4. **Retention.** "N days left" shows on unkept shots. The Trash restores. Turning off
   Store Forever asks first.
5. **Import/archive.** Import RAWs from Photos. Archive a few to a zip, delete them, and
   Import Archive brings them back with their grades.
6. **Lock Screen.** The shot appears in the library with the default grade after opening
   the app.
7. **Preferences.** A double-tap on the viewfinder opens it; tap-to-focus is still instant.
8. ⚠️ **Grain (engine 7).** Phromagraph at Grain 1.25 next to Chromagraph at 1.25 on the
   same scene, in the viewer, zoomed in and in an export; then Grain 5 and Grain Size at
   both ends. Crisp, about a pixel across at 2880 px, neutral on greys; bigger is a little
   stronger. Older photos with grain open migrated (engine 6's default becomes Size 3.00 at
   ~0.8). The pre-migration backup stays next to each shot (no restore button any more).
9. **Camera, simplified (2026-11-24).** No mode picker; sideways swipes do nothing. Lens
   chips read 0.5 / 1× / 2 / 3 and the chosen one follows a pinch. A camera left in Print
   opens on Phromagraph; a Print photo still says Print in the viewer and editor. ⚠️ On a
   non-Pro iPhone (if one's at hand): the format pill reads "RAW", the panel and
   Preferences show "Bayer RAW" with the reason, no toast on each shot, zoom locked at 1×.
10. ⚠️ **Crop like Photos (2026-12-08).** Edit → Crop on a cropped photo: it opens out to the
   whole photo, dimmed, with the box where the crop was. Drag a corner and an edge in, let
   go: after a beat the box springs back to fill the screen with the photo zooming under
   it, the same piece of photo under the box throughout (is it smooth on the 12 Pro?).
   Drag an edge back out to uncrop. Drag inside to move the photo, pinch in and out (it
   rubber-bands at the photo's edge). Straighten: the photo turns about the box's centre,
   never an empty corner, a click at 0°. Try 16:9 and its portrait toggle, Rotate and Flip
   (they should turn/flip smoothly, no jump at the end), Reset, and Auto on a tilted
   horizon (⚠️ check it turns the right way). Leave Crop and save: the viewer shows the
   crop. In the viewer, zoom in past 1.2×, tap Crop: the photo becomes what was on screen.
   Watch the Diagnostics log for `canvas bitmap` timings when entering Crop.
11. ⚠️ **Exposure warnings (2026-12-09).** Point at a bright window: ▲ appears by EV; a dark
   corner: ▼. Hold EV: blown areas flash red, crushed blue; let go and it stops, and the EV
   dial doesn't open. Shoot the window: the thumbnail gets a red dot and the viewer says
   "N% clipped". In Diagnostics, each shot has `live exposure at the shutter` and `RAW
   exposure: …` lines: check `brightest` never exceeds `white`, and send a few to tune.
12. **White balance eyedropper (2026-12-09).** Under tungsten or LED, open WB, tap the
   eyedropper, tap a white wall or grey card: the picture turns neutral within a second
   (the log shows each `white balance pick pass`). Shoot: the RAW opens neutral in the
   editor. Switch lens: the pick carries over. Blown or very dark spots are refused.
13. ⚠️ **Stacked RAW (2026-12-09).** Preferences → Camera → Experimental → Stacked RAW, 8
   frames. At 1×, in a dim room, hold still and shoot: "Hold still: 8 frames", then the shot
   develops like any other and the viewer badge says RAW ×8. Compare with a plain Bayer RAW
   of the same scene zoomed in: less noise, no ghosts on anything that moved, same colour
   and brightness. Send Diagnostics: `brackets on …` (the limit), `stack frame N after …
   ms`, `stack merged frame …` (time, shift, weight) and `stack: wrote …`. Try 16 frames
   and handheld vs braced; zoom in or turn on flash: a single frame with a note.
   - **ProRAW to compare** (on by default under Stacked RAW): the toast says "Hold still: 8
     frames + ProRAW". In the viewer the stack is the newest photo ("RAW ×8") and one swipe
     back is its "PRORAW (COMPARE)"; the camera thumbnail opens the stack. Compare them
     zoomed in: noise, detail, ghosts, colour, brightness. Try it in Bayer mode and in
     ProRAW mode. If the press saves only a ProRAW with "…saved the ProRAW only", brackets
     don't run with ProRAW on: send the log. Send Diagnostics: `brackets on …` (the limit
     and RAW formats with ProRAW on output), `stack: … ProRAW on output …`, `stack compare:
     ProRAW queued …`, `stack compare: ProRAW captured N ms after the stack's first frame`
     and `saved ProRAW … to compare with stack …`.
   - ⚠️ **Protect highlights** (Auto by default): in a dark room with a bright window, at 1×,
     shoot with Auto, then with Off, then with 2 and 3. The toast says "Hold still: 16
     frames, −2 EV"; the viewer badge "RAW ×16 · −2 EV". The protected shots should be as
     bright as the Off one, with the window's detail (frames, sky, clouds) instead of
     white, and no extra noise in the room. Check a film look (Highlight Recovery starts at
     30/50/70) and Original. Send Diagnostics: `protect highlights: Auto → k stops (live
     view x% blown)`, `stack: protect highlights k stops: metered … → shot …`, both `RAW
     exposure: …` lines (stack frame 1 and merged stack) for Auto and Off, `stack: protect
     highlights −x EV; DNG baseline now …`, and the `RAW develop …` line (`DNG baseline`).
     If Auto picks too little or too much, the blown % tells us how to set
     `HighlightProtect.autoThresholds`.
14. ⚠️ **All lenses at once (2026-12-09).** Preferences → Camera → Experimental → All lenses
   at once. The lens picker shows ALL; the viewfinder is the 1× view; a pinch says why it
   doesn't zoom. Shoot: three shots appear (0.5, 1×, 2), the viewer says "0.5× of all" etc.,
   all from the same instant. Note whether they're RAW or HEIF (the badge) and their size.
   Send Diagnostics: `all lenses: …` lines at the reconfigure (constituent delivery, RAW
   formats) and per shot. Turn it off: the usual lenses come back on the last one used.
    The owner's first try on the 12 Pro gave one 1× ProRAW: with ProRAW on, constituent
    delivery wasn't enabled, and the shot quietly fell back. All-lenses mode now turns ProRAW
    off on the photo output when that's what blocks it (photos come back HEIF/JPEG), and says
    so with a toast and an `all lenses: constituent delivery is off …` line if it's still off.
    Constituent photos from lenses wider than the virtual device's zoom come back cropped to
    it: at the main camera's view the 0.5 photo was only the 1× frame. All lenses now runs at
    the widest view (`AllLenses.viewZoom` = 1, the ultra wide's frame): every lens shoots its
    whole frame, the viewfinder shows the 0.5 picture, and dashed outlines labelled 1× and 2
    mark where the narrower photos land (`AllLensesGuides`, `AllLenses.guides`). Exposure,
    focus and white balance then follow the ultra wide.
15. ⚠️ **Apple Tone switch + Amount (2026-12-10).** Under the looks on a RAW: turn Apple Tone
   on with Phromagraph on a face in shade under a bright sky: the photo looks like the
   viewfinder did (shade lifted, sky held); Amount runs from the photo with it off (0) to
   on (100), smoothly; off is the plain photo. Same on Original (there Amount is Apple's
   local tone mapping, which a Bayer RAW doesn't have: on a Bayer, Original's Apple Tone
   does nothing). Then on a Bayer RAW and a stack under Phromagraph: on changes the
   rendering and Amount blends it. Send the `Apple Tone on …` line and the develop line.
   The gain-map version below is superseded:
16. ⚠️ **Apple Tone strength (2026-12-09).** On a high-contrast RAW (a face in shade under a
   bright sky) with Phromagraph: Apple Tone 0, 50 and 100 under the looks strip. 0 is the
   plain photo; 50 and 100 lift the shade and hold the sky more and more, without changing
   the overall brightness or the film's colour and contrast. Compare 100 with a photo
   edited with the old switch (it says "Apple Tone · Classic" and looks as it did until the
   slider moves) and with the viewfinder. Watch for halos along hard edges (the map is
   smoothed ~2 px at 640 px). On Original the slider is Apple's own local tone mapping,
   starting at the camera's mark. Tone → RAW and Local Tone are gone. Send Diagnostics:
   `Apple Tone map …: built in … ms (…), p5 …, p95 … stops` (once per photo; a "no local
   tone mapping to borrow" line on a Bayer RAW is worth knowing) and the develop lines'
   `Apple Tone N (gain map)`.
17. ⚠️ **Stack shadows and Black Point (2026-12-10).** Shoot a protected stack (Auto or 2) with
   its compare ProRAW in a room with a window: the stack's shadows should now be about as
   open and as neutral as a plain Bayer's (no longer crushed and orange); its log line `RAW
   develop …` says `shadow bias x (camera y ÷ 2^k)`. Older stacks look as they did. Then Edit
   → Tone → Black Point on the ProRAW: around 50 should give the old stacks' deep, warm,
   saturated shadows; try it on a Bayer RAW and under Original too. Check nothing odd at 100
   (the develop log shows `Black Point N`).
18. ⚠️ **People and Foreground (2026-12-10).** On the ferry photo (two people against a
   bright sky), Edit → Tone → Light: People +1.0, then Foreground +0.5…+1.0, under
   Phromagraph and under Original. The people (jackets and hair too) should come up with a
   little more colour, faces a touch more, the sky untouched. The edge should follow hair and
   shoulders and fade softly into the surroundings (a deliberate 40% falloff); a visible
   bright ring around them against the sky is too much (lower `glowWeight`). Beards, caps and dark jacket shadows should stay
   near black (if they wash out, lower `taperFullStops`; if skin in shade barely lifts,
   raise it). Then crop, rotate, flip and straighten: the lift
   stays on the people. People −1 should darken without colour shifting. Export and compare
   with the editor. On a ProRAW the masks should come from Apple's own mattes: send
   Diagnostics' `people mask …: built in … ms (…), people from …, faces from …, sky from …
   (read …)` line (once per photo; it says ImageIO or DNG SubIFD, and whether the mattes were
   found at all), and check the lift sits exactly on the people on a turned (orientation 6)
   portrait shot and the develop line's `People …, Foreground … stops`.

1. **Launch & preview**
   - The camera permission prompt appears.
   - The preview is upright for the back camera, and upright and mirrored for the front.
   - The preview is smooth; check with peaking on.
2. **Focus mapping**
   - Tapping a subject focuses *there*. If the wrong spot focuses, check
     `devicePoint(fromViewPoint:)` against the renderer orientation.
   - Hold to lock AE/AF; the reticle stays.
3. **Photo capture, every combination**
   - Processing: Apple, Balanced, Natural, Zero. RAW: off, Bayer RAW, ProRAW. With and
     without the HEIF companion. 12 MP vs max. Flash.
   - ⚠️ AVFoundation throws ObjC exceptions (instant crash) on invalid
     `AVCapturePhotoSettings` combos. Check `makePhotoSettings` first if the shutter
     crashes.
   - ⚠️ Silent shutter: with the ringer ON, a photo, a burst and a Lock Screen shot make
     no click; turning Settings → Shutter sound on brings the click back.
   - In Photos, confirm: RAW+HEIF shows as one asset with RAW badge; Zero output looks
     natural and isn't rotated twice; EXIF orientation is right in portrait and landscape.
4. **Manual exposure**
   - ISO, shutter and EV dials, and the M-mode meter.
   - ⚠️ S mode assumes `exposureTargetOffset` keeps metering in custom exposure mode. If
     ISO doesn't float, rethink `shutterPriorityStep`.
   - Kelvin WB and manual focus (peaking appears in MF).
5. **Lenses:** every focal-length chip; the 2× crop ramps smoothly; the blur transition
   between lenses; the app reopens on the last lens.
6. **Burst:** holding gives a counter; no crash with RAW selected (burst should skip RAW);
   all burst shots appear in Photos.
8. **Assists:** histogram responds; zebras on blown highlights; level; frame lines rotate
   with landscape.
9. **GPS:** test in airplane mode outdoors. The icon turns green, and the photo shows its
   location in the Info sheet and in Photos.
10. **Roll / viewer**
    - Shoot, then tap the thumbnail immediately: the placeholder resolves to the new shot.
    - Paging, swipe down, share (original file), favorite, delete (lands on the neighbour),
      Info sheet with map.
    - Deletes (§4 "Deletes"): delete the newest shot in the app, then in Photos, and check
      the camera thumbnail each time; delete everything; delete in Photos while the viewer,
      the grid in Select mode, the Info sheet or the editor is open; tap Don't Allow.
11. **Editor**
    - Each tool. Swipe gestures feel right. Color mixer: try Blue Luminance with Noir.
    - Save → shows Edited in Photos → reopen restores sliders → Revert works.
    - Save as New Photo; copy/paste between photos.
    - Apple Tone (under the looks strip) on a RAW photo, on a film look and on Original.
12. **Capture Looks:** pick one, shoot. The photo is edited in Photos; the editor shows the
    Look selected and lets you remove it.
    - The set menu (stack button, left of the LOOK strip) switches the strip between
      Essentials, Film Stocks, Movie, Grades and All. The editor's Looks tool has the same
      menu.
    - Each Film Stocks and Movie look reads as a film or movie grade in the viewfinder, on
      skin, and in daylight and night scenes, with no faded blacks or global tint. Compare
      against Grades, PR #35's pass. The LOOK strip's thumbnails are easy to tell apart.
    - The Saturation slider on a new edit makes rich colours deeper, not brighter. An
      older edit's slider behaves as before.
      - Night 800 at night: red glow around lights, cyan shadows. It was designed only on
        daylight and sun-flare images.
      - Skin under Portrait 400, Evergreen and Blockbuster (the twists were designed on
        film scans and two iPhone photos).
      - Viewfinder smoothness on switching looks: the twisted negative cubes take ~35 ms
        to build (prewarmed).
    - A photo made with a retired look (e.g. Cine, Warm 400) still looks the same and the
      editor still names its look. A camera left on a retired look opens on its
      successor: Chrome → Slide, Skin → Portrait 400, Cool Air → Evergreen,
      Cine → Blockbuster, Mono 400 / Silver → Noir. The rest open on Original.
13. **Shortcuts / Action button:** "Take a Photo" in the Shortcuts app
    opens the camera (closing the library if it's open).
14. **iOS 18 Control + Lock Screen camera**
    - Add the control to Control Center and the Lock Screen.
    - Locked: the extension opens without unlock and captures.
    - ⚠️ Whether the extension can write to Photos directly. If not, shots should appear
      after opening the app (`LockedCaptureImporter`).
    - "Full app" hands off after Face ID.
15. **Film looks (Phromagraph)**
    - Pick it under LOOK: it switches instantly with no session blur, and the viewfinder
      shows the look live with moving grain at full frame rate.
    - Shoot: the DNG is kept. ⚠️ The saved photo should be about as bright as Chromagraph
      on the same scene, and close to the viewfinder. If every shot is off by the same
      amount, change `EditRecipe.filmRAWExposure`. If the viewfinder alone is off, the
      un-render (engine 2) is the place to look.
    - ⚠️ Viewfinder vs saved photo per scene (`ViewfinderMatch`): night street, dim room,
      overcast, full sun. Then with manual ISO, manual shutter and EV ±1: the preview
      should get brighter/darker exactly like the photo. The Diagnostics log shows each
      `viewfinder match ±x EV (scene EV100 …)` step. If night still frames darker than it
      saves (or sun brighter), steepen the 0.122 slope; if every scene is off the same way,
      move the 0.03 offset.
    - Open a Print photo from before 2026-11-14 in the editor: it opens ~2 stops brighter
      with Save enabled; Save keeps it.
    - ⚠️ Preferences → Camera → Plain live view: the viewfinder should track the saved
      photo more closely, especially in contrasty and dim scenes. The Diagnostics log says
      whether the phone supports it.
    - Look for red-orange halation around lamps and sunlit edges, and fine grain. Check
      there is no banding in skies or shadow gradients.
    - Indoors at night, the shot shouldn't look noisy. Fine grain should be visible
      only when you zoom in.
    - Switch the look back to Original: sharpening returns, and Apple Tone drives Apple's own
      local tone mapping (starting at the camera's amount).
16. **Robustness:**
    - Background/foreground while a shot develops; incoming call; low storage.
    - Deny each permission (camera, photos, location) and confirm graceful messages.

---

## 9. Backlog / ideas (not started)

- Live Photos capture.
- Home-screen widget showing the latest shot.
- A "safe mode" that disables RAW/extras if the session fails to start.
- Editor: selective/brush adjustments, healing, curves UI, LUT import.
- Deferred photo processing (iOS 17 `isAutoDeferredPhotoDeliveryEnabled`) for even faster
  shot-to-shot.
- App Store submission workflow (unlisted distribution). Apps installed from the App Store
  keep working even if the developer membership lapses.
- Localization; accessibility pass (VoiceOver labels on all controls); iPad layout.
- Print look:
  - Multi-frame highlight-retention capture (bracket and merge, ~2 stops) so halation and
    the shoulder see real highlights.
  - A contrast pivot.
  - An "optical" (white bloom) halation mode.
  - Grain amplitude that varies with density.
  - Fitting against real reference pairs (see §4).

---

## 10. Tips for agents (learned the hard way)

The film-look specifics are in `docs/film-looks.md` §8. Repo-wide:

- **Other sessions merge to `main` constantly.** Always branch from a freshly fetched
  `origin/main`. Merge `main` into any PR that lives longer than an hour before trusting
  its CI.
- **A PR with merge conflicts gets no CI at all** (no `pull_request` run). If Build never
  starts, check `mergeable_state`; "dirty" means merge main in.
- **The cloud container has no iOS toolchain.**
  - `swiftc` for Linux (see `docs/film-looks.md` §8) compiles the Foundation-only files
    (`FilmModel.swift`, `FilmStock+Stocks.swift`) for parity.
  - Anything that imports UIKit, AVFoundation or Core Image can only be checked with
    `swiftc -parse`.
  - CI is the first real compile, so say "parses" or "compiles in CI", never "works".
- **GitHub:** `gh api` REST works and GraphQL is blocked, so `gh pr create` and
  `gh pr merge` may fail. Use REST: `pulls` POST to open, `pulls/N/merge` PUT with
  `merge_method=merge` and `sha`.
- **Clones are shallow and single-branch.** Fetch other branches by name. Push new branches
  with `-u` so the stop hook sees a remote branch.
- **Watch CI in the background** by head SHA (`actions/runs?head_sha=…`, workflow "Build").
  Mac runs take 20–30 min plus queueing, so batch your pushes.
- **Generated files** (`FilmStock+Stocks.swift`): on a merge conflict, regenerate with
  `export-swift`; never hand-merge them.
- **Show, don't tell.** For anything visual, send the owner a before/after sheet
  (SendUserFile). They react to pictures.
- **The scratchpad is not durable.** Tools you'll want again belong in `scripts/`; notes
  belong here or in `docs/`.
