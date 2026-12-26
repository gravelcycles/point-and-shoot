# Snapseed 4.2.6 vs Point & Shoot: Complete Feature & Filter Audit

Directly inspected on **Snapseed v4.2.6.1046503647** (`Dec 16, 2026`, Android 15 `arm64-v8a` emulator) and compared against **Point & Shoot** (`main` @ `4d23a75`).

---

## 1. Did we miss any film filters in Snapseed 4.2.6?

**No — we captured all 31 film filters inside Snapseed's `Grainy Film` tool**, and confirmed that **Snapseed Camera** uses the exact same 11 new film emulsions (`KP1`–`TC1`). Where the "20+ film filters" impression comes from is that Snapseed splits its stylized presets across **multiple separate tools**:

| Snapseed Tool | Presets (exact count verified in UI) | Captured in `snapseed-dataset/`? |
|---|---|---|
| **Grainy Film `[NEW]`** — New Emulsions | **11**: `KP1` (Portra 400), `KP2` (Portra 160), `KG1` (Gold 200), `KE1` (E200), `FS1` (Superia 200), `FS2` (Superia 800), `FP1` (Pro 400H), `AG1` (Agfa Optima 200), `AS1` (Agfa Scala 200 B&W), `PD1` (Polaroid 600), `TC1` (Technicolor) | **Yes — all 11** across all 20 RAWs (`default`) + 8 RAWs (`Grain=0`) + `Style Strength=100` |
| **Grainy Film `[NEW]`** — Classic Film | **20**: `Y01–Y02`, `A01–A04`, `B01–B04`, `L01–L05`, `X01–X05` (plus `Original` for pure grain) | **Yes — all 20** across 4 RAWs (`default`) + 2 RAWs (`Grain=0`) |
| **Looks tab** — Film combos | **5**: `LKP1`, `LFP1`, `LFS1`, `LPD1`, `LAS1` | Verified in Edit Stack to be `Auto + Grainy Film (KP1/FP1/FS1/PD1/AS1)` |
| **Looks tab** — Classic & Community | **13**: `Pop`, `Accentuate`, `Morning`, `Fine Art`, `Push`, `Structure`, `Silhouette` (+ 6 glow/ML looks: `Golden Glow`, `Vintage Glow`, `Venice ‘76`, `Cinematic Film`, `Portrait`, `Faded Glow`) | **7 clean Looks exported** across 4 RAWs (6 glow/ML looks rendered black under headless emulator GPU) |
| **Noir** (B&W film noir) | **14**: `S01–S04`, `C01–C03`, `F01–F04`, `H01–H03` | Cataloged (not yet batch-exported) |
| **Vintage** | **12**: `Style 1`–`Style 12` | Cataloged (not yet batch-exported) |
| **Retrolux** (light leaks / scratches) | **13**: `Style 1`–`Style 13` + `Shuffle` | Cataloged (not yet batch-exported) |
| **Black & White** | **6**: `Neutral`, `Contrast`, `Bright`, `Dark`, `Film`, `Darken Sky` + Color Filters | Cataloged (not yet batch-exported) |
| **Drama** | **6**: `Drama 1–2`, `Bright 1–2`, `Dark 1–2` | Cataloged (not yet batch-exported) |
| **Glamour Glow** | **5**: `Style 1`–`Style 5` | Cataloged (not yet batch-exported) |
| **Grunge** | **5** textures (`Texture 1`–`5`) + `Style` slider + `Shuffle` | Cataloged (not yet batch-exported) |
| **HDR Scape** | **4**: `Nature`, `People`, `Fine`, `Strong` | Cataloged (not yet batch-exported) |
| **Snapseed Camera** | Same **11** new film emulsions (`KP1`–`TC1`) + `Your Looks` + `Recent Edits` | Same engine as `Grainy Film` |

**Total stylized presets across Snapseed:** **31** in `Grainy Film` (all 31 exported), **18** in `Looks`, plus **65** across the 8 legacy/specialty style tools (`Noir`, `Vintage`, `Retrolux`, `B&W`, `Drama`, `Glamour Glow`, `Grunge`, `HDR Scape`).

---

## 2. Complete Snapseed 4.2.6 Feature Matrix vs Point & Shoot

