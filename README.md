# Point & Shoot

A camera for people who think in stops and shutter speeds. You get a real camera when you
want one and a point-and-shoot when you don't, plus a Snapseed-style editor that never
destroys your originals.

Native SwiftUI + AVFoundation + Core Image on Metal. iPhone, iOS 17+.

**First launch** opens a short intro: what the app is, how to shoot, looks, the library and
the editor, then camera and location access with a line on why each is needed. Skip it any
time; Preferences → General → **Show Introduction** brings it back.

## Photo

| Control | What it does |
|---|---|
| **RAW** (format pill) | Every photo is a RAW the app develops itself: **ProRAW · Cleaner** (default; Apple's multi-frame DNG, far less noise, zoom works, a moment longer per shot) or **RAW · Faster** (the Bayer sensor frame, ready in under half a second, real noise, zoom stays at 1×). On iPhones without ProRAW (anything but a Pro, 12 Pro or later) every photo is Bayer RAW, and the pickers say why. |
| **Resolution** | ProRAW at 12 MP or the full 48 MP, on phones with a 48 MP sensor; Bayer RAW is always 12 MP |
| Flash, self-timer | Dropdowns under the top bar: Off/Auto/On; Off/3s/10s |

Responsive capture and zero shutter lag are turned on wherever the hardware supports them.

- **The top bar** has big round buttons for flash, self-timer and settings (⚙︎), each with
  a haptic click; flash and self-timer drop down their choices. The **format pill** in the
  middle ("ProRAW · Phromagraph ▾") opens a panel with labelled choices for RAW and resolution.
- **One control row** under the viewfinder: FOCUS, WB, ISO, SHUTTER, EV and LOOK. White
  means the camera is deciding, yellow means you set it. Tap one to dial it in.
- **Double-tap any control** (FOCUS, WB, ISO, SHUTTER, EV, LOOK) to put it back on auto.
- **Looks at capture time.** Tap **LOOK** for live square previews of each look, and
  **About** to read what each one does. You see it live in the viewfinder, and every shot
  is saved with the look as an *editable edit*. The untouched original stays one tap away
  in the editor.
  - **Every look is a film or a movie grade,** not a tint or a saturation slider. Each is
    a film stock with its own tone curve and shoulder, color balance and crossover, its
    own rendering of each hue (skin, foliage, skies), film color (rich colors get denser
    and darker, not louder), real blacks, halation and grain.
    - **Named sets.** Looks come in sets you can switch between from the stack button at
      the left of the LOOK strip (and in the editor's Looks tool), so whole families can
      be compared. **About** groups them by set.
      - **Essentials:** **Phromagraph** (film from the sensor, below),
        **Punch** (a vivid negative pushed hard) and **Noir** (pushed black and white).
      - **Film Stocks:** **Portrait 400** (soft into real blacks, luminous skin, olive
        greens), **Portrait 400+** (the same with its highlights held back), **Evergreen** (Fuji-style emerald greens, pink-leaning skin), **Slide**
        (dense crimson and gold against muted greens and deep skies), **Lush** (lush
        greens, deep violet-leaning skies), **Vivid 100** (fine-grain, punchy reds, deep blue
        skies), **Metro 400** (Fuji-style consumer: lime-to-emerald greens, cool
        highlights), **Mint 400** (airy pastel, mint greens, pink skin) and **Glow 800T**
        (tungsten movie film without its anti-halation layer: teal, warm lights glowing red).
      - **Snapseed (91 styles across 7 sets, powered by a dedicated 17³ 3D color-table model with adjustable `Strength` 0–100% and optional `Snapseed RAW` base):**
        - **Snapseed Film (11):** exact Hald-captured 3D LUTs for `KP1`–`TC1` (**Studio 400**, **Studio 160**, **Sunburst 200**, **Amber 200**, **Emerald 200**, **Nightfall 800**, **Airy 400**, **Optima 200**, **Scala 200**, **Instant 600**, **Dye Transfer**) with matching 4-axis Metal Simplex grain.
        - **Snapseed Classic (20):** all 20 classic Grainy Film styles (`Y01`–`X05`).
        - **Snapseed Looks (15):** all 15 Snapseed 4.2.6 Looks (**Portrait**, **Smooth**, **Pop**, **Accentuate**, **Faded Glow**, **Morning**, **Bright**, **Fine Art**, **Push**, **Structure**, **Silhouette**, **Golden Glow**, **Vintage Glow**, **Venice ‘76**, and **Cinematic Film**), powered by native Optical Glow (`Texture → Glow`), matched LUTs, structure, vignette, and grain.
        - **Snapseed Noir (14):** `S01`–`H03` B&W film noir styles.
        - **Snapseed Vintage (12):** Vintage `1`–`12` with matched vignette.
        - **Snapseed Retrolux (13):** Retrolux `1`–`13` with de-vignetted LUTs and matched vignette.
        - **Snapseed B&W (6):** **Neutral**, **Contrast**, **Bright**, **Dark**, **Film**, and **Darken Sky**.
      - **Golden 200:** **Golden 200** (a consumer daylight negative matched to a
        lab-scanned roll: golden skin, hot yellows, pale cyan skies, olive shadows) and its
        variations: **Golden Neutral** (the same film on a neutral scanner), **Golden +2**
        (shot two stops over: airy, pastel), **Golden Pushed** (a stop under, pushed:
        contrast, green-cyan shadows) and **Golden 400** (its 400-speed sibling).
      - **Movie:** **Three-Strip** (dye-transfer Technicolor: pure dense primaries, rosy
        skin), **Blockbuster** (teal and orange with skin locked, clean blacks), **Night
        800** (tungsten after dark: cyan shadows, amber light, red glow) and **Bleach
        Bypass** (drained color, hard contrast, inky blacks).
      - **Grades:** an earlier pass, kept to compare: Neon Night, Slide 70s and Bleach Grit.
  - **Each look has its own key, contrast, color and shadows,** spaced further apart than
    Instagram-style filters, so they're easy to tell apart at a glance.
  - **Photos keep the look they were made with.** Looks from earlier versions (Natural,
    Warm 400, Skin, Cool Air, Cine, Chrome, Faded, Mono 400, Silver, Desert, Pastel, Amber
    Haze, Sodium) are no longer offered, but photos made with them look exactly as before
    and keep their look's name. A camera or Default Grade left on one moves to the closest
    current look, or to Original.
  - **The live preview closely matches the saved photo.** The viewfinder undoes Apple's own
    rendering (its curve and extra saturation, measured on real shots) before applying
    the film, so the look you frame is the look you get. iPhones give apps only
    Apple's processed video live, never the RAW, so it's a close preview, not an exact one.
    It also corrects for how Apple renders night scenes darker and sunny ones brighter,
    using the camera's own light reading, so a night shot doesn't come out a stop brighter
    than you framed it. Manual ISO, shutter and exposure compensation preview exactly. Photos edited before this
    keep their original rendering.
- **Film from the sensor.** The film looks are a real film emulation rather than a set of
  slider moves.
  - **Developed from the RAW alone, at natural brightness:** each shot's brightness comes
    from its own ISO, shutter and aperture, about where the iPhone's camera puts the scene,
    a touch under, so dim rooms stay dim and sun never blows out past Chromagraph's level.
    Bayer RAW and ProRAW come out equally bright.
    Older photos keep theirs; picking the look again in the editor brings the current one.
  - **Plain live view** (Preferences → Camera, experimental): asks the camera for a plainer
    feed, with no video HDR and no local brightening, so the viewfinder tracks the RAW
    photo more closely.
  - **How it works:** the sensor data runs through a model of a Kodak Vision3 negative
    printed to print film:
    - dense blacks with a long, soft toe
    - a highlight shoulder that never clips harshly
    - warm highlights over cool shadows (color crossover)
    - film color, where rich colors get darker rather than louder and reds lean orange
    - a red-orange halation glow around bright lights
    - fine film grain that lives in the mid-tones
  - **In the editor:** Tone's sliders work inside the film model, and Texture adds
    **Grain** and **Halation**.
  - **Print**, the first film look (once also its own mode), is no longer offered:
    Phromagraph is the same rendering, fitted to Chromagraph. Photos made with Print look
    exactly as before and are still called Print; a camera or Default Grade left on Print
    moves to Phromagraph.
- **Phromagraph: Chromagraph's look, measured.** A look that's fitted to Chromagraph
  Camera's own renders of its own RAWs (13 shots of the same scenes, pixel for pixel).
  - Creamy highlights and skies, teal-leaning mid-tones, dense soft blacks and only a faint
    glow around lights.
  - Like every look, it develops from the RAW at Chromagraph's brightness.
  - Grain starts off, as in Chromagraph. The editor's **Grain** slider at 50 matches
    Chromagraph's grain 1.25, and **Grain Size** behaves like its Size (measured on its
    exports: crisp, about a pixel across, neutral on greys).
- The app reopens on the lens you used last.
- **Zoom stays at 1× with Bayer RAW.** It's the sensor's full frame, which can't be
  digitally zoomed; pick a lens instead, or shoot ProRAW. Pinching just tells you why.
- **Silent shutter by default.** No click, no sounds at all. Turn **Shutter sound** on in
  Settings if you want it. Muting needs iOS 18, and isn't allowed in some countries (e.g.
  Japan, Korea); there the click plays unless the phone is on silent.

