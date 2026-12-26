# Engineering Spec: Top Missing Snapseed Features for Point & Shoot

Follow-up engineering spec to [`docs/snapseed-feature-comparison.md`](snapseed-feature-comparison.md), detailing how to implement the highest-leverage missing Snapseed 4.2.6 capabilities cleanly within Point & Shoot's native RAW + Metal/Core Image architecture (`EditRecipe`, `EditPipeline`, `ColorLUT`, `MaskEngine`, `ShotStore`).

---

## 1. Saved Custom Presets ("My Looks") + `.cube` 3D LUT Import

### Goal
Let photographers save any edited grade (sliders, curve, mixer, film or LUT look, grain, tinting — excluding crop/masks/RAW-specific develop exposure) as a named reusable preset in a **"My Looks"** set, and import industry-standard `.cube` 3D LUT files from the Files app into the same `ColorLUT` second film model built for Snapseed.

### Architecture & Data Model
- **Storage:** `Application Support/Presets/presets.json` (tolerant decoding via `TolerantJSON`), plus imported binary LUTs in `Application Support/Presets/luts/<uuid>.bin` using the exact `"PSLT"` format in `PointAndShoot/Editor/ColorLUT.swift`.
- **Type:**
  ```swift
  struct UserPreset: Codable, Identifiable, Equatable {
      var id: UUID
      var name: String
      var createdAt: Date
      /// Normalized grade (`recipe.asDefaultGrade`, geometry + masks stripped).
      var recipe: EditRecipe
      /// Optional imported `.cube` LUT id registered in `ColorLUTLibrary`.
      var customLUTID: String?
  }
  ```
- **`.cube` Parser (`CubeLUTParser.swift`):**
  - Pure Foundation parser supporting standard Adobe/Iridas `LUT_3D_SIZE N` (`N ∈ [2, 65]`), `DOMAIN_MIN`/`DOMAIN_MAX`, comments (`#`), and `TITLE`.
  - Downsamples >33³ LUTs to 17³ or 33³ `UInt8` RGB on import, registers in `ColorLUTLibrary.register(...)`, and creates a `UserPreset` pointing to `ColorLUTRecipe(id: "user_<uuid>", strength: 100)`.