Status key:
- **Have** — Point & Shoot has a native equivalent (often stronger/RAW-native).
- **Partial** — Point & Shoot covers part of the capability, with clear gaps noted.
- **Missing** — Not currently in Point & Shoot.

### A. Capture & Camera

| Snapseed 4.2.6 Feature | Status in Point & Shoot | Details / Comparison |
|---|---|---|
| In-app Camera with live Film Look preview | **Have** (stronger) | Point & Shoot shoots native ProRAW & Bayer RAW with live Metal viewfinder prediction (`ViewfinderMatch`), P/S/M modes, focus peaking, zebras, histogram, horizon level, frame lines, GPS+compass EXIF, Lock Screen & Control Center capture, All-Lenses capture. |
| PRO camera controls (ISO, Shutter, Focus) | **Have** (stronger) | Point & Shoot adds EV compensation, Kelvin WB + WB eyedropper, exposure warnings, and physical lens switching (`0.5×–5×`) with close-focus telephoto assist. |
| Shoot with custom saved Look / Recent Edit stack | **Have** | Point & Shoot supports `Set as Default Grade` (applies any look + full slider recipe to new shots). Snapseed's picker lets you pick from multiple saved Looks / Recent Edits right in the camera. |

### B. Tone, Color & RAW Development

| Snapseed 4.2.6 Tool / Feature | Status in Point & Shoot | Details / Comparison |
|---|---|---|
| **Develop** (RAW: Exposure, Highlights, Shadows, Contrast, Structure, Temp, Tint, WB presets + eyedropper) | **Have** (stronger) | Full `CIRAWFilter` non-destructive RAW pipeline with Exposure ±6 EV, Black Point (`shadowBias`), Highlight Recovery (3-stop headroom), Noise Reduction, Apple Tone mix, WB Temp/Tint. |
| **Tune Image** (Brightness, Contrast, Saturation, Ambiance, Highlights, Shadows, Warmth) | **Have** | Covered by Tone (Exposure, Contrast + Pivot, Highlights, Shadows, Whites, Blacks) and Color (Saturation, Vibrance, Warmth, Tint). |
| **Details** (Structure, Sharpening) | **Have** | `Texture → Detail`: Structure (`−100..+100`) and Sharpening (`0..100`). |
| **Dehaze `[NEW]`** | **Have** | `EditPipeline` / `ExtraGrades.dehaze` (`−100..+100`). |
| **Tonal Contrast** (High/Mid/Low Tones, Protect Shadows/Highlights) | **Partial** | Point & Shoot has Structure + Parametric Tone Curve + Highlights/Shadows, but not separate 3-band local-contrast sliders (High/Mid/Low Tones). |
| **Curves** (RGB, R, G, B, Luminance + presets) | **Have** | Point & Shoot has both interactive RGB/R/G/B point curves (`ToneCurveView`) and 4-band parametric curves. (Missing: dedicated Luminance-only curve & built-in curve presets.) |
| **White Balance** (Temp, Tint, Color Picker / Auto) | **Have** | Temperature & Tint sliders in Editor + live WB Eyedropper in Camera. (Missing: tap-to-pick neutral WB eyedropper inside the Editor.) |
| **Color `[NEW]`** (HSL per color band + custom `+ Add` color picker) | **Have** | 8-band HSL Color Mixer (`Red..Magenta` Hue/Sat/Lum) with eyedropper band selection. (Missing: arbitrary user-added custom hue bands.) |
| **Color Grade `[NEW]`** (3-way Shadows/Midtones/Highlights color wheels + Luminance + Color Picker) | **Have** | Shadows / Midtones / Highlights Hue + Amount in Color Grading. (Missing: per-zone Luminance slider & visual 2D color wheel UI.) |
| **Black & White** (presets + physical Color Filters R/O/Y/G/B) | **Partial** | `Mono` + `Noir` + `Scala 200` + pre-mono Color Mixer (works as darkroom color filters!), but no 1-tap Red/Orange/Yellow/Green/Blue B&W filter presets. |

### C. Film Emulation, Grain & Optical Effects