## Exposure, like a camera body

- **P / S / M**: Auto with EV compensation, **shutter priority** (shutter held, ISO
  floats against the meter), and full **manual** with a light-meter readout.
- **Command-dial scrubbers** for ISO (⅓ stops), shutter (⅓ stops), EV, white balance in
  Kelvin, and manual focus. Each detent clicks with a haptic, you can fling to coast, and
  **A** returns that control to auto.
- **White balance eyedropper** (experimental): on the WB dial, tap the eyedropper, then tap
  something white or grey in the frame. The camera's white balance is set so it turns
  neutral, and the RAW carries it as its As Shot white balance.
- **All lenses at once** (experimental, off by default): every press saves one photo from
  each back lens (0.5, 1×, 2…) taken at the same instant. The lens picker shows ALL and
  there's no zoom. Apple offers Bayer RAW only on single lenses, so these come as ProRAW if
  the phone allows it, otherwise HEIF; the viewer says which lens each one is.
- **Tap** to focus and meter. **Hold** to lock AE/AF. **Pinch** to zoom.
- **Drag up/down on the viewfinder** for exposure compensation in ⅓-stop clicks, with a
  sun slider.
- **Lenses by zoom, like the Camera app:** 0.5, 1×, 2, 3 or 5 (relative to the main lens,
  depending on the phone), including the 2× crop from a 48 MP main sensor. The chosen lens
  shows the live zoom as you pinch (1.4×); tap it to go back to that lens (1.5× → 1×).
  Pinching past a lens's number moves to that lens (1× → the 2 at 2×, back below 2, the
  0.5 below 1×), with the same brief blur as tapping its chip.
  The numbers turn upright with the phone. Within the same glass the zoom ramps smoothly.
  Between lenses the preview blurs and settles instead of freezing.
