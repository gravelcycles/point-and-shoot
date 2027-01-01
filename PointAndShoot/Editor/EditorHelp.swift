import SwiftUI

/// What every editor control does and how each tab's controls work together, for the ⓘ
/// card on each tab (the owner: "would be great to understand each slider and how they
/// work together"). Film looks and Original differ in places (film tone controls act inside
/// the film model); the text says which. Written for a photographer: one to three plain
/// sentences, accurate to what the control does (EditPipeline, FilmControls, ExtraGrades,
/// ColorMixer); keep it so when a control changes (the owner: "update descriptions for what
/// each editing setting does").
enum EditorHelp {
    /// One control's explanation; `film` replaces `text` under a film look when given.
    struct Entry {
        let text: String
        var film: String? = nil
        func text(isFilm: Bool) -> String { isFilm ? (film ?? text) : text }
    }

    static let controls: [String: Entry] = [
        // Tone
        "exposure": Entry(
            text: "Brightens or darkens the whole photo, in stops (±6). On a RAW it's applied when the RAW is developed, like exposing differently, so going down can bring back highlights the sensor kept.",
            film: "Gives the film more or less light, in stops (±6), from the RAW. The film's curve rolls highlights softly into the print's white and shadows into its dense blacks, so it reads like a different exposure, not a brightness slider."),
        "brilliance": Entry(
            text: "Smart tone, like iPhone Photos: + opens up dark shadows, holds bright highlights back, and adds gentle local contrast so the photo feels brighter and clearer without washing out. − deepens shadows and midtones for a denser, moodier look."),
        "contrast": Entry(
            text: "Steepens (+) or flattens (−) the tone curve: brighter lights and darker darks, or the reverse. Mid-grey stays put. Shown on Chromagraph's scale (±4).",
            film: "Makes the print harder (+, up to twice as steep) or softer (−). It turns around the Pivot: the brightness at the pivot stays put while lighter tones get lighter and darker ones darker. Shown on Chromagraph's scale (±4)."),
        "pivot": Entry(
            text: "Where Contrast turns, as a brightness from black (0) to white (1); 0.35 is about where mid-grey prints. Put it on what should stay the same, a face or the sky. Does nothing while Contrast is 0."),
        "fade": Entry(
            text: "Lifts the blacks toward grey and softens the whites a touch, like a faded print or a matte finish. Applied last, on top of the look."),
        "highlights": Entry(
            text: "− pulls back the bright areas region by region, bringing detail back into skies and windows; + brightens the lighter tones.",
            film: "Gives the brighter part of the scene more (+) or less (−) light before the film sees it, up to 3 stops. It's broad, like Chromagraph's: at +1 nearly everything but the deepest shadows gets brighter. For skies, use Highlight Recovery or Sky Exposure. Shown as ±1.00."),
        "shadows": Entry(
            text: "+ opens up the dark areas region by region, without moving the highlights much; − darkens the darker tones.",
            film: "Gives the darker part of the scene more light (+, up to 1 stop) or less (−, up to 2.2 stops, sinking it into the print's dense blacks) before the film sees it. The brightest tones barely move. Shown as ±1.00."),
        "whites": Entry(
            text: "Sets the white point: + makes the brightest tones reach pure white sooner (punchier), − holds them below white (softer, like a matte print). Applied on top of the look."),
        "blacks": Entry(
            text: "Sets the black point: + lifts the darkest tones toward grey, − sinks more of them into black. Applied on top of the look."),
        "curveHighlights": Entry(text: "Tone curve, the brightest quarter (around 85%): + brightens, − darkens. Black and white stay where they are."),
        "curveLights": Entry(text: "Tone curve, the upper midtones (around 60%): skin, bright walls, daylight foliage."),
        "curveDarks": Entry(text: "Tone curve, the lower midtones (around 40%): shaded faces, interiors."),
        "curveShadows": Entry(text: "Tone curve, the darkest quarter (around 15%), just above black."),
        "toneCurve": Entry(text: "Lightroom-style point curve for RGB and Red, Green and Blue channels over a live clipping histogram. Tap the curve to add a point, drag any point to adjust, and tap an existing point to remove it (or reset a moved endpoint). Switch to the slider icon for the four parametric regions."),
        "peopleExposure": Entry(
            text: "Brightens or darkens the people in the photo, in stops (±2): the whole person, clothes and hair too, faces a touch more, with a little extra colour as they lift. It keeps the darkest parts deep and the brightest from clipping; the background and sky stay put.",
            film: "Gives the people more or less light before the film sees it, in stops (±2): the whole person, faces a touch more, with a little extra colour as they lift. It keeps the darkest parts deep, and the film prints the rest with its own curve and colour, so they look as if they caught more light; the background and sky stay put."),
        "foregroundExposure": Entry(
            text: "Brightens or darkens everything that isn't sky, in stops (±2), with a soft edge along the horizon and a little extra colour as it lifts. It keeps the darkest parts deep. People count as foreground even where they stand against the sky.",
            film: "Gives everything that isn't sky more or less light before the film sees it, in stops (±2), with a little extra colour as it lifts, like a graduated filter on the ground instead of the sky. It keeps the darkest parts deep; people count as foreground even against the sky."),
        "skyExposure": Entry(
            text: "Darkens or brightens only the sky, in stops (±2). The sky is found by colour (bright, blue or grey, not skin or leaves) and position (the top of the frame), with soft edges.",
            film: "Gives just the sky more or less light before the film sees it, like a graduated ND filter (±2 stops). Going down brings back the colour and clouds of a sky that prints white, because the RAW is developed with extra headroom. The sky is found by colour and position, with soft edges."),
        "skySaturation": Entry(text: "More or less colour in the sky only: deepen a blue sky, or take the colour out of a hazy one."),
        "highlightRecovery": Entry(text: "Brings back skies and other bright areas that print as plain white. The RAW is developed with extra headroom, then everything brighter than about a stop over mid-grey is compressed: at 100 a sky 4 stops over prints about where a 2-stop one did, clouds and all. Shadows and midtones stay put."),
        "rawBlack": Entry(text: "Sets where black sits in the RAW itself, before colour: higher sends the darkest tones to black, which deepens and warms the shadows and makes colours richer. A darker scene is affected more."),
        // Looks (under the looks strip)
        "lookStrength": Entry(
            text: "How strongly the active look blends over the photo (0–100%, matching Snapseed's Style Strength). Works on both physical film stocks and 3D color-table looks while keeping Grain independent; double-tap to reset to the look's default."),
        "grainOn": Entry(
            text: "Quickly turns film grain off or back on at the active look's grain amount without leaving the Looks tab. Fine-tune size, texture and blur in Texture → Grain."),
        "snapseedRawBase": Entry(
            text: "Off (default): starts from clean iPhone Camera / Apple RAW colors with Snapseed's RAW auto-interpretation normalized out. On: turns off Apple local tone mapping on RAWs and applies Snapseed's flatter, ~10% calmer RAW Develop base before the style."),
        "appleTone": Entry(
            text: "How much of the iPhone's own local tone mapping the RAW is developed with: shade lifted, skies and windows held, like the Camera app. 0 is the RAW's plain, even develop; the mark is the camera's own amount. Stays as you try other looks.",
            film: "Borrows just the iPhone's local tone mapping, region by region, before the film sees the light: faces come up out of shade and skies hold, as the viewfinder shows them, while the film keeps its own curve and colour. 0 is the plain develop, 100 Apple's full amount. Stays as you try other looks."),
        "appleToneOn": Entry(
            text: "Develops the RAW with the iPhone's own local tone mapping, as the Camera app does: shade lifted, skies and windows held. Off is the RAW's plain, even develop. Stays as you try other looks.",
            film: "Prints the iPhone's own rendering of the RAW through the film, as the viewfinder shows it: faces lifted out of shade, skies held. Off is the plain develop. Stays as you try other looks."),
        "appleToneAmount": Entry(
            text: "How much of the iPhone's local tone mapping, while Apple Tone is on. The mark is the camera's own amount; 0 is the same as Apple Tone off.",
            film: "How much of Apple Tone: 0 is the photo with Apple Tone off, 100 (the mark) Apple's rendering through the film, and anything between a mix of the two."),
        // Color
        "warmth": Entry(
            text: "White balance, blue (−) to amber (+). On a RAW it changes the develop's colour temperature (about 40 K a step), the same as setting white balance in camera.",
            film: "White balance of the light before it reaches the film (about 40 K a step on a RAW): warmer or cooler light, which the film then renders in its own colours."),
        "tint": Entry(text: "White balance, green (−) to magenta (+): corrects fluorescent and LED casts, or adds one on purpose."),
        "saturation": Entry(
            text: "More or less colour everywhere. −100 is black and white.",
            film: "More or less colour in the film's dyes. More works like richer dyes: colours get deeper and a little darker, not brighter. Less pulls them toward grey."),
        "vibrance": Entry(text: "More or less colour, mostly in the muted colours, gentler than Saturation on colours that are already strong and on skin."),
        "mono": Entry(text: "Black and white, mixed a little more red-sensitive than the eye (skin lighter, foliage darker). Under a film look the stock tones it (Noir is cold). The Mixer keeps working, like coloured filters on the lens."),
        "colorMixer": Entry(text: "Adjust individual colours without touching greys. Bands gives 8 classic colour families with Hue, Saturation and Luminance sliders together (double-tap a swatch to reset that band). Wheel lets you pick up to 6 exact colours on the colour wheel or straight from the photo with Pick, and tune Range from surgical to broad. Tap the eye icon to desaturate untouched areas and see which pixels are affected."),
        "mixerBands": Entry(text: "Pick a colour family (red, orange, yellow, green, aqua, blue, purple, magenta), then change Hue, Saturation and Luminance together. Double-tap a swatch to reset just that band; a dot marks bands you've changed. Greys are never touched."),
        "mixerChannel": Entry(text: "Hue shifts the colour toward its neighbours, Saturation makes it richer or greyer, and Luminance makes it lighter or darker. Range (in Wheel mode) sets how tightly or broadly surrounding hues and saturations are matched."),
        "crossover": Entry(text: "The look's own colour split between highlights and shadows (warm over cool, for most), strongest in the midtones and gone at black and white. −100 removes it, +100 doubles it."),
        "gradeZone": Entry(text: "Pick which tone range to tint: Shadows (darks), Midtones (most of the frame), or Highlights (brights). Each keeps its own hue and strength."),
        "gradeShadowHue": Entry(text: "The colour of the shadows' tint, as a hue: 0° red, 60° yellow, 120° green, 180° cyan, 240° blue, 300° magenta. Shadows Tint sets how much."),
        "gradeShadowAmount": Entry(text: "How strong the shadows' tint is. It changes colour, not brightness, and fades out toward the midtones."),
        "gradeMidHue": Entry(text: "The colour of the midtones' tint, as a hue."),
        "gradeMidAmount": Entry(text: "How strong the midtones' tint is (gentler than the other two at the same number, since it covers most of the photo)."),
        "gradeHighlightHue": Entry(text: "The colour of the highlights' tint, as a hue."),
        "gradeHighlightAmount": Entry(text: "How strong the highlights' tint is. It fades out toward the midtones and leaves pure white white."),
        // Texture
        "grain": Entry(
            text: "Adds film-like grain over the photo. Shown on Chromagraph's scale (0–5).",
            film: "How strong the film's grain is, on Chromagraph's scale (0–5; 1.25 is the look as designed). It lives in the negative, so it's strongest in the midtones, fades into deep blacks and bright whites, and stays neutral on greys."),
        "grainSize": Entry(
            text: "How big the grain is, relative to the picture (1.00× is the default). Bigger reads like a faster film; its strength stays the same.",
            film: "How big the grain is, as a share of the picture (1.00× is the look's: about a pixel across at 2880 px, like Chromagraph's). Bigger grain is also a little stronger (about 1.4× at 3.00×); below 1.00× it can't get finer than a pixel, so it gets weaker instead."),
        "grainTexture": Entry(
            text: "Multi-scale organic clumping (0–100, inspired by Snapseed's Grain Texture). At 0, grain is uniform single-scale; turning it up blends coarser silver-halide clumps for a rougher analog feel."),
        "grainBlur": Entry(
            text: "Pre-grain optical film softening (0–100, inspired by Snapseed's Grain Blur). Gently softens crisp digital edges right before grain is added, leaving the grain itself sharp."),
        "grainHeader": Entry(
            text: "Switch between Snapseed (crisp band-pass Laplacian-of-Gaussian emulsion grain) and Chromagraph (classic Gaussian-convolved organic grain), or turn on Pixel Size for 1-pixel grain at any export size."),
        "pixelGrain": Entry(text: "One-pixel grain at any size, like Chromagraph's Force Pixel Size Grain: crisp and digital-looking, the same at every export size. Grain Size, Texture, and Blur then do nothing."),
        "halation": Entry(text: "The red glow film gets around bright lights and bright edges, from light bouncing off the back of the film. 50 is the look as designed, 0 none, 100 twice as strong."),
        "glow": Entry(text: "Soft optical diffusion (Snapseed Glamour Glow / Pro-Mist filter): adds a dreamy highlight halo and velvety micro-contrast without washing out blacks."),
        "glowWarmth": Entry(text: "Shifts the optical glow tint from cool moonlight (−) to warm golden hour (+)."),
        "glowSaturation": Entry(text: "Boosts (+) or mutes (−) the color saturation inside the glow halo."),
        "focusHeader": Entry(text: "Tap or drag anywhere on the photo to rack focus onto that depth plane. Tap Auto Focus to lock onto the main subject automatically, or Map to preview the sharp focal plane in amber."),
        "focusBlur": Entry(text: "Adds optical shallow depth of field (f/16 to f/1.4) using the photo's depth map, keeping the focal plane crisp and blurring foreground and background cleanly without halos."),
        "focusDepth": Entry(text: "Shifts the sharp focal plane smoothly from far background (0) to closest foreground (100). Tapping the photo sets this automatically."),
        "focusRange": Entry(text: "Sets how wide the sharp zone is around the focal plane: lower values give a razor-thin macro slice, higher values keep more of the scene crisp."),
        "maskBlur": Entry(text: "Adds optical lens blur (f/16 to f/1.4) strictly inside this mask without edge halos — ideal on a background, depth, radial, or brushed mask."),
        "structure": Entry(text: "Mid-size local contrast: + brings out texture (stone, fabric, skin), − softens it for a gentler look."),
        "sharpen": Entry(text: "Sharpens fine edges, on brightness only so no colour fringes. A little goes a long way; film looks rarely need it."),
        "dehaze": Entry(text: "+ cuts through haze: broad local contrast, deeper blacks and a little more colour, so distant things come forward. − adds a pale blue-grey haze."),
        "vignette": Entry(text: "Darkens (+) or lightens (−) the corners and edges, drawing the eye to the middle."),
        "rawNR": Entry(text: "Noise reduction in the RAW develop: more smooths sensor noise (and some fine detail), less keeps both. Film looks start at 50 or more, since the film's contrast shows noise."),
        // Film tool
        "printerWarm": Entry(text: "Printer lights, warm/cool: like a lab timing a print, up to 2 printer points. The cast is strongest in the midtones and gone at black and white, so it reads as film colour, not a filter."),
        "printerMagenta": Entry(text: "Printer lights, magenta/green: the lab's other correction, for green fluorescent casts or a magenta push."),
        "push": Entry(text: "Push (+) or pull (−) processing, up to 2 stops: developing the negative longer or shorter. Push is contrastier, with deeper blacks, brighter highlights and coarser grain; pull is softer and flatter. Mid-grey stays put."),
        "flash": Entry(text: "Flashing: a small, even exposure of the negative before the shot, an old cinematographer's trick. It opens up and softens the deepest shadows without touching the midtones."),
        "silver": Entry(text: "Silver retention, or bleach bypass: silver left in the print. Colours drain toward grey, shadows get denser and contrast goes up, for a gritty, metallic look."),
        "grainColor": Entry(text: "How coloured the grain is: −100 pure monochrome, 0 the look's own, +100 strongly coloured, as if each dye layer had its own grain."),
        "halationSize": Entry(text: "How far the halation glow spreads (1.00× is the look's): smaller is a tight rim on edges, bigger a wide bloom around lights."),
        "halationColor": Entry(text: "The glow's colour: −100 pure red, 0 the look's own, +100 a warm white bloom, like a diffusion filter."),
        // Mask tool
        "maskTypes": Entry(
            text: "Use Select to tap or box any wall, road, or object, or pick Sky, People, Foreground, Background, Depth (slice near vs. far), Radial, Linear, or Brush."),
        "maskLighting": Entry(
            text: "Adjust Light (Exposure, Highlights, Shadows, Black Point), a full RGB/channel Tone Curve, Color, or Detail (Contrast, Structure, Dehaze, Blur) strictly inside the active mask. Dragging a slider hides the red overlay automatically.",
            film: "Light, Black Point and Warmth act on linear RAW scene light before the film prints it, so darkening bright skies recovers real detail and deepening Black Point creates rich film blacks inside just that mask. Detail includes halo-free optical Blur."),
        "maskRefine": Entry(
            text: "Add or Subtract with Tap (click/swipe surfaces + All Similar), Box (rough square that tightens or grows to fit), Lasso (freehand arch/shape snap), or Edge Aware Brush. Depth masks also tune Near, Far, and Falloff."),
        "maskEngines": Entry(
            text: "Tap the Engine/ML pill to switch between SAM 2.1 Tiny (CoreML), Apple Vision Instances, and Classic Edge, download/delete ML models on demand, or toggle GPU Edge-Preserve Upsampling."),
    ]

