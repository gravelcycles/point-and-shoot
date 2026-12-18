# Handoff: better masks and edges for People, Foreground and Sky

**Goal:** make the People and Foreground masks follow real edges (hair, shoulders, a hand against the sky) and cover more than people, using Apple APIs the app doesn't use yet. Read `CLAUDE.md` first; the masks' own design notes are the doc comment at the top of `PointAndShoot/Editor/PeopleMask.swift`.

The owner's words that started this:
- On two people on a ferry deck against a bright sky: "lift the faces and maybe, the foreground overall".
- On a faces-only mock-up: "looks a tad fake when it's just the face".
- On the current People mask: "can we smooth the edges somewhat? looks a bit unnatural".

## 1. What the app does today

| Mask | Where it comes from | Code |
|---|---|---|
| Person `P` | ProRAW's embedded Apple portrait matte (`DNGPatcher.semanticImage`). Bayer RAW falls back to `VNGeneratePersonSegmentationRequest` (`.accurate`) | `Editor/PeopleMask+Image.swift` |
| Edge refinement | A CPU guided filter at 512 px on the long side, guided by the develop's luminance. Radius is `guideRadiusPerMille` 10 (about 5 px); `guideEps` is 1e-3. Both are untuned guesses. | `PeopleMask.guidedFilter` |
| People (what the slider lifts) | max(P, 0.4 × glow). The glow is P dilated (`glowDilatePerMille` 15), then blurred (`glowBlurPerMille` 40). | `PeopleMask.swift` |
| Faces | Apple's skin matte. Fallback: `VNDetectFaceRectanglesRequest` boxes turned into feathered ellipses, times P. | `PeopleMask.swift` |
| Sky | Apple's sky matte. Fallback: a colour cube plus a top-down gradient (`ExtraGrades.skyMask`); under film looks, `EditPipeline.filmSkyMask`. | `Editor/ExtraGrades.swift`, `Editor/EditPipeline.swift` |
| Foreground | max(1 − sky, P) | `PeopleMask.foregroundMask` |
| Legacy Subject mask | `VNGenerateForegroundInstanceMaskRequest`. Only kept for old recipes' `subject*` fields. | `ExtraGrades.computeSubjectMask` |

**Caching:** masks are measured once per shot on the upright develop, before the crop and rotation. They're cached in memory and written to `people.mask` in the shot's folder. `EditPipeline.apply` turns and crops them with the photo.

**What's weak:**
- Masks are 512 px, so edges at full resolution come from a 10× upscale.
- Bayer RAW has no Apple mattes, and Vision's person matte is coarse.
- Foreground is really just "not sky", so a non-person subject (a dog, a bike, a table of food) isn't lifted on its own.

## 2. Apple APIs worth trying, best first

1. **`CIEdgePreserveUpsampleFilter` (or `CIGuidedFilter`) on the GPU, at full resolution.**
   - Upsample the 512 px mask against the full-res develop as the guide image, so edges snap to real detail at export size.
   - Replaces or complements the CPU guided filter.
   - Cheapest win; no new model.
   - **Risk:** slider drags must stay one GPU pass on the downsampled source (`CLAUDE.md` §0 Performance). Do the full-res upsample only for zoom-in, save and export.
2. **`VNGeneratePersonInstanceMaskRequest` (iOS 17).**
   - Up to 4 separate people, each with its own mask. It's the model behind Photos' "lift subject".
   - Sharper than `VNGeneratePersonSegmentationRequest`, and lets a future UI lift one person, not the crowd.
   - Use it as the Bayer RAW fallback, and compare it against Apple's portrait matte on ProRAW.
3. **`VNGenerateForegroundInstanceMaskRequest` (iOS 17) for any subject.**
   - Already linked (legacy Subject).
   - Could drive Foreground as max(1 − sky, P, subject), so a dog or a bike gets lifted too.
   - Check it doesn't grab the whole scene on landscapes.
4. **Capture-time mattes.**
   - Set `AVCapturePhotoOutput.enabledSemanticSegmentationMatteTypes` (hair, skin, teeth, glasses) and `isPortraitEffectsMatteDeliveryEnabled`.
   - **Unverified:** whether they deliver alongside Bayer RAW (ProRAW already embeds them). Probe on the device first.
   - They also cost capture time; measure it.
   - Wiring: `CameraController.makePhotoSettings`, `PhotoPlanner`.
5. **LiDAR or dual-camera depth (`isDepthDataDeliveryEnabled`).**
   - Depth gives a foreground/background split for anything, not just people.
   - **Unverified with RAW;** same probe as #4.
   - The owner's iPhone 12 Pro has LiDAR.
6. **Smaller helpers:**
   - `VNDetectFaceLandmarksRequest` (better face shapes than ellipses).
   - `VNGenerateAttentionBasedSaliencyImageRequest` (what the eye goes to).
   - `VNDetectContoursRequest` (edges as paths).

**Gaps:**
- I know of no public API for a sky matte on a Bayer RAW; keep the colour-based fallback.
- General object segmentation (pick any object) needs Core ML, e.g. DeepLabV3 or a small Segment Anything model. That's a bigger step and a bigger app; ask the owner first.

## 3. Suggested plan

1. Ship #1 and #2 together as one small PR:
   - GPU edge-preserving upsample for export.
   - Person instance masks as the Bayer RAW fallback.
   - Before/after crops of hair against the sky; the owner reacts to pictures.
2. Then a device probe build for #4 and #5. It logs (`Diag.log`) which mattes and depth actually arrive with Bayer RAW and with ProRAW, and how long capture takes. Decide from the log, not from docs.
3. Only then consider #3 for Foreground, behind a check on landscape shots.

## 4. Rules that apply here

- **Old photos never change.**
  - A new mask source changes how existing shots look, so gate it: add an optional field such as `EditRecipe.maskVersion`, where nil means today's masks, decoded through `EditRecipe.decodeSaved`.
  - Or bump the `people.mask` file's `magic` ("PSM3") only if the owner agrees that old edits may shift.
- **Simulator limits:** the simulator can't decode RAW and has no camera.
  - Keep the mask math pure and unit-tested on synthetic mattes, as `PeopleMaskTests` does today.
  - Vision runs in the simulator on ordinary images, so the request plumbing can be tested there.
- **Background work stays off the main thread.** Masks build in `ShotRenderer.prepare` and on `BakeQueue`.
- **Tunables to revisit once the edges are better:**
  - `glowWeight` (0.4), `glowDilatePerMille`, `glowBlurPerMille`;
  - `guideRadiusPerMille`, `guideEps`;
  - `faceExtra`, `liftSaturation`, `liftWeight`.
- **Proof:** say what was measured on a device and what only compiles in CI.