- **Too close for the telephoto:** the 5 (or 2, 3) lens can't focus as near as the main
  camera. When autofocus rests at its nearest, "Too close for 5× · use 1× lens" appears at
  the foot of the viewfinder; tap it for the 1× lens cropped to the same framing (less
  detail, like Apple's Camera does silently). Tap the 5 chip to go back. In Faster (Bayer
  RAW), where zoom is locked, it only says to step back.

## Assists

Focus peaking (in four colors), zebras with an adjustable threshold, a live RGB + luma
histogram (off by default; turn it on in Settings), a horizon level that appears only
when you're within about 12° of level and turns yellow when you're dead on, a rule-of-thirds grid, and frame lines (1:1, 4:5, 16:9, 1.85,
2.39) that follow how you're holding the phone. All of them are drawn on the GPU on the
live picture. If the phone gets hot, peaking, zebras and the histogram pause until it
cools down.

**Exposure warnings** (on by default; Preferences → Camera → Experimental) stay out of the way: a small
red ▲ by EV when highlights are blowing out, a blue ▼ when most of the picture is near
black. Hold EV to flash exactly those areas until you let go. After each shot the app
counts what the RAW itself clipped at the sensor: the viewer's info line says "3% clipped"
(or "dark"), and the camera's thumbnail gets a red dot.