| Snapseed 4.2.6 Tool / Feature | Status in Point & Shoot | Details / Comparison |
|---|---|---|
| **Grainy Film `[NEW]`** (11 new film stocks + 20 classic styles) | **Have** (added in this branch!) | Point & Shoot now has its own Film Stocks, Golden 200, Movie, Grades, **plus the 11 fitted Snapseed Emulsions (`KP1`–`TC1`)** in `LookSet.snapseed`. |
| **Grain Controls** (`Grain`, `Grain Size`, `Grain Texture`, `Grain Blur`) | **Have** (upgraded in this branch!) | Upgraded `FilmPipeline` / `FilmGrain` from 2 controls (`Grain`, `Grain Size` + `Pixel Size Grain`) to all 4: `Grain`, `Grain Size`, **`Grain Texture`** (multi-scale organic clumping), and **`Grain Blur`** (pre-grain optical film MTF softening), plus `Grain Colour`. |
| **Halation `[NEW]`** (Strength, Size, Saturation, Threshold) | **Have** | Native scene-linear film Halation (`Halation`, `Halation Size`, `Halation Colour` in Film tool). (Missing: standalone Halation on non-film `Original` photos.) |
| **Bloom `[NEW]`** (optical highlight diffusion / glow) | **Missing** | Point & Shoot has red/warm Halation on film looks (`halationColor = +1` approximates warm bloom), but no standalone **Bloom** / **Glamour Glow** soft optical diffusion tool. |
| **Chromatic Aberration `[NEW]`** (Strength, Shift/Fringe) | **Missing** | No lens chromatic aberration simulation or correction tool. |
| **Vignette** (Outer/Inner brightness, movable center & radius) | **Partial** | Point & Shoot has a centered Vignette slider (`−100..+100`), but not an off-center draggable vignette or separate Inner Brightness control. |
| **Vintage / Retrolux / Noir / Drama / Grunge / HDR Scape / Glamour Glow** | **Missing** | Legacy creative filter packs (scratches, light leaks, grunge textures, strong HDR tone mapping, soft glamour glow). Intentionally omitted from Point & Shoot's film-first philosophy unless selectively desired. |

### D. Masking, Retouching & Blur

| Snapseed 4.2.6 Tool / Feature | Status in Point & Shoot | Details / Comparison |
|---|---|---|
| **Smart Masking & Layers** (per-tool Mask + Layers on almost every tool: Sky, Subject, People, Brush, Radial, Linear, Erase) | **Have** | Full multi-mask engine (`MaskEngine`): Tap/Box/Lasso (`SAM 2.1 Tiny`), Depth (`Depth Anything V2 Small`), Sky, Subject, People, Foreground, Background, Radial, Linear, Edge-Aware Brush, with per-mask Light/Curve/Color/Detail. Snapseed's architectural edge: *any* tool (Grainy Film, Halation, Lens Blur, etc.) can have its own mask; in Point & Shoot masks apply a dedicated Light/Curve/Color/Detail stack. |
| **Selective** (U-Point control points: tap object, pinch radius, adjust Brightness/Contrast/Sat/Structure) | **Partial** | Point & Shoot's `Mask → Select (Tap / All Similar)` with geodesic edge+depth region growing is more accurate at edges, though U-Point single-gesture pinch-radius points are faster for quick local pops. |
| **Brush** (Dodge & Burn, Exposure, Temp, Saturation painted directly) | **Have** | `Mask → Brush` (with Edge-Aware mode) supports Exposure, Highlights, Shadows, Black Point, Curve, Warmth, Tint, Saturation, Contrast, Structure, Dehaze. |
| **Healing** (spot/object removal) | **Missing** | No blemish/object healing or inpainting tool. |
| **Portrait `[NEW]`** (Face Spotlight, Skin Smoothing, Eye Clarity) | **Partial** | Point & Shoot has automatic `People` exposure (lifts faces +25% more than clothes), but no Skin Smoothing or Eye Clarity sliders. |
| **Head Pose** (3D face tilt, pupil size, smile, focal length) | **Missing** | No 3D facial geometry adjustment tool. |
| **Lens Blur `[NEW]`** (Depth Lens Blur with depth bokeh, circular/linear focus, bokeh shape) | **Missing** | Point & Shoot already computes/reads depth maps (`Depth Anything V2` + ProRAW depth mattes!) for Depth Masking, so **Depth Lens Blur** is a very natural future addition using existing infrastructure! |
| **Motion Blur `[NEW]`** (All, Background, Subject, Subject Subregion motion trails) | **Missing** | No directional/subject-aware motion blur tool. |

