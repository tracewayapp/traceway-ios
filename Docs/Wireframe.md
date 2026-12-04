# Wireframe session replay

How the iOS SDK records the screen for session replay. The Android and
Flutter SDKs document theirs under the same headings in `docs/wireframe.md`.

## Overview

With `screenCapture` on (the default) the SDK records the screen as a wireframe: when
something on screen may have changed, at most `fps` times a second (5 by
default, at most 5), it walks the app's windows on the main thread and turns
what they show into an HTML document. What changes
from one frame to the next becomes an rrweb mutation, so the dashboard
replays an iOS session with the same rrweb player as a browser session.

The replay is a wireframe only: no screenshot of a window and no video is
ever recorded. The only pixels in a recording are the shapes of SF Symbols
and template images, and, when the images policy allows it, the bitmaps that
image views show (see [Images](#images)).

| File (`Sources/Traceway/`) | Type | Role |
|---|---|---|
| `Wireframe/WireframeRecorder.swift` | `WireframeRecorder`, `WireframeFrame`, `WireframePointer` | timer, frame ring, touches, clip to rrweb events |
| `Wireframe/WireframeRoots.swift` | `WireframeRoots` | the windows to record and the one frames are measured in |
| `Wireframe/WireframeCapture.swift` | `WireframeCapture` | tree walk and the per-kind converters |
| `Wireframe/WireframeSwiftUICapture.swift` | extension of `WireframeCapture` | SwiftUI text, drawings and image layers |
| `Wireframe/VNode.swift` | `VNode`, `serializeDocument`, `wireframeCss` | node model, document skeleton, shared stylesheet |
| `Wireframe/WireframeCSS.swift` | `WireframeCSS`, `WireframeAffine`, `WireframeRect` | inline style builders and geometry |
| `Wireframe/WireframeDiff.swift` | `diffScreens` | the rrweb mutation between two frames |
| `Wireframe/WireframeGlyphs.swift` | `WireframeGlyphs`, `MaskPNG` | icon shapes as PNG mask rules |
| `Wireframe/WireframeImages.swift` | `WireframeImages`, `WireframeImageEncoding` | pictures of image views |
| `Replay/ReplaySource.swift` | `ReplaySource`, `SessionRecordingPayload` | what the replay controller needs from a recorder |
| `Replay/ReplayController.swift` | `ReplayController` | replay mode, clips and segments |
| `Replay/RecordingsTransport.swift` | `RecordingsTransport`, `RecordingSegment` | upload to `/api/recordings` |
| `Replay/CollectionBudget.swift` | `CollectionBudget` | per-session bytes, events and image bytes |
| `Replay/TracewayMask.swift` | `TracewayMaskMode` | blank and blur masks |
| `Internal/NetworkState.swift` | `NetworkState` | whether the connection is unmetered |
| `Wireframe/WireframeReactNative.swift`, `WireframeReactNativeCapture.swift` | `ReactNativeRole`, `ReactNativeContour`, `ReactNativeCorners`, extension of `WireframeCapture` | React Native's views: text, borders drawn as images, corners that differ |
| `Replay/TracewayReplay.swift` | `TracewayReplay`, `ReplayEngine` | the recorder and its uploads without a client (React Native) |
| `Replay/ScreenClaim.swift` | `ScreenClaim` | one recorder per process |

## Pipeline

pace → roots → walk → convert → VNodes (stable ids, shared unchanged
subtrees) → CSS → diff → rrweb events

0. **Pace** (`CapturePacer`, the same rules on every Traceway mobile SDK):
   the capture queue (`app.traceway.capture`) ticks every 200 ms. A tick
   captures only when the screen may have changed since the last capture:
   Core Animation looked up an action for a layer property, a layer asked
   for layout or drawing (`ScreenChangeHooks`), a touch, the keyboard or a
   screen appearing, a scroll view or animation under way at the last
   capture, or a last capture that differed from the one before (so a scroll
   always ends with a capture of where it stopped). At most `fps` (1–5)
   captures a second, never queued: a tick while a capture is under way is
   dropped. A capture whose own work (the read and the capture queue's
   part) is still under way at the next tick doubles the interval, down to
   1 a second; the time a capture waits for a busy main thread to be about
   to wait does not count. A main-thread read over 8 ms is one step down
   only (to at most twice the base interval, never the floor); each capture
   that keeps up halves the way back. The reads may use at most 100 ms of
   any second (the time bank). Settle captures come at the next tick the
   bank allows, whatever the interval but at most 5 a second: 300 ms after
   the last keystroke, when the scroll views a capture saw moving have all
   come to rest, and when a screen appears or the keyboard is done moving
   (then at once, when the main run loop is next about to wait). The read itself, steps 1 to 5, is the capture's one main-thread
   part: it runs when the main run loop is about to wait, after the app's UI
   work and Core Animation's commit; keeping the frame runs on the capture
   queue, the diff and serialisation when a clip is assembled, on the
   replay queue. Session events carry the median capture rate
   (`traceway.replay.capture_rate`) and the dropped ticks
   (`traceway.replay.dropped_captures`); the debug log reports the capture
   time on the main thread and in all every 100 captures.
1. **Roots**: `WireframeRoots.visibleWindows()` takes the windows of the
   foreground scene (active, else inactive), drops hidden, transparent,
   zero-width and keyboard windows, and sorts them by window level, then by
   order. Frames are in the coordinate space of the key window (else the
   first normal-level one).
2. **Walk**: `visit` goes through each window's views and the layers no view
   owns, in paint order, reading presentation layers (so animations are
   recorded). Hidden views, opacity below 0.01 and anything outside the clips
   above are left out. At most 3,000 nodes and 128 levels deep.
3. **Convert**: each kind of view has a converter (below). Layout-only views
   get no node: they are folded into the geometry of their children. Only
   views that paint, clip, fade, scroll or draw themselves become nodes, so
   nodes nest the way they paint and CSS clips, rounds and fades their
   content as Core Animation does.
4. **VNodes**: a view keeps its node id from frame to frame (an id stored on
   the object), and a node that did not change is the previous frame's very
   object. An unchanged frame is the same object as the last one and is not
   kept; a diff skips every shared subtree.
5. **CSS**: geometry is inline (`left`/`top`/`width`/`height`, or a
   `transform: matrix(...)` with `transform-origin: 0 0`), lengths rounded to
   0.1 px, borders as inset box shadows. Classes come from the shared
   stylesheet.
6. **Diff**: `diffScreens` compares two frames: changed attributes (removed
   ones as `null`), changed texts, and children reordered by their longest
   increasing run; added nodes parent first, siblings last to first.
7. **rrweb events**: a clip is a Meta event, a FullSnapshot, the mutations
   and pointer events in time order, and a trailing `traceway.end` custom
   event.

## Node ids

| Id | Node |
|---|---|
| 1 | document |
| 2 | doctype |
| 3 | `html` |
| 4 | `head` |
| 5 | `meta charset` |
| 6 | `style` with `wireframeCss` |
| 7 | `body` |
| 8 | the screen, `div#tw` |
| 9, 10 | the away screen's text box and text ("App in the background") |
| 12, 14 | the keyboard box and its text "Keyboard" (13 is reserved for a label box) |
| 16 | the first captured node; every view's id is 16 or more |

## Stylesheet

`wireframeCss` (in `VNode.swift`) is byte for byte the stylesheet of the
Android and Flutter SDKs; `WireframeStylesheetTests` compares it with the
shared copy in `Tests/TracewayTests/Resources/wireframe.css`. Change it only
together with every copy. Its classes:

| Class | Meaning |
|---|---|
| `#tw` | the screen |
| `.t` | text (wraps) |
| `.n` | one line (no wrap, flex-aligned) |
| `.e` | a line cut with an ellipsis |
| `.k` | text inside a field |
| `.im` | image placeholder: a gray box with two diagonals |
| `.ic` | an icon: a rounded square in `currentColor`, or a glyph's shape |
| `.cp` | a view that draws itself: a dashed outline |
| `.mk` | masked area (unused on iOS) |
| `.sk`, `.sk.sm` | SwiftUI text without accessibility: bars where its lines are |
| `.pv` | a native view placeholder with its label |

The body font in the stylesheet is Roboto; iOS sets Apple's system font
stack inline on the screen node: `font-family:-apple-system,
BlinkMacSystemFont,"SF Pro Text","Helvetica Neue",Helvetica,Arial,sans-serif`.

Icon glyphs (`.ic.g<N>::before{...}`) and pictures (`.im.p<N>{...}`) are
rules of their own, each in a `style` node at the top of the screen node.

## What each kind of view becomes

The converters inside `WireframeCapture` use the same names as the other
SDKs'.

| Converter | Views | Result |
|---|---|---|
| `text` | `UILabel` | font size, weight, italic, monospace, color, alignment, RTL; one line `t n`, cut `t n e`, wrapped `t`; attributed runs as up to 50 `<span>`s (color, background, underline, strikethrough, links) |
| `field` | `UITextField`, `UITextView` | border style, placeholder in its color, typed text masked, secure text as bullets, text and editing rects, side views |
| `image` | `UIImageView` | symbols and template images as their shape (`.ic` + glyph, tinted; palette and multicolor symbols in their colors); a stretchable background with subviews as a box; any other image a picture or the `.im` placeholder; subviews kept over it |
| `toggle` | `UISwitch` | track and knob from `isOn` and tint colors, iOS 26's wider track |
| `slider` | `UISlider` | track rect split at the thumb, thumb |
| `progress` | `UIProgressView`, `UIActivityIndicatorView` | a bar of `progress`%; a dotted ring |
| `segmented` | `UISegmentedControl` | track, raised selected segment, titles or icons, up to 20 segments |
| `nativePlaceholder` | `WKWebView`, `SFSafariViewController`, `MKMapView`, `AVPlayerLayer`, `AVCaptureVideoPreviewLayer`, Metal, SceneKit, SpriteKit, `PDFView`, remote views | `.pv` with "Web view", "Map", "Video", "Camera", "Native view" or "Document" |
| `customDrawing` | app views that override `draw(_:)` | a dashed `.cp` outline |
| `keyboard` | the system keyboard | a neutral box with "Keyboard" (ids 12–14) |
| `group` | any other view | its box (background, corners, border, shadow, opacity, clip, gradient or shape layer class), or folded into its children |
| `scroll` | `UIScrollView` and any view with shifted bounds | a content node moved by `left`/`top` inside the clip |
| `stepper` | `UIStepper` | track, minus and plus, faded at the limits |
| `pageControl` | `UIPageControl` | 7 px dots, the current one in its tint |
| `visualEffect` | `UIVisualEffectView` | blur as a tinted `backdrop-filter`; Liquid Glass as a lighter frost with a rim |
| `glass` | iOS 26 `CASDFElementLayer` | a frosted shape, a capsule up to 80 pt, else 26 px corners |
| `swiftUIText`, `swiftUIDrawing` | SwiftUI text layers and drawing views | text from accessibility, else `.sk` bars |

Layers no view owns: `CAGradientLayer` (axial, radial, conic), `CAShapeLayer`
(bounding box, round when not a rectangle, stroke as inset shadow),
`CATextLayer` (text), image layers (small see-through ones as a gray glyph,
others a picture or the placeholder). Layers with a `dest` compositing filter
cut out and are not painted. A window dim (`UIDimmingView`) is a plain view
with a translucent background and converts as a `group`.

## React Native

React Native (the Fabric renderer; its sources were read from 0.76 to 0.88)
puts real UIViews on screen, so most of an app converts as UIKit. What its
views draw outside UIKit's properties is read by class name, the way
`ClassInfo` knows SwiftUI's classes, without importing React Native. A view
of another app that happens to have such a layer is not touched: the rules
below apply to `RCTViewComponentView` and its subclasses only.

| React Native | Views and layers | Result |
|---|---|---|
| `<Text>` | `RCTParagraphComponentView` draws its string in the `drawRect:` of a private child, `RCTParagraphTextView` | the string from the paragraph's `attributedText`: font size, weight, italic, color, letter spacing, line height and alignment of its first run, the other runs as up to 50 `<span>`s; one line `t n`, more `t`; the drawing child is left out. From 0.87 the text sits inside padding and border (the child's `drawingFrame`); before, it takes the paragraph's box |
| `<View>` background, uniform border and radius, `overflow: 'hidden'` | on the view's own layer when Core Animation can draw them | a `group` box, as for any view |
| `<View>` with a border behind its content (a visible border without `overflow: 'hidden'`), or sides or corners that differ | background in a sublayer at `zPosition` -1024, the border as an image in the `contents` of a sublayer at -1023 | the background box with its radius; the border as inset shadows in the width and color of each side, read from the image (at most 512 px a side, once per image) |
| corners that differ | a `CAShapeLayer` mask on the background layer, and on the view when it clips | `border-radius` per corner, from the ends of the path's arcs |
| `boxShadow` | a sublayer that is only its shadow, under an even-odd mask | `box-shadow` with its blur, offset and spread; an inset shadow as `inset` with its blur |
| `filter: brightness()` | a gray sublayer with the `multiplyBlendMode` compositing filter | the same gray with `mix-blend-mode:multiply` |
| `<Image>` | `RCTImageComponentView` holds a `UIImageView` (`RCTUIImageViewAnimated`) | `image`; with `tintColor` the image is a template and keeps its shape |
| `<TextInput>` | `RCTUITextField` (a `UITextField`) or `RCTUITextView` (a `UITextView`) | `field`; the placeholder of an empty multiline input is the label `RCTUITextView` keeps among its subviews |
| `<ScrollView>`, `<Switch>`, `<Modal>`, `<ActivityIndicator>` | `UIScrollView`, `UISwitch`, a presented view controller, `UIActivityIndicatorView` | `scroll`, `toggle`, the windows' walk, `progress` |
| the root | `RCTSurfaceHostingView`, `RCTSurfaceHostingProxyRootView` | plain views: their names hold `HostingView`, and they are not SwiftUI hosting views (no accessibility read) |

- **Masks**: React Native sets a component's `testID` as the
  `accessibilityIdentifier` of its view (for `<Image>` and `<TextInput>`, of
  the inner image view or field), so `testID="traceway-mask"` and
  `testID="traceway-blank"` mask like the identifiers do in UIKit.
- **Taps**: a tap on a `<Text>` reports the paragraph with its string, and
  the `testID` of the pressable around it as the id.
- **Safety**: `attributedText` and `drawingFrame` are read only from an
  object that answers their selectors. A React Native without them keeps the
  dashed outline for its text; nothing raises.
- **Not recorded**: the dashes of a dashed or dotted border (it is solid,
  and a side whose middle falls in a gap has none), the offset and spread of
  an inset `boxShadow`, the radius of an `outline`, the rounding of an
  `<Image>` whose corners differ, `blur` and the other filters React Native
  draws through SwiftUI (0.88), truncation (`numberOfLines`: a long text is
  not cut in the replay) and the padding of a `<Text>` before 0.87. Each
  frame of an animated image is a picture of its own (or the placeholder),
  within the picture limits.

## Images

Whether the pictures image views show are recorded is the effective images
policy: the lower of the remote setting `replay.images` (`off`, `wifi` or
`always`, default `wifi`) and the option `TracewayOptions.replayImages`
(default `.always`). Without replay (`screenCapture: false`, a plan with
`limits.replay = off`) it is `off`.

- **`wifi`** means unmetered: `NWPathMonitor` reports a satisfied path that
  is neither expensive (cellular, personal hotspot) nor constrained (Low Data
  Mode). Until the first path arrives the connection counts as metered.
- The policy is **decided at capture time**: a frame captured on Wi-Fi keeps
  its pictures; frames captured while the policy does not allow pictures
  draw the `.im` placeholder and carry no picture rule.
- **What is captured**: `UIImageView.image` (the highlighted image when
  highlighted) and the contents of image layers (SwiftUI `Image`,
  `ImageLayer`) that are not icons. Never a screenshot. Never under a blank
  or blur mask. Symbols and template images stay glyphs.
- **Encoding** (`WireframeImageEncoding`): the bitmap is drawn alone with
  `UIGraphicsImageRenderer` at its displayed size × 1 (one pixel per
  point), never more pixels than it has. An opaque picture is a JPEG at
  quality 0.45, the longest side at most 384; one with see-through pixels is
  always a PNG (a JPEG would replay it as a black or white box), the longest
  side at most 192. An encoding over 48 KiB is tried once more at half size,
  then dropped.
  Encoding runs off the main thread: the first frame shows the placeholder,
  a later one the picture.
- **DOM**: one `style` node per picture in the screen node,
  `.im.p<N>{background:url(data:image/jpeg;base64,…) center/cover no-repeat}`;
  the image node gets `class="im p<N>"` and an inline `background-size` /
  `background-position` for its content mode (`contain` for aspect fit,
  `100% 100%` for scale to fill, its own size and offset for the others;
  aspect fill uses the rule's `cover`).
- **Dedup and limits**: a picture is found again by its bitmap (the
  `UIImage`, or the layer and its contents) and displayed size, so the same
  photo in many cells shares one style rule. At most 128 pictures are held; a new
  one past that evicts the one shown longest ago (never one on the frame
  being captured), whose rule leaves the page. A rule lingers 30 s after its
  picture left the screen.
- **Budget**: at most 4 MiB of encoded image data per session, counted in
  `CollectionBudget` and saved with the replay budget; past it, pictures stay
  placeholders. What counts are the pictures that leave the device: a
  picture is counted once per session, when the first segment that carries
  it is admitted for upload (where the segment's bytes are counted against
  the session's 50 MiB), not when it is encoded. A segment that is dropped
  or refused, and a frame that leaves the ring unsent, count nothing. A clip
  carries a picture that is not counted yet only while it still fits the
  allowance; one that does not is left out of the clip, and its node draws
  the placeholder. New pictures are encoded only while the session has
  allowance left. A new session encodes and counts its pictures again.
  Each independently playable clip or segment also allows 128 KiB of serialized
  raster data URLs, including PNG glyph masks. Their UTF-8 byte count includes
  the prefix, base64 data and repeated appearances in snapshots and mutations.
  A frame holds the rules of every picture and glyph that still lingers; a
  clip carries only those its frames show (`ClipRasters`): its first frame's,
  then each rule when a frame first shows it, kept while the frames hold it, and
  sent again when it changes. A streamed segment that would pass the
  allowance ends at that frame and the next one starts there
  (`ReplaySource.rasterCuts`, at most 15 cuts per window, only where the new
  segment's first frame fits). An over-budget clip that is left uses the base
  wireframe styles throughout, preserving its layout, text, masked
  placeholders, timing and input events.
- **Reported**: session events carry `traceway.replay.images` (the policy at
  session start) and `traceway.replay.image_bytes`.

## Privacy

- `tracewayMask = .blank(color:)`: a box of that color; nothing inside
  is recorded.
- `.blur`: layout kept, text replaced by `*` (whitespace kept), images as
  placeholders, symbols not drawn.
- An `accessibilityIdentifier` of `traceway-mask` masks a UIKit view like
  `.blur`, `traceway-blank` like `.blank()` (black); neither is reported as an
  id in taps.
- SwiftUI's `.tracewayMask()` puts a marker view over its content;
  text and images inside the marker's rectangle are masked the same way.
  The rectangle is placed like the content, through the presentation layers,
  and also where the marker's own frame says: while an animation moves the
  content (a push, a pop, a sheet), both places are masked.
- Text typed into fields and editable text views is masked unless the
  setting `replay.maskAllInputs` is `false`; secure fields are always
  bullets. The keyboard is a neutral box, never its keys, and touches in a
  keyboard window are not recorded as pointer events.
- When `replay.maskAllInputs` goes from `false` to `true`, or `replay.images`
  to a stricter value (`always` to `wifi` or `off`, `wifi` to `off`), the
  recorder drops the frames and touches it holds and captures the screen
  again at once; the replay controller drops the clips still being assembled
  and the ones waiting in the recordings transport. A looser setting drops
  nothing.
- Masked text is also left out of recorded taps.

## Scrolling

A scroll view (and any view whose bounds origin is not zero) gets a content
node of its own with `left:-x;top:-y`: scrolling changes one attribute per
frame, not every child. The timer runs in the `.common` run loop mode, so it
keeps capturing while a finger drags a scroll view. Scroll indicators are left
out.

## Windows, dialogs and the keyboard

Every visible window is walked into the same screen node in level order, so
alerts, action sheets, sheets and popovers in their own windows paint over the
app as on the device. iOS 26 puts many views in `_UIMultiLayer` wrapper
layers and some subview layers beside their view's layer; both are followed.
The keyboard window is never walked: `keyboardWillChangeFrame` gives the
keyboard's frame, drawn as the "Keyboard" box (light `#d1d3d9`, dark
`#2c2c2e`). In the background the replay shows the away screen ("App in the
background", ids 9 and 10).

## Pointers

Touches reach the recorder from the swizzled `UIApplication.sendEvent`, before
the app handles them. All pointer events target the screen node (id 8):

| Touch | rrweb |
|---|---|
| down | MouseInteraction (source 2) TouchStart (7) |
| move | TouchMove (source 6) `positions`, at most one per 50 ms per finger |
| up | TouchEnd (9) |
| tap | TouchEnd (9) and Click (2) |
| cancel | TouchCancel (10) |

A pointer (iPad trackpad) uses MouseDown (1), MouseUp (0) and MouseMove
(source 1). A tap lifts within 10 points of where it went down and before
UIKit's long-press duration of 0.5 s; the `browser.user_action.click` record
and the rrweb Click use the same rule (`TapGesture`). The ring holds the last
4,000 pointer events.

## Clips and segments

`ReplayController` runs the recorder by the replay mode:

- `off`: not recording; frames are forgotten.
- `buffer` (default): the last `maxBufferFrames` frames stay on the device;
  a trigger or capture flushes a clip (the default exception trigger: the
  last 30 seconds).
- `stream` (a capture, a trigger asking for replay, `recordAllSessions`, a
  rule): the session leaves as consecutive segments of up to 10 s (shorter
  when the frame ring is), each starting where the last one ended.

Every clip and segment starts with a Meta event (`href`, `width`, `height` in
points) and a FullSnapshot with `initialOffset {0, 0}` of the screen as it
was then; a size change or the away screen starts a new pair. Clips are
assembled on a queue of their own and uploaded as
`{"segments":[{events, exceptionId?, sessionId?, segmentIndex?, startedAt?, endedAt?}]}`,
gzipped, to `/api/recordings`; an exception's clip carries its
`traceway.exception.id`.

## Limits

| Limit | Value |
|---|---|
| captures per second | `fps`, 1–5 (default 5; 0 or less is 5); only when the screen may have changed, slower when captures fall behind; a capture at once, whatever the pace, when a screen appears, typing pauses (300 ms) or a scroll comes to rest; a frame is kept only when the screen changed |
| main-thread time | at most 100 ms of capture reads in any second; a capture whose own work takes longer than its interval doubles the interval (down to 1 a second); a read over 8 ms is one step down (to at most twice the base interval); waiting for a busy main thread does not count |
| frame ring | `maxBufferFrames` (default 150) |
| nodes per frame / depth | 3,000 / 128 |
| rich text runs per label | 50 |
| glyphs per recorder | 300, at most 512 px a side; a rule lingers 10 s |
| pictures per recorder | 128, the one shown longest ago evicted first; a rule lingers 30 s |
| picture size | 384 px longest side (JPEG), 192 px with transparency (PNG), 48 KiB encoded |
| inline raster data per playable clip or segment | 128 KiB of serialized data URLs; a streamed segment ends early instead of passing it |
| image data per session | 4 MiB of pictures uploaded, each counted once |
| replay per session | 50 MiB and 10,000 rrweb events (`CollectionBudget`) |
| upload queue | 10 MiB, retries after 5 s, 30 s and 120 s |
| SwiftUI text | read at most once a second per hosting view, 400 elements, 200 texts |
| React Native border image | read at most 512 px a side (larger ones scaled down), once per image; 500 remembered |

## Testing

- `WireframeReactNativeTests.swift` (every platform): React Native's classes
  by name, the border read back from an image, the corners of a mask path.
  `ReactNativeWireframeViewTests.swift` (iOS Simulator): stand-ins with the
  class names, properties and layers of React Native's views, and what the
  wireframe makes of them.
- `TracewayReplayTests.swift` (every platform): the engine without a client,
  with a server in memory.
- `WireframeDiffTests.swift`, `WireframeCssTests.swift`,
  `WireframeRecorderTests.swift`, `WireframeGlyphsTests.swift` and
  `WireframeStylesheetTests.swift` (every platform): the diff replayed by a
  strict rrweb mirror, node serialization, CSS builders, the recorder's clips
  and pointers, glyph PNGs, the shared stylesheet and the fixed ids.
- `ReplayImagesTests.swift` (every platform): the images policy, encoding
  sizes, the picture rule and placements, the per-session allowance.
- `ReplayPictureBudgetTests.swift` (every platform): pictures are counted
  when a segment that carries them is uploaded, with the recorder, the
  controller and the budget as the SDK runs them.
- `UIKitWireframeTests.swift` (iOS Simulator): what each kind of view becomes,
  masks, scrolling, alerts, the keyboard, SwiftUI, and pictures (off and
  metered stay placeholders, `always` inlines a JPEG, masks stay placeholders,
  one picture per bitmap and size).
- `WireframeGalleryTests.swift` (iOS Simulator): real screens recorded by the
  real recorder while a driver taps, types, scrolls and navigates;
  `CI/wireframe/run.py` renders each checkpoint in rrweb-player and compares
  it with the app's own picture. See [CI/README.md](../CI/README.md).