**Geotagging works in airplane mode.** Photos are tagged with GPS position,
altitude, and which way the camera was facing (compass). All of it uses the phone's GPS
chip and magnetometer, so no signal is needed. Without network help the first fix can take
a minute, and it works best outdoors. The location icon in the top bar shows the status:
green means locked, pulsing yellow means searching. Tap it to see the accuracy. The
location is written into the file itself (EXIF), so it survives sharing.

The **volume buttons** fire the shutter. On iPhone 16, **Camera Control** adjusts zoom and
exposure.

## Library & editor

Photos stay in the app's own library (RAW + your edit) until you export them, like
Chromagraph. By default, RAW originals live in **Files → On My iPhone → Point & Shoot** under
**Temporary**, **Permanent** (tagged Keep), and **Recently Deleted** (browsable in Mac Finder too),
and durable metadata (`Library/settings.json`, `Library/albums.json`, and per-shot `shot.json` /
`recipe.json` / `versions.json`) lives in the `Library/` subfolder right beside them while
regenerable previews and masks stay private in Application Support. In **Preferences → General →
Library Folder**, you can pick any folder you created in Files (on **On My iPhone**, **iCloud Drive**,
or an external drive) so your RAWs, edits, albums, tries, favorites, and settings survive deleting
and reinstalling the app. Nothing reaches your camera roll until you tap Export, or turn on Auto Export.

**Shoot → tap the thumbnail → you're looking at that shot.** A shot still developing shows
"Developing…" over the camera's preview straight away, then the finished look.