### E. Geometry, Compositing & Typography

| Snapseed 4.2.6 Tool / Feature | Status in Point & Shoot | Details / Comparison |
|---|---|---|
| **Crop `[NEW]`** (aspect ratios, rotate, flip, straighten) | **Have** (stronger) | Photos-style spring crop box with Freeform, Original, 1:1, 16:9, 10:8, 7:5, 4:3, 5:3, 3:2, 2.39, straighten dial + Auto horizon, rotate, flip, zoom-to-crop in viewer. |
| **Perspective** (Tilt vertical/horizontal, Rotate, Free 4-corner warp with smart fill) | **Missing** | No keystone/perspective tilt correction or 4-corner transform. |
| **Expand** (Smart fill / White / Black border canvas expansion) | **Missing** | No outpainting/border expansion tool. |
| **Double Exposure** (blend two photos with Default/Lighten/Darken/Add/Subtract/Overlay) | **Missing** | No multi-image blending/compositing tool. |
| **Frames** (film borders, instant borders, white/black frames) | **Missing** | No export border/frame generator (often requested for film-look sharing!). |
| **Text** (stylized typography overlays) | **Missing** | No text overlay tool. |
| **Create Layout** (multi-photo collage / grid layouts in Gallery) | **Missing** | No collage/diptych/contact-sheet export layout tool in Gallery. |

### F. Workflow, Presets, LUTs & Library

| Snapseed 4.2.6 Feature | Status in Point & Shoot | Details / Comparison |
|---|---|---|
| **Reversible Edit Stack** (inspect/re-edit/reorder/delete individual stack steps + Undo/Redo) | **Partial** | Point & Shoot is 100% non-destructive with Undo/Redo and multi-version branching (`EditVersion` + Compare/Swipe), using a fixed unified pipeline rather than an arbitrary ordered stack of repeated tools. |
| **Batch Editing** (Select multiple photos → Apply edits/looks → Batch Export) | **Have** (stronger) | Multi-select in Grid with Apply Look, Copy/Paste Grade, Batch Export (Photos/JPEG/Photos Album/Share), plus **Albums & Tries** (non-destructively test a look/grade across an entire album and Compare side-by-side). |
| **Custom Presets (`My Looks`)** | **Partial** | Point & Shoot has Copy/Paste Grade, Default Grade, Versions, and Album Tries, but not a named reusable **My Looks** preset library you can save and recall across sessions. |
| **Custom 3D LUT Import (`.cube`)** | **Missing** | Snapseed 4.2 lets users import custom 3D LUTs (`IMPORTED` tab). Point & Shoot already renders everything through `CIColorCube`, so `.cube` LUT import would be clean to add. |
| **QR Look Sharing (`Create QR Look` / `Scan QR Look`) & `#SnapseedLook` Discovery** | **Missing** | No QR code recipe sharing or community look feed. |
| **Export Format & Quality** (`JPG 100/95/80%`, `PNG`, resize limits, EXIF keep/strip) | **Partial** | Point & Shoot exports HEIF/JPEG to Photos, Photos Albums, or Share, and archives full RAW `.dng` files (with visible Files.app folders), but lacks PNG export, explicit JPEG quality/max-dimension controls, and an EXIF-strip toggle. |

---

## 3. Highest-Leverage Missing Features Worth Considering for Point & Shoot

If prioritizing features that fit Point & Shoot's *"fast, honest RAW camera + dead-simple film editor"* north star:
1. **Saved Custom Presets ("My Looks") + `.cube` 3D LUT import** — reuses `EditRecipe` + `CIColorCube` with minimal UI.
2. **Depth Lens Blur** — reuses Point & Shoot's existing ProRAW depth mattes & `Depth Anything V2` masks.
3. **Standalone Bloom / Optical Glow** — complements Halation (especially for night lights and portraits).
4. **Perspective / Keystone Tilt Correction** — high-utility architectural geometry fix alongside Crop/Straighten.
5. **White Balance Eyedropper in Editor** — already built in the Camera; bringing it into `Color → Balance` is tiny and hugely practical.
6. **Simple Film Frames / Export Borders** + **Export Sizing / Quality / EXIF Strip** — clean export polish for sharing film-look photos.
7. **Healing / Spot Removal** — standard retouching gap for dust spots and distractions.