- **UI (2-Second Rule):**
  - Add `.myLooks` ("My Looks") case to `LookSet` (hidden when empty, or shown with a single `+ Save Current` card in the Editor's Looks strip).
  - In `EditorView` Looks strip overflow / `…` menu: **"Save as Preset…"**, **"Import .cube LUT…"** (`fileImporter` for `.cube` UTType).
  - Long-press any My Looks card to Rename or Delete.
- **Back-compat & Tests:**
  - Saved photos using a custom `.cube` LUT pin a compact compressed copy of the LUT (or keep the LUT file referenced until no shot uses it, mirroring `ShotStore` ref-counting).
  - Unit tests: `.cube` parser edge cases (comments, `DOMAIN_MIN/MAX`, 17³/33³, malformed lines), `UserPresetStore` tolerant decode, `ColorLUTPipeline` render round-trip.
- **Effort:** **Small (~1–2 days)** — `ColorLUTLibrary` and `ColorLUTPipeline` are already built.

---

## 2. Depth-Aware Lens Blur

### Goal
Natural optical background/foreground defocus with adjustable focal plane, aperture/blur radius, bokeh shape, and specular highlight bloom — leveraging depth maps Point & Shoot already reads and computes.

### Architecture & Pipeline
- **Depth Source (zero new ML models needed):**
  1. ProRAW / HEIF embedded disparity/depth matte (`DNGReader` / `CGImageSourceCopyAuxiliaryDataInfoAtIndex` with `kCGImageAuxiliaryDataTypeDisparity` or `Depth`).
  2. Fallback on Bayer RAW / photos without auxiliary depth: existing `Depth Anything V2 Small` (`MaskEngine` depth map, already cached per shot!).
- **`EditRecipe` additions (optional, `nil` = off):**
  ```swift
  struct LensBlurRecipe: Codable, Equatable {
      var amount: Double = 0          // 0…100 (blur radius)
      var focusDepth: Double = 0.5    // 0 (near) … 1 (far), tap-to-focus on image
      var focusRange: Double = 0.25   // depth-of-field band width
      var highlightBloom: Double = 20 // bokeh specular boost
  }
  var lensBlur: LensBlurRecipe?
  ```
- **Render (`EditPipeline.swift`):**
  - Runs **after** geometry (`orient` + `crop`) and **before** `FilmPipeline` / `ColorLUTPipeline` + grain (so grain sits naturally on top of blurred bokeh, never blurred away!).
  - Uses Apple's `CIDepthBlurEffect` when native disparity matte is available, or a custom Metal / Core Image depth-binned bokeh kernel (`CIMaskedVariableBlur` with soft depth-distance weight `smoothstep(focusRange, focusRange + transition, |d - focusDepth|)` + highlight-weighted circular disc blur for speculars) when using `Depth Anything V2`.
- **UI:**
  - New sub-tab **`Lens Blur`** inside `Texture` tool (`Detail | Grain | Lens Blur`): tap photo to set focal plane (shows brief translucent depth-focus band preview), plus `Blur`, `Focus Range`, and `Bokeh Glow` sliders.
- **Tests:** `LensBlurTests` checking `amount == 0` is bit-identical, focal plane at near vs far blurs opposite half of a synthetic depth ramp, and tolerant JSON round-trip.
- **Effort:** **Medium (~2–3 days)**.

---

## 3. Standalone Optical Bloom / Glow

### Goal
Soft neutral/warm optical highlight diffusion (Pro-Mist / Snapseed `Bloom` & `Glamour Glow`) that works on **both** `Original` and `ColorLUT` / `Film` photos, separate from red-layer film halation.

### Architecture & Pipeline
- **`EditRecipe` additions (optional, `nil` = off):**
  - `var bloom: Double?` (`0…100`, intensity)
  - `var bloomSize: Double?` (`25…200`, radius multiplier, `nil = 100`)
  - `var bloomThreshold: Double?` (`0…100`, highlight knee, `nil = 65`)
- **Render (`EditPipeline.swift`):**
  - Runs in **linear working light** right before `ColorLUTPipeline` / tone curve (or after film print cube in linear space) so specular highlights glow naturally without washing out blacks:
    1. Extract linear highlight excess `max(rgb - threshold, 0)` with soft knee.
    2. Downsample 4×, apply 2-octave Gaussian pyramid (`σ = 4·size·unit` and `14·size·unit`, matching `FilmPipeline.addHalation`'s fast quarter-res pass!).
    3. Energy-conserving screen/add blend back onto the image (`(img + a·glow) / (1 + 0.35·a)` so flat bright areas don't clip white).
  - Bonus: unlocks faithful recreation of Snapseed's 6 glow Looks (`Golden Glow`, `Vintage Glow`, `Faded Glow`, `Venice '76`, `Cinematic Film`, `Portrait`)!
- **UI:**
  - Lives inside `Texture → Detail` (or `Texture → Glow` sub-tab alongside `Detail` and `Grain`): `Bloom` upfront, `Bloom Size` & `Threshold` behind `More` progressive disclosure.
- **Effort:** **Small (~1 day)** — reuses `FilmPipeline.addHalation`'s exact quarter-res pyramid pattern.

---

## 4. Perspective / Keystone Tilt Correction

### Goal
Fix leaning buildings and skewed horizons with Vertical Tilt, Horizontal Tilt, and automatic edge-safe crop (no black corners).

### Architecture & Pipeline
- **`EditRecipe` additions (optional, `nil` = 0, part of `EditRecipe.Geometry`):**
  - `var tiltVertical: Double?` (`-45…+45`)
  - `var tiltHorizontal: Double?` (`-45…+45`)
- **Render (`EditPipeline.orient`):**
  - Compute the 4 projected corners of a unit rectangle under a 3D perspective tilt matrix `(tiltV, tiltH)`, apply `CIPerspectiveTransform`, then compute the largest inscribed axis-aligned rectangle (closed-form intersection of the 4 transformed edges, just like `straighten`'s auto-scale!) so the photo auto-zooms cleanly with zero empty corners.
- **UI:**
  - Two sliders (`Vertical`, `Horizontal`) inside `Crop` tool alongside `Straighten` dial, with a live alignment grid overlay during drag and `Reset Crop` resetting tilt back to `0`.
- **Tests:** `CropGeometryTests` additions verifying `tilt == 0` is identity, inscribed-rect math never exposes transparent corners across ±45° tilts, and `isGeometryIdentity` tracks tilt.
- **Effort:** **Small–Medium (~1–2 days)**.

---

## 5. Editor White Balance Eyedropper

### Goal
Bring the Camera's existing `WhiteBalancePick` neutral-sampling eyedropper into the Editor (`Color → Balance`), so users can tap any neutral grey/white surface to correct color casts on RAWs and JPEGs.

### Architecture & UI
- **Reuse:** `WhiteBalancePick` already computes `(warmth, tint)` shifts from a sampled pixel patch and rejects clipped/black pixels (`WhiteBalancePickTests`).
- **Editor Wiring (`EditorView.swift`):**
  - Add a compact eyedropper button next to `Temperature` / `Tint` in `Color → Balance`.
  - When armed, tapping the photo canvas samples a 9×9 patch from the **ungraded post-orient/crop bitmap** (before current `warmth`/`tint` or using delta from current display RGB), converts the neutral correction to `(warmth, tint)` slider units, pushes one Undo step, and disarms.
- **Effort:** **Very Small (~0.5 day)**.

---

## 6. Export Borders/Frames & Export Controls (Size, Quality, PNG, EXIF Strip)

### Goal
Clean film-print presentation borders (white/black gallery frames & subtle instant-film margins) plus explicit export control when sharing or saving outside Photos.

### Architecture & UI
- **Export Options Sheet (shown on Share / Export as File, remembered in `CameraSettings`):**
  - **Format:** `HEIF` (default) / `JPEG` / `PNG`
  - **Quality:** `100%` / `95%` / `85%` (for HEIF/JPEG)
  - **Max Dimension:** `Original` / `4096 px` / `2048 px`
  - **Metadata:** `Keep Location & EXIF` / `Strip Location` / `Strip All Metadata`
  - **Border:** `None` / `Thin White` / `Gallery Matte` / `Instant 4:5` / `Black` (pure Core Graphics canvas pad applied at export time — never mutates the non-destructive `EditRecipe`!).
- **Effort:** **Small (~1 day)**.

---

## 7. Healing / Spot Removal

### Goal
Remove sensor dust spots, blemishes, and small background distractions non-destructively.

### Architecture & Pipeline
- **`EditRecipe` additions (`var healStrokes: [HealStroke]?`):**
  - Each stroke stores normalized image-space path points + brush radius (`0.005…0.08` of long side) + optional manual source offset `(dx, dy)` (auto-picked by minimum boundary-gradient patch search if `nil`).
- **Render (`HealEngine.swift`):**
  - Runs once on the oriented source image (cached by `shot.id + strokes.hash`) before tone/film grading.
  - **Phase 1 (zero ML download, instant, 0 MB app size):** Poisson / Laplacian-blended patch cloning (`vImage` / Metal seamless clone from the lowest-gradient nearby annulus patch) — great for dust spots, sensor specks, poles, and small blemishes in skies/skin.
  - **Phase 2 (optional ML upgrade):** On-device `LaMa` Core ML inpainting model downloaded via the existing pinned-SHA256 `MLModelID` system for larger object removal.
- **UI:**
  - Compact `Heal` button inside `Mask` (or `Texture`), tap/paint spot with live loupe, undo per stroke, clear all.
- **Effort:** **Medium–Large (~3–4 days for Phase 1; +2 days for optional LaMa Core ML)**.

---

## Recommended Implementation Order

| Priority | Feature | Effort | Reuses Existing Infra |
|---|---|---|---|
| **P0** | **1. Saved Custom Presets ("My Looks") + `.cube` LUT Import** | 1–2 days | `ColorLUTLibrary`, `ColorLUTPipeline`, `TolerantJSON` |
| **P0** | **5. Editor White Balance Eyedropper** | 0.5 day | `WhiteBalancePick` |
| **P1** | **3. Standalone Optical Bloom / Glow** | 1 day | `FilmPipeline.addHalation` pyramid |
| **P1** | **4. Perspective / Keystone Tilt Correction** | 1–2 days | `EditPipeline.orient`, `CropGeometry` |
| **P1** | **2. Depth-Aware Lens Blur** | 2–3 days | ProRAW depth matte + `Depth Anything V2` |
| **P2** | **6. Export Frames & Size/Quality/EXIF Controls** | 1 day | `ShotExporter` |
| **P2** | **7. Healing / Spot Removal** | 3–4 days | `MaskStroke` canvas gestures, optional `MLModelID` |