- **Viewer**: the newest shot on the right and older ones to the left, as in Photos, with a
  filmstrip of every shot underneath. Swipe down to get back to shooting.
  - **Turn the phone sideways** and the viewer and grid turn with it (the camera and the
    editor stay upright; the camera turns its icons instead). Sideways, the buttons and
    the photo's details share one thin row at the top, and the grid, filmstrip, Edit and
    Export one at the bottom; the grid shows about eight photos a row. Edit from a
    sideways photo turns the screen upright first, then opens the editor.
  - **Zoom like Photos**: pinch (zoom and move at the same time), double-tap to zoom in on
    a spot or back out. Zoomed in, it re-renders from the RAW at full resolution.
  - **Crop to what you've zoomed in on** (like iOS 17 Photos): zoomed in, a **Crop** button
    appears at the top right; tap it and the photo becomes exactly what's on screen. Its
    message has **Undo**.
  - **Reset Crop** (in **⋯**, on a cropped, straightened, turned or flipped photo) brings
    the whole photo back in one tap, grade untouched, with Undo. Edit → Crop → Reset does
    the same in the editor.
  - **Edit Versions & Compare**: tap the **Versions** icon (`square.on.square`) right beside
    **Edit** in the viewer (glows tan with the edit count once a photo has multiple edits;
    hold to branch a new edit straight into the editor, or tap the **Save as Version** icon
    in the editor header). Compare 2, 3, or 4+ non-destructive edits off the same RAW in
    multi-up **Compare** or full-screen **Swipe**, spawn new edits in one tap from the
    bottom **+ Edit Copy** / **+ Look** rail, edit / promote to **Main** / save to an Album /
    delete (with Undo) right on each card, or **Select** multiple versions to batch-export to
    Photos, JPEG, a Photos album, or Share.
  - **♡ Favorite** (top bar) puts the photo in the **Favorites** album, and keeps it.
  - **Keep** (bookmark) saves a photo from the 30-day clean-up. **Trash** asks first, then
    offers Undo. **Photos Album** (beside Export) saves directly to a new or existing Photos
    album with an inline HEIF/JPEG toggle; **Recent** at the top lists the albums you last
    saved to from Point & Shoot, then the albums holding your newest photos. **Export** (tan) saves the finished photo to Photos
    (hold it for **Save as JPEG** or **Save to Photos Album…**); **Share** sends it anywhere;
    **⋯** has Copy/Paste Grade, Reset Crop, and Archive RAW.
  - **Grid** (bottom left): the whole library by day, newest at the bottom right, as its
    own screen, with a camera button straight back to shooting; it opens on the photo you
    were looking at. **Select** shows a 1-tap dock: **Album** (add them to an album in the
    app, below), **Export** (hold for JPEG / a Photos album), **Share**, **More** (Favorite,
    Keep, Apply Look, Copy/Paste Grade, Export as JPEG, Archive RAW), and **Delete**. The
    **Trash** keeps photos 30 days.
  - **Albums and tries** (the grid's **Albums** button): an album is a set of photos in the
    app (not in Photos); **Favorites**, the photos with ♡, is the first. Open one and tap
    **+ Try** to put the copied grade or a look on all its photos as a **second edit**,
    under a name: every photo's Main edit stays as it was. The strip along the top switches
    the whole album between **Main** and each try; the slider on a photo tweaks just its edit
    in that try (full screen: **Reset** goes back to the try's grade, hold **Main** to see
    the Main edit). **Compare** shows two edits (Main or any try) side by side, a photo at
    a time, and shares or saves both (to Photos, as JPEG, or to a Photos album), named by edit.
    **Export** opens the export menu (**Save to Photos Album…**, **Save to Photos**, **Save as JPEG**)
    for the edit showing, and **Share** sends it via the share sheet; **Make Main** makes the try
    every photo's Main edit (the try stays).
    Tries are kept, so you can come back, add photos (they get the try too), or start
    another. Hold a try to rename or delete it. Each photo's edit in a try is also one of
    its Versions.
    - **Selecting works like Photos:** hold a photo to start selecting with it; in Select
      mode tap (or hold) photos to pick them; keep holding and drag, or sweep sideways
      across a row in Select mode, to pick a run of photos at once. Drag to the top or
      bottom edge and the grid scrolls, selecting as it goes.
- **30 days by default**: photos you haven't tagged Keep move to the Trash 30 days after
  you took them. Preferences → General → **Store New Photos Forever** tags every new
  photo Keep; turning it on asks whether to keep the photos you already have too, or let
  them keep their countdown. Turning it off doesn't change photos already taken.
- **Edit** opens the editor: **Looks · Tone · Color · Mask · Film · Texture · Crop**, each with labelled
  sliders (double-tap one to reset it, or double-tap a tab's pill, like Balance or Grain,
  to reset all of its sliders at once; every drag and reset is one Undo step).
  - **Tone** includes **Exposure**, **Brilliance** (iPhone-style smart tone: lifts shadows,
    holds highlights, and adds gentle local contrast), **Contrast**, **Black Point** (RAW),
    **Curve**, **Shadow/Highlight**, and **Highlight Recovery** (film looks).
  - **Color** includes **Balance** (Warmth, Tint), **Saturation** (+ B&W), **Vibrance**
    (boosts muted colours while protecting skin tones), **Mixer**, and **Tinting** (`+ More`).
  - **Color → Mixer**: adjust individual colours without touching greys. **Bands** gives
    8 classic colour families with live colour-gradient **Hue**, **Saturation**, and
    **Luminance** sliders all visible together (double-tap a swatch to reset that band).
    **Wheel** lets you pick up to 6 exact target colours on an interactive colour wheel
    with **Hue**, **Saturation**, **Luminance**, and **Range** (narrow surgical to broad
    family). Tap **Pick** (eyedropper) and drag across the photo under a live magnifier
    loupe to sample any colour directly (selects the matching band in Bands, or pins a
    custom point at that exact hue & saturation in Wheel), and tap the **eye** button to
    desaturate untouched areas and see which pixels are affected.
  - **Mask**: local lighting, tone curve, colour and detail edits for any region of the photo —
    **Select** (tap/swipe surfaces + **All Similar**, or drag a rough **Box** / **Lasso** that
    tightens or grows to fit), plus **Sky**, **Subject**, **People**, **Foreground**,
    **Background**, **Depth** (slice Near/Far depth with Falloff), **Radial**, **Linear**, and
    freehand **Brush**. ProRAW shots use Apple's embedded portrait, hair, sky and depth mattes;
    iOS 17 Vision Person/Foreground Instance masks, GPU `CIEdgePreserveUpsampleFilter`, OKLab
    edge+depth geodesic region growing, and optional on-device CoreML **SAM 2.1 Tiny** (~80 MB)
    and **Depth Anything V2 Small** (~25 MB) models (downloadable & toggleable On/Off from the
    Mask **Engine/ML** button) handle everything else. Adjust **Light** (Exposure ±3 stops,
    Highlights, Shadows, Black Point), a full RGB/channel
    **Curve**, **Color** (Warmth, Tint, Saturation), and **Detail** (Contrast, Structure,
    Dehaze) per mask. Under a film look, Light, Black Point and Warmth act on linear RAW scene
    light *before* the film prints it. Tap **Refine** on any mask to add (`+`) or subtract (`−`)
    using **Tap** (click/swipe surfaces + All Similar), **Box** (drag a rough square that
    auto-tightens or grows to fit), **Lasso** (draw any rough arch or shape to snap to real
    edges), or **Edge Aware** Brush, and tap the eye icon on the photo to inspect the red mask
    overlay anytime.
  - **Looks**: Phromagraph (Chromagraph, measured), Punch and Noir; Film Stocks;
    Movie; and Grades, with live thumbnails and a set menu. Every look develops from the
    RAW. Under the looks, on a RAW, an **Apple Tone** switch, and while it's on an
    **Amount** slider: the iPhone's own local tone mapping (faces lifted out of shade,
    skies held, as the viewfinder shows them). Under a film look, on prints Apple's own
    rendering of the RAW through the film; on Original it's Apple's local tone mapping in
    the develop. Under a film look Amount goes from the photo with Apple Tone off (0) to
    fully on (100); on Original it starts at the camera's own amount. It stays as you try
    other looks.
  - **Optional controls** (each can be switched off in Preferences → Processing → Editor
    Controls): a **Film** tool for film looks (Printer Lights, Push/Pull, Flashing, Silver
    Retention, Grain Colour, Halation Size and Colour), plus **Colour Grading**, a **Tone
    Curve**, **Dehaze**, **People** and **Foreground** (Tone → Light), a **Sky** mask with
    its own exposure and saturation, and Apple Tone (Looks tool).
  - **People** (Tone → Light) brightens or darkens the people in the photo, found
    automatically (clothes and hair too, faces a touch more), with a little extra colour
    as they lift, while the darkest parts stay deep, and fading softly into what's around
    them; **Foreground** does the same for
    everything that isn't sky. The sky stays put. On a ProRAW both use the iPhone's own
    people, skin and sky mattes saved in the file; other photos find the people
    automatically. Under a film look both act on the light before the film, so the film prints them
    with its own curve and colour.
  - **Highlight Recovery** (Tone, film looks) brings back skies that print white: the RAW
    keeps its highlight headroom and the brightest parts of the scene are compressed before
    the film. Under a film look, **Sky Exposure** works like a graduated ND filter on the
    light, so darkening the sky brings back its clouds.
  - **Black Point** (Tone, RAW photos, any look) sets where black sits in the RAW itself:
    the darkest tones go to black, blue first, so shadows come out deep, warm and rich.
    Put it in a Default Grade to shoot with it. Switch it off in Preferences →
    Processing → Editor Controls.
  - Ranges like Chromagraph's: **Exposure ±6 stops**; under a film look **Highlights** and
    **Shadows** re-expose whole regions of the scene (up to ±3 stops) and **Contrast** goes
    to ×2 around a **Pivot**; **Grain** up to 4× with **Grain Size**, **Grain Texture**
    (multi-scale organic clumping) and **Grain Blur** (pre-grain optical film softening).
  - **ⓘ** on every tab says what each control does and how they work together.
  - **Crop** works like Photos: the crop box always fills the screen, with the rest of
    the photo dimmed around it. Drag any corner or edge to crop (or outward to take more
    back); drag inside the box to move the photo under it, pinch to zoom it. Let go and
    the box springs back to fill the screen, the photo zooming with it. Aspect presets
    (Freeform, Original, Square, 16:9, 10:8, 7:5, 4:3, 5:3, 3:2, 2.39, either way round),
    rotate, flip, a straighten dial (it clicks at 0°), **Auto** when it finds a tilted
    horizon, and **Reset** once anything has changed. Crops never throw anything away.
  - **Pinch to zoom** while you edit; hold ◧ to compare with the original.
  - **✓** saves the grade (the RAW is never touched; Reset to Original is always there).
    **⋯** has Copy/Paste Grade, Set as Default Grade (new shots start from it), Reset and
    Discard.