    /// Help items shown when tapping ⓘ inside the Mask tool.
    static let maskControls: [(id: String, name: String)] = [
        ("maskTypes", "Smart, Depth & Gradient Masks"),
        ("maskLighting", "Local Lighting & Colour"),
        ("maskRefine", "Refine (Tap, Box, Lasso, Brush & Depth)"),
        ("maskEngines", "Mask Engines & On-Device ML"),
    ]

    /// How a tab's controls work together.
    static func together(_ tab: String, isFilm: Bool) -> String? {
        switch tab {
        case "exposure":
            return isFilm ? "Set Exposure first, then shape the tones. Because the film rolls off, you can go further than on a digital develop before anything looks clipped." : nil
        case "brilliance":
            return "Use Brilliance for a quick one-slider lift of dark areas with protected highlights, then refine individual regions with Shadow/Highlight or Curve."
        case "contrast":
            return isFilm
                ? "Contrast sets how steep, Pivot where it turns. Put the pivot on what should stay the same (a face, the sky) and Contrast moves everything else around it. Fade (its own tab) lifts the blacks on top."
                : "Contrast shapes the midtones; Fade then lifts the blacks. Contrast for punch, Fade for a matte finish."
        case "shadowHighlight":
            return isFilm
                ? "Both change the light before the film, so the film's own curve and colours still apply: it looks like more or less light, not an edit. Highlights + with Shadows − is a harder picture; Highlights − with Shadows + a flatter one."
                : "Highlights − and Shadows + together tame a contrasty scene; set the end points afterwards with Whites and Blacks."
        case "whitesBlacks":
            return "Whites and Blacks set where the tone scale ends, after everything else. Set them last."
        case "curveLights", "curveDarks", "toneCurve":
            return "Add a point in the shadows and pull down, and another in the highlights and pull up, for a classic S-curve. Lift the bottom-left endpoint for matte blacks, or edit Red, Green and Blue channels separately for colour toning. Watch the top corner triangles for shadow and highlight clipping."
        case "local":
            return isFilm
                ? "Apple Tone on prints the photo as the viewfinder showed it, the iPhone's lift of shade and hold on skies included; Amount sets how much of that lift. Shadows and Highlights (Tone) work on top of it; for a sky that still prints white, add Highlight Recovery or Sky Exposure."
                : "Apple Tone is the Camera app's own way of evening out light and shade, in the RAW develop. Shadows and Highlights (Tone) then work on top of it, so with more Apple Tone you need less of them."
        case "recovery":
            return "Highlight Recovery compresses every bright area evenly. For just the sky, Sky Exposure (Tone → Sky) darkens it before the film. Together: some Recovery for the whole picture, then Sky Exposure − for a dramatic sky. Highlights − darkens nearly the whole picture instead."
        case "light":
            return isFilm
                ? "People lifts the people, Foreground everything below the sky, both before the film, so the sky keeps its colour and clouds. For a backlit scene try a little Foreground and a little more People; Sky (the next tab) then changes the sky on its own."
                : "People lifts the people, Foreground everything that isn't sky, both before Shadows, Highlights and the curve. For a backlit scene try a little Foreground and a little more People; Sky (the next tab) then changes the sky on its own."
        case "sky":
            return isFilm
                ? "Sky Exposure changes the sky's light before the film, like a graduated ND filter, so darkening a bright sky brings its clouds back instead of turning white into grey. Sky Saturation applies after the film. Highlight Recovery (Tone) does the same for every bright area at once."
                : "Both apply only where the sky is, on top of the rest of the edit: a darker, deeper sky, or a lighter, softer one."
        case "balance":
            return "Warmth and Tint together set white balance: Warmth for daylight vs. tungsten, Tint for green vs. magenta casts. Set them before colour grading."
        case "saturation":
            return isFilm
                ? "Saturation works inside the film's dyes (richer is darker); for a gentler boost on muted colours only, use Vibrance (next tab). B&W turns the whole picture black and white, and the Mixer then acts like coloured lens filters."
                : "Saturation changes every colour; for a gentler boost on muted colours only, use Vibrance (next tab). B&W turns the photo black and white, and the Mixer then acts like coloured lens filters."
        case "vibrance":
            return "Vibrance boosts or dials back muted colours while keeping skin tones and already-rich colours natural. Pair it with Saturation for broader colour shifts."
        case "crossover":
            return "Crossover belongs to the look: the stock's own split between highlight and shadow colour. Printer Lights (Film tool) shift the whole print warmer or cooler on top."
        case "mixer":
            return "Tap Pick and drag across the photo to target any colour (selects the matching band in Bands, or pins an exact custom colour in Wheel). Toggle the eye button to show only the affected colours while tuning Range. In B&W, Luminance works like a coloured lens filter: darken Blue for dramatic skies, lighten Orange for brighter skin."
        case "gradeShadows", "gradeMids", "gradeHighlights", "tinting":
            return "Each zone adds a colour tint without shifting brightness. Classic pairs: teal shadows (≈190°) with warm highlights (≈40°). They apply after the look, so keep them subtle on looks that already have a cast."
        case "grain":
            return isFilm
                ? "Switch between Snapseed and Chromagraph grain styles, or enable Pixel Size for crisp 1-pixel grain. Grain sets strength, Grain Size the size, Texture adds clumping, and Blur softens edges. Film → Silver adds Grain Colour."
                : "Switch between Snapseed and Chromagraph grain styles, or enable Pixel Size for crisp 1-pixel grain. Grain sets strength, Grain Size the size, Texture adds clumping, and Blur softens edges."
        case "focus":
            return "Tap or drag on the photo to lock focus onto any object, then dial Focus Blur toward f/1.4 for creamy bokeh. Use Focus Range to widen or tighten what stays sharp, and toggle Map to inspect the focal plane."
        case "halation":
            return "Strength sets how bright the glow is around lights. Shape its spread and colour in Film → Halation (+ More)."
        case "detail":
            return "Structure works on mid-size texture, Sharpening on the finest edges. Structure for character, Sharpening sparingly at the end."
        case "dehaze":
            return "Dehaze works on the whole picture; for just the sky, use Tone → Sky."
        case "noise":
            return "Noise Reduction cleans the sensor's noise in the RAW develop, before any grain is added: clean it here, then add the film's grain back in Grain."
        case "fade":
            return "Fade lifts the blacks after everything else, for a matte print. Film looks are known for their dense blacks, so use it lightly."
        case "printer":
            return "Warm/Cool and Magenta/Green are the two axes of a lab's colour timing; together they move the print's colour in any direction, mostly in the midtones."
        case "process":
            return "Push and Flashing pull the shadows opposite ways: push deepens them, flashing opens them up. Pushed and flashed gives punchy midtones with soft, open shadows."
        case "silver":
            return "Silver Retention changes the print's colour and contrast, Grain Colour the grain's. A bleach bypass usually pairs silver with monochrome grain (Grain Colour −)."
        case "halationShape":
            return "Size and Colour shape the glow; its strength is Texture → Halation. A wide, warm-white bloom reads as a diffusion filter, a tight red rim as classic film halation."
        case "mask":
            return "Stack multiple masks for complex light — for example, a Sky mask pulled down −1.5 EV plus a soft Radial or People lift. Tap the eye button on the photo anytime to inspect the red mask overlay."
        default:
            return nil
        }
    }
}

/// The ⓘ card for one tab: each control's explanation, then how they work together.
struct ControlHelpSheet: View {
    let title: String
    let tabID: String
    /// (id, name) of each control in the tab.
    let controls: [(id: String, name: String)]
    let isFilm: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(controls, id: \.id) { control in
                    if let entry = EditorHelp.controls[control.id] {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(control.name).font(.headline)
                            Text(entry.text(isFilm: isFilm)).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
                if let together = EditorHelp.together(tabID, isFilm: isFilm) {
                    Section("How they work together") {
                        Text(together).font(.subheadline)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }
}