- **Preferences** (⚙︎, or double-tap the viewfinder): General (storage, Auto Export,
  location, Import RAW Photos, Import Archive, Diagnostics), Camera (RAW format, shooting,
  viewfinder, controls) and Processing (Default Grade, export format, size and quality).
  The Default Grade is for the look the camera is on. Without a film look, new photos start
  without grain; the editor's **Grain** adds fine, neutral grain to any photo, the same
  size and strength as the film looks' at the same setting.
- **Import & archive**: bring RAW files in from Photos, archive RAWs to Photos or to a zip
  (with each photo's grade), and import that zip back later. RAW+JPEG/HEIF pairs (how this
  app, Chromagraph and Halide save) and RAWs edited in Photos import their RAW too: the
  picker only offers the JPEG, so the RAW is read from the library (asks for Photos access).
- **Duplicates**: a photo already in the library isn't imported twice: the same file, or
  the same RAW pixels under rewritten metadata (location, dates, an editor's tags). At the end of an import or share, **Add Duplicates?** asks; **Don't Add** is
  the default.
- **Share to Point & Shoot** (no Photos access needed): in Photos, select photos → Share →
  **Options** → turn on **All Photos Data** → **Point & Shoot**; or share a .DNG from Files.
  The RAWs come in, with your starting look, the next time the app opens (a JPEG/HEIF half of
  a pair is ignored). Without All Photos Data, Photos sends only the JPEG/HEIF, and the share
  sheet says how to turn it on.

## Lock Screen, Control Center & the Action button (iOS 18)

There's a **Point & Shoot control** you can put in Control Center, swap in for the Lock
Screen's camera button, or assign to the Action button.

- **Phone locked:** a lightweight Point & Shoot camera opens instantly, with no unlock
  needed. You get a shutter, volume-button capture, and a "Full app" button that asks for
  Face ID and continues in the app. Its photo viewer has the same roll underneath as the
  app: drag it and the photo follows the thumbnail in the middle frame.
- **Phone unlocked:** it opens the full app.

Lock Screen shots are held safely and move into the library, with your Default Grade, the
next time you open the app.

To set it up: long-press Control Center → **Add a Control** → Point & Shoot. On the Lock
Screen: long-press → Customize → Lock Screen → tap the camera button → Point & Shoot.

## Shortcuts & the Action button

**Take a Photo** appears in the Shortcuts app, Siri ("Take a photo with Point & Shoot")
and Spotlight. To set up the Action button, go to Settings → Action Button → Shortcut →
Point & Shoot. The app opens straight to the camera.

## Developing

`CLAUDE.md` is the full engineering handoff: architecture, threading rules, design
decisions, tunables, CI/CD, and a device test plan. Claude Code reads it automatically.
Start a local session from there.

## Build

**Quickest:** plug in the iPhone and run `scripts/deploy-iphone.sh`. It finds your team and
phone, builds, signs, installs and launches. If the bundle ID is taken:
`BUNDLE_ID=com.yourname.pointandshoot scripts/deploy-iphone.sh`.

**Logs and crashes.** Each redeploy first saves the installed build's diagnostics log and any
new iOS crash reports for the app to `logs/iphone/` (gitignored: logs hold places and times).
`scripts/iphone-logs.sh` does the same any time; `scripts/iphone-logs.sh live` (or
`CONSOLE=1 scripts/deploy-iphone.sh`) relaunches the app and streams its log in the terminal.
The log catches crashes as they happen (Swift errors and bad memory access, with a stack, and
Objective-C exceptions) and notes on the next launch when iOS closed the app while it was open
(usually memory or a freeze). Without a Mac: Preferences → Diagnostics → Share.

> **⚠️ Device container safety warning:** Never run `xcrun devicectl device copy to` with
> `--remove-existing-content` against a connected iPhone (for example, to try to clear or
> overwrite a single log file). Despite Apple's `--help` saying the flag only applies to
> directories, iOS CoreDevice can wipe the **entire** app container, destroying all stored
> photos. Keep all device scripts strictly read-only (`copy from`, `info files`) plus
> `install app`. `scripts/check-device-safety.sh` enforces this automatically in CI and on
> every deploy. To clear diagnostics logs safely, use **Preferences → Diagnostics → Clear**
> inside the app. Back up your RAWs anytime directly from **Files → On My iPhone → Point & Shoot**
> or Mac Finder.

**Or in Xcode:**
1. Open `PointAndShoot.xcodeproj` in **Xcode 16 or newer**.
2. Choose your team under *Signing & Capabilities* for all three targets (*PointAndShoot*,
   *PointAndShootWidgets*, *PointAndShootLockedCapture*). To change the bundle ID, edit the
   project's `APP_BUNDLE_ID` build setting (default `io.github.gravelcycles.pointandshoot`);
   the extensions follow it.
3. Run on a real iPhone. The simulator has no camera.

**No Mac?** Every change can build itself and auto-install on your iPhone via TestFlight. See
[CLOUD_BUILD.md](CLOUD_BUILD.md).

The project uses Xcode's synchronized folders, so new files in `PointAndShoot/` are picked
up automatically.

## Layout

```
PointAndShoot/
  App/            entry point
  Camera/         CameraController (session, lenses, exposure, capture),
                  PreviewRenderer (Metal preview + peaking/zebras/histogram/live look),
                  PhotoCaptureProcessor, PhotoPlanner, LensZoom, ZeroDeveloper, CaptureSettings
  UI/             CameraView, ControlStrip + DialPanel, ScrubDial, Overlays, SettingsView
  Editor/         EditorView, EditSession, EditPipeline (Core Image graph), EditRecipe,
                  CropGeometry + CropController + CropOverlay (the crop tool),
                  MetalImageView, FilmModel + FilmPipeline (the Print look)
scripts/          deploy-iphone.sh, iphone-logs.sh; print-look.py (preview, fit and export the Print look)
  Library/        ShotStore (the in-app library: shots, trash, develop queue, retention),
                  ShotRenderer, ShotExporter, ShotArchive (import/zip), PhotoViewer,
                  LibraryView (grid + Trash), PhotoLibrary (export to Photos)
```

### Why it stays smooth

- Session and device work run on a dedicated queue. The main thread only touches UI.
- The preview is rendered by us: each frame goes to a `CAMetalLayer` through Core Image.
  If the GPU is busy, the frame is dropped rather than queued, so the viewfinder never
  lags behind.
- Edits are a lazy Core Image graph on a downsampled, pre-decoded source. Dragging a
  slider costs one GPU pass per frame. Full resolution is rendered only when you save.
