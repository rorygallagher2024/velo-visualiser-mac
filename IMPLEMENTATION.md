# Implementation notes

Working notes, not documentation. The reasoning behind the parts that look odd,
the measurements behind the numbers in the README, and the traps that already
cost a day so they do not cost another one.

## Layout

```
Sources/Velo/
  VeloApp.swift            SwiftUI app and app model
  ContentView.swift        window and control panel
  MetalCanvasView.swift    CAMetalLayer view, render thread, fullscreen, EDR
  Diagnostics.swift        the log at ~/Library/Logs/Velo.log
  Renderer/
    Renderer.swift         Metal 4 queue, allocators, argument tables, pacing
    Scene.swift            the VeloScene contract and shared shader preamble
    SceneCatalog.swift     the fixed list of visuals, and the buffer size
    BandEnergy.swift       shared low, mid, high fold, plus shader helpers
    ColumnBallistics.swift shared bar levels and gravity peak holds
    <one file per visual>
  Audio/
    AudioEngine.swift      device enumeration, AUHAL capture, vDSP analysis
```

Adding a visual is one file plus one line in `SceneCatalog`. Ten of the twelve
needed nothing else.

## Typography

Two families, shared with the Android app and bundled in `Resources/Fonts`
rather than expected on the system. **Satoshi** is the working typeface for
anything being read; **Clash Display** is the spectacle typeface and earns its
place only at size, since its character is in wide apertures and tight joins
that do not survive below about twenty points.

Weights run light on purpose. On black, at size, a regular weight reads as heavy
and a light weight reads as precise.

Registration happens twice on purpose. `ATSApplicationFontsPath` in the plist
covers a normally launched app, and `CTFontManagerRegisterFontURLs` covers a
binary run straight from the build directory, which has no bundle resources to
find. `Velo.custom` checks `NSFont(name:)` and falls back to the system face,
because `Font.custom` substitutes something arbitrary for a name it cannot
resolve and the failure is otherwise invisible.

Live numbers are monospaced regardless of family. A proportional digit set makes
a readout twitch sideways on every update, which is more distracting than the
numbers.

## The diagnostics overlay

`P`, or the toggle in the controls. Off by default: the canvas is meant to be
pure output and anything drawn over it lands in a capture.

`FrameStats` always collects and only prints when `VELO_STATS` is set. Appending
a few doubles per frame costs nothing next to a frame of rendering, and gating
collection on the environment would mean the overlay had no numbers to show.

It samples at 4 Hz for the overlay and reports at 0.5 Hz to stdout, from one set
of buffers. SwiftUI polls the snapshot on a timer rather than being pushed from
the render thread: driving a view hierarchy at 120 Hz spends more time laying
out text than rendering.

Two traps, both hit on the first attempt.

The stats reach the view through a plain reference box, not SwiftUI state. The
obvious route was a `@State` assigned from `makeNSView`, but that runs DURING a
view update, where SwiftUI discards the write. The overlay read a default
snapshot forever and showed a confident 0.0 fps, which looks exactly like a
working overlay reporting a dead renderer.

The level meter is in dB, not linear. Five linear blocks spend their whole scale
on the top few dB: music at a healthy -14 dBFS is 0.2 linear and lights exactly
one block, as does anything from -60 up to -14. It is now -60 to 0 dBFS on a
fixed scale, with the number shown next to the blocks.

The fields are chosen to separate faults that look identical from outside. A low
frame rate with the GPU idle is a stall, with the GPU busy it is fill cost, and
the pixel count says which. Hitches separate one long freeze from a drizzle of
short ones. The audio line exists because "not moving" and "not receiving
anything" are the same picture.

## Verifying a visual

`VELO_SELFTEST=1` renders every scene offscreen at a fixed 1920x1080 with a
known broadband signal in the ring, reads the pixels back, and reports what is
actually on them.

This exists because the previous check did not. Confirming that a shader
compiles and that the frame rate holds proves nothing about whether anything
was drawn: a scene that outputs pure black passes both, at an excellent frame
rate. One shipped that way, and the user found it rather than the check.

It also renders every scene twice, once fed signal and once fed silence, at
identical time values, and reports the mean difference. Animation cancels out,
so what is left is audio reactivity. That catches the failure "draws something"
cannot: a scene that renders happily and ignores the audio completely.

It cannot tell you a visual is ugly or subtly wrong. It can tell you it is
empty or deaf, which are the failures that had been slipping through.

## Measured cost

From the self test, so the resolution is fixed and stated. **Measure GPU cost
this way, not from a running window.** The earlier table in this file was taken
from `VELO_STATS` on a live window and was nonsense: the window got resized
mid-run, so the top of the table was measured at 8.1 Mpx and the bottom at
1.7 Mpx. `VELO_STATS` prints the pixel count on every line and it was ignored.
There was no thermal effect, which is what the note here used to claim.

At 1920x1080, 2.1 Mpx. Fragment cost scales with pixels, so multiply by about
3.9 for 8.1 Mpx and about 7 for 5K.

| Visual | GPU | Lit | Reacts |
|--------|-----|-----|--------|
| Spectrogram | 0.08 ms | 5% | 0.030 |
| Circular Spectrum | 0.09 ms | 12% | 0.077 |
| Spectrum Bars | 0.09 ms | 37% | 0.224 |
| Pocket LED | 0.10 ms | 47% | 0.132 |
| Laser Array | 0.11 ms | 100% | 0.406 |
| Tunnel | 0.13 ms | 2% | 0.002 |
| Waveform | 0.23 ms | 3% | 0.013 |
| Raw Oscilloscope | 0.29 ms | 0.1% | 0.004 |
| Waveform 3D Void | 0.34 ms | 23% | 0.086 |
| Spectrum Analyser | 0.49 ms | 23% | 0.217 |
| 3D LED | 0.54 ms | 37% | 0.099 |
| Waveform 3D | 0.63 ms | 87% | 0.109 |
| Phosphor Scope | 0.66 ms | 6% | 0.009 |
| Spectral Bloom | 0.81 ms | 100% | 0.202 |
| Aurora Drift | 1.49 ms | 100% | 0.491 |
| Nebula | 1.62 ms | 100% | 0.395 |
| Quicksilver | 1.82 ms | 100% | 0.118 |

Extrapolated to 5K fullscreen the heaviest is around 13 ms, against 8.3 ms at
120 Hz. A render scale control is the fix when that day comes;
`requestDrawableSize` already exists for it.

## Residency

**Metal 4 makes residency the app's job.** A buffer that is not in an
`MTLResidencySet` attached to the queue reads as zeros on the GPU. No error, no
validation warning, no clue.

The small per-frame buffers worked without one, which was luck rather than
correctness. The first larger buffer a scene allocated came back empty and the
scene rendered pure black. The renderer now builds one residency set covering
every buffer the shaders can read, after `prepare()` so scene allocations are
included.

Diagnosing this from the shader side is quick with the self test: probe one
quantity at a time by returning white where it is non-zero. `s.cols`, `s.write`
and the computed indices all came back white; the buffer read came back black,
which separates "wrong index" from "no data" in one run.

## The waveform family

`WaveHistory` is the data model for both Waveform and Waveform 3D, so the two
can never disagree about what the wave IS, only about how to stage it. Each
scene owns an instance rather than sharing one, which costs a rebuild of the
nine second history when you switch between them and buys no shared mutable
state.

Pass `headFraction`, never the integer head. The part-built column has to be
included as a fraction or the whole image jumps a column every 2.3 ms instead
of sliding, which reads as judder that no amount of shader antialiasing hides.
The flat Waveform shipped with that wrong for one commit.

Waveform 3D is deliberately not a raymarch. With the camera beside the lanes,
each curtain is a single analytic ray-plane intersection per pixel: three hits,
over-composited front to back. What makes the curtains read as volumes rather
than as glowing sheets is the slab integral, where optical depth is density
times path length through the slab, so a curtain crossed at a grazing angle
really is denser than one met face on.

Waveform 3D ships in two stagings from one class, selected by a `Style`. The
room version is the Android original; the void version drops the fog colour to
black and omits the floor and ambience blocks from the generated shader source
entirely, rather than multiplying them by zero, so it does not pay for what it
never draws. Measured 0.34 ms against 0.63 ms.

The interesting part is what carries depth once the fog, the grid and the
ambience are gone. Three things: parallax from the camera sway shearing the
lanes against each other, haze falling to black with distance, and the floor
reflection, which implies a floor of black glass without drawing one.

`fwidth()` in non-uniform control flow is undefined, and the horizon is exactly
where neighbouring pixels disagree about whether they are below it. The floor
coordinates and their derivatives are therefore computed for every pixel and
only used below the horizon.

## Consuming the stream

`AudioEngine.drain(since:)` returns exactly the frames written since a cursor,
with the new cursor. Any scene building a timeline has to consume the sample
stream without gaps or overlaps.

Do not derive "how much audio arrived since the last frame" from a frame
duration. It mis-splices the stream on every hiccup, and that exact bug shipped
on Android once.

## Scene owned history

Spectrogram is the only scene that keeps its own GPU resource, and the first
attempt was a texture written with `replace(region:)`, one column per frame,
mirroring what Android does with `glTexSubImage2D`.

**That measured 0.8 fps with the GPU at 2.11 ms.** Writing a texture the GPU may
be reading serialises the queue, and the cost is not visible anywhere in the GPU
timings because the stall is on the CPU.

The fix is a persistent `MTLBuffer` in shared storage, which the scene writes
into directly. There is no upload and no API call at all: the CPU writes 128
floats into the same memory the GPU reads. 119 fps, same hazard profile (one
column of one frame may be half updated, out of 640), and the frequency axis
interpolation moves from the sampler into four lines of shader. `historyBuffer`
on the scene protocol, bound at buffer index 2.

## Asking the display for a frame rate

A ProMotion panel is adaptive. With nothing telling it otherwise, macOS decides
what the content is worth and can drop the panel to a divisor of its maximum:
40 Hz is 120 divided by three, which is why a frame rate pinned at exactly 40
is a display decision and not an app one.

An app that renders on its own thread and simply presents drawables never states
what it wants, so it gets whatever the system chooses. Two things now say
otherwise:

* A `CADisplayLink` on the canvas whose `preferredFrameRateRange` has its
  minimum EQUAL to its maximum. A range leaves the decision with the system, and
  the system's decision is the thing being fixed. It follows the frame cap and
  the panel's own maximum, and is re-stated when the window changes screen.
* `ProcessInfo.beginActivity` with `.latencyCritical`, held for the life of the
  app. App Nap and timer coalescing throttle processes that look idle, and a
  render thread quietly presenting drawables looks idle from outside.

The display link does NOT drive rendering. It exists to make the request and to
measure what actually arrives.

**Measure the panel, do not assume it.** `link` in the stats is the real
interval between display callbacks, and the overlay shows it as "N Hz panel",
amber below 100. It read 0.00 for most of this project because nothing fed it,
which is precisely why a panel sitting at 40 Hz was invisible: an app rendering
happily into a throttled panel looks identical to an app that is slow.

## Fullscreen: two kinds, and why the wrong one is faster

`F` gives a borderless window at the screen frame by default. A macOS fullscreen
Space is available as a setting. Measured on an M4 Pro at 8.1 megapixels:

```
borderless window:   119.5 fps, waitDrawable  8.4 ms
fullscreen Space:     80.0 fps, waitDrawable 12.4 ms
```

The Space is the correct thing to want. It owns the display and can be scanned
out directly, and a window that merely covers the screen is still an ordinary
composited window. It is nevertheless the slower of the two here, and I could
not find what makes it ineligible for the fast path. Ruled out by measurement:
the layer colourspace (identical at `displayP3`, the screen's own profile, and
none), application activation, App Nap via `beginActivity`, the display link's
`preferredFrameRateRange`, and the plist.

What the Space IS limited by is drawable availability, exactly:

```
2 drawables:  40.0 fps    waitDrawable 24.9 ms
3 drawables:  80.0 fps    waitDrawable 12.4 ms
4 drawables:  no frames at all
```

That is (N - 1) x 40 fps, which predicts 120 at N = 4. There is no N = 4:
`CAMetalLayer.maximumDrawableCount` accepts 2 or 3 and nothing else, and a
semaphore permitting more waits forever for a drawable that cannot exist. The
display in a Space is holding each presented drawable for three vsync periods,
and three buffers is not enough to cover that.

**The 40 fps this started from was two drawables, not the Space.** Frames in
flight had been reduced to 2 for latency, measured in a window, where it is
free. That is the same mistake as the display mode claim: a change measured in
one mode and assumed in another.

## Frame pacing

There are two independent throttles: a free drawable, and a free slot of
per-frame buffers. They must be the same count and acquired in that order. Get
either wrong and the symptom is a frame rate that is fine in a window and
collapses in fullscreen, because it scales with GPU frame time.

`nextDrawable()` blocks by design, and that block IS the vsync throttle. Doing it
inside a display link callback blocks the main runloop, which starves the timer
driving the callbacks. Measured at 12.3 ms of block against an 8.33 ms display
interval, so callbacks were missed and the rate fell to two thirds. Rendering
now runs on its own thread, where the same block simply paces to the display.

Two frames in flight, not three. A third absorbs an occasional GPU overrun and
costs a full frame of latency, every frame, forever. Nothing here overruns.

The frame cap holds the loop back BEFORE asking for a drawable. Capping after
the fact still burns a vsync wait per frame and does not reduce presented
frames.

## Fullscreen

Borderless window at exactly the screen frame, not AppKit's native fullscreen.
Native left the canvas 33 points short of the screen and cost the fast
presentation path. Measured `window 1512x949 @187` on a `1512x982` screen.

Changing the display mode has to happen in `willEnterFullScreen`. Doing it after
`didEnterFullScreen` resizes the screen underneath a layout that has already
finished, and the canvas ends up off centre.

`drawableSize` set from the main thread does not reliably take while the render
thread holds drawables. It is applied on the render thread, between presents,
via `requestDrawableSize`.

`.autoHideMenuBar` causes resize churn. Use `.hideMenuBar`.

### Do not claim the display mode

There used to be a setting to switch the display to the panel's native mode while
fullscreen. **It was removed entirely.**

It was added early on to recover frame rate on a scaled desktop, on a
measurement of 80 fps against 120. Measured again later, against itself,
fullscreen, same machine:

```
with the claim:     88-103 fps, 1-2 stalls per 2 s, worst ~270 ms, 5.9 Mpx
without the claim:  118-119 fps, no stalls,         worst ~25 ms,  8.4 Mpx
```

Slower while drawing 40 percent MORE pixels. Switching the mode left the
compositor doing periodic work that stalled the render thread for about 270 ms
once or twice a second, and the stall outlived fullscreen because the restore
did the same thing again. Not only was it slower, it also caused crashes and UI 
shifting on some systems.

That periodic stall was the one noted as unexplained early in this project. It
was never mysterious; it was self-inflicted, and the toggle is now gone.

### Fullscreen resize churn

AppKit constrains an ordinary window to stay clear of the menu bar, so a
borderless window at the screen frame gets shoved 32 pt shorter whenever the bar
returns, and the drawable pool is reallocated. Fixes, in order of how much they
matter:

* `updateDrawableSize` only acts when the size actually CHANGED. AppKit sends
  resize notifications far more often than the size differs.
* The window sits at menu-bar level while fullscreen, so it is not constrained.
* `NSApp.activate()` before setting presentation options, since those only
  apply to the active application.
* Exiting waits two main-queue turns before restoring the frame, for the same
  reason entering waits one: a display mode change does not reach `NSScreen`
  until later, and restoring into the wrong coordinate space leaves AppKit
  correcting the frame for seconds afterwards.

## Switching scenes

`selectScene` only REQUESTS a change; the render thread applies it between
frames.

It used to move the index and rebuild the pipeline on the caller's thread, which
is the main thread, while the render thread was mid-frame. Two things went wrong
in that window. The render thread read the NEW scene's data through the OLD
scene's shader, which interprets the buffer as an entirely different struct and
draws garbage. And `pipeline` was reassigned underneath a thread using it. That
was the flash of distortion when stepping through visuals with the arrow keys.

The pipeline is built BEFORE the index moves, and a failed compile rolls back,
so the two can never disagree and a bad shader leaves the current visual running
rather than presenting black.

## HDR

Use `extendedDisplayP3`. Not `extendedLinearDisplayP3`. The names are one word
apart and mean opposite things about what a shader's output is.

Every scene emits display referred colour, the same values that look right
written into an SDR framebuffer. Extended Display P3 shares its transfer function
and primaries with plain Display P3, so 0 to 1 is pixel identical to SDR and only
values above 1.0 reach headroom. The linear variant instead declares those same
values to be linear light: 0.5 displays at about 0.73, every midtone lifts, and
the image washes out while the highlights disappear into the general brightening.
That was shipped and reported as "HDR is pointless", correctly.

Headroom is dynamic. macOS grants none until something sets
`wantsExtendedDynamicRangeContent`, so a query while idle is meaningless. The
same panel measured:

```
idle:                    now 1.00x, potential 16.00x
with EDR requested:      now 6.51x, potential 16.00x
```

Apple's built in panels also trade headroom against SDR brightness, so at full
brightness there may be none at all. The controls report this, and only when
there is a problem.

## Audio

AUHAL rather than AVAudioEngine: one layer lower, so the device, the buffer size
and the callback are all set explicitly. AUHAL is an *output* unit with input
enabled on bus 1 and output disabled on bus 0, which is standard and
unintuitive.

The callback allocates nothing. Two things had to be fixed for that: the capture
scratch buffers were being malloc'd per invocation on the real time thread, and
the FFT split-complex buffers were being allocated per frame on the render
thread at up to 240 allocations a second.

`kAudioUnitProperty_MaximumFramesPerSlice` is set explicitly to bound the
callback against the fixed scratch. Before that, a slice larger than the scratch
was silently dropped on the floor, which is an entire dead input that looks
exactly like silence.

Core Audio string properties come back +1 retained. Use `Unmanaged<CFString>`
and `takeRetainedValue`; pointing at a managed `CFString` variable hands ARC a
value it never owned.

### The privacy consent trap

This cost a long detour and will recur.

Capture is gated by privacy consent, and a denial is delivered as an endless
stream of silence rather than as an error. That is indistinguishable from a
quiet room. The app now requests access explicitly and logs the status.

Worse, consent is keyed to the code signing hash, and `build.sh` signs ad hoc, so
the hash changes on every build and a rebuild can drop the grant. There is no
signing identity on this machine, so this is unfixed. A self signed certificate
would fix it permanently.

Worst of all: a process launched from a terminal inherits the terminal's grants
rather than using its own. So the one launch that can print to stdout is the one
launch whose permissions are not the app's. Measured, same binary, back to back:

```
launched by the system  -> authorization: not determined (never asked), capture opened at 2.014 s
launched from terminal  -> authorization: authorized,                   capture opened at 0.126 s
```

That is why `~/Library/Logs/Velo.log` exists. Diagnose from the file, never from
stdout.

## Scenes

The contract is deliberately narrow: a name, a shader, an update, and a write
into one shared buffer. It is a fragment shader over a fullscreen triangle, with
no vertex buffer and no seam down a diagonal.

Shaders compile at runtime, so a syntax error would otherwise present as a
silently black canvas. Failures print loudly.

`SceneCatalog.sceneBufferBytes` sizes the shared buffer once, with headroom. It
used to be derived from one scene's point count, and the next scene added was
1025 floats against a 1024 float buffer.

GLSL to MSL, the things that actually bite:

* `mod` and `fmod` disagree on negative operands. Every polar scene feeds them
  an angle that goes negative, and the kaleidoscope seam lands in the wrong
  place. `BandEnergy.glslMod` has the GLSL one.
* `atan(y, x)` becomes `atan2(y, x)`.
* Metal has no line width. A `lineStrip` is always one pixel, which is half a
  point on a Retina drawable and aliases into dots. Traces are rasterised as
  distance fields instead.
* Framebuffer origin is top left, so every instrument needs the flip in the
  preamble or it stands on its head.

## Multi-pass scenes

A scene is one fullscreen fragment unless it says otherwise. `VeloScene.passes`
lets one declare offscreen stages that run before `veloFragment`, each a named
fragment in the same source at its own scale, each able to read the ones before
it. `ScenePassGraph` owns the pipelines, textures and argument tables. A scene
that declares none takes exactly the path it always did.

Mainstage and Beamwork use it, because they need what one pass cannot give:
bloom, which is light from *other* pixels, and haze computed at half size and
upsampled by depth. The equipment they share (truss, beams, lasers, the camera's
bloom) is in `RigShaders`; each scene keeps only its own place.

Things to know before adding another:

* The textures are shared across in-flight frames, so every stage waits on
  earlier fragment work, including the first of a frame.
* Metal 4 command buffers do not retain what they reference. Replaced textures
  and outgoing scenes go through `Renderer.retire` and are let go only once no
  queued frame can be reading them.
* Many layers per pixel times many lights is where the time goes. Lighting the
  crowd per person per head was 80 ms at 4K. The same light baked once a frame
  into a small plan of the field, and each surface asking only about the heads
  that can reach it, brought the whole scene to around 16 ms.
* One huge fragment function is slower than the same work in two. Adding the
  line arrays took the surface pass from 15 to 17.5 ms, and doing less
  intersection work made it no better. Marking `addStage` `noinline` brought it
  to about 13.5. Try that before cutting detail, but time it: the same trick on
  the crowd loop cost 1.5 ms instead of saving any.
* Draw a thing once and place it many times. Mainstage's crowd is 24 people ray
  marched into one sheet (`msPeople`) that stores normals and materials, not
  colour, so every copy is lit where it stands and wears its own clothes. The
  sheet is marked `alternates`, which redraws half of it each frame. That only
  works where nothing reads across the middle of the image.
* Switch each pass off in turn before optimising one. The crowd looked like the
  cost, but the lens flares were projecting every lamp again for every pixel,
  and doing that once a frame in Swift helped more than most of the crowd work.
  With the crowd, Mainstage is around 15.5 ms at 4K on an M5 Pro.

* A reflection wants its own small pass. Beamwork traces its hall again from
  under the floor at a third size, then blurs a copy for damp concrete. Blurring
  by random sampling in the full-size pass cost about the same and speckled.

`BandGate` is a level, not an event. Under a steady kick its bass band sits at
full, so anything wired to it stays on. `KickFollower` watches for the kick
itself, as bass rising past its own recent average. Beamwork sets its beat grid
from it. The self-test's signal kicks 8 times a second and will not show the
difference.

## Overlays are judged over footage

An overlay on black tells you very little. Laser Array, Prism Aura and Silk Smoke
all looked fine there and covered half to all of a video. Screen a render over a
picture of somebody at a booth before deciding anything, and measure how much of
the middle of the frame is lit during a loud passage.

`OverlayShaders` holds the rules that came out of that, and Laser Array, Silk
Smoke, Prism Aura, Cyber Horizon, Ink Bloom, the Chromatic pair, Starscape, Edge
Equaliser, Murmuration and Night Rain use it:

* `clearOfMiddle` keeps light off the person.
* `finishOverlay` limits by the strongest channel, so overlaps keep their colour
  instead of clipping to white, and dithers, because slow dark gradients band at
  8 bits and a video encoder makes that worse. Black stays exactly black.
* Beats use `KickFollower.swell`, not `value`, except on something like a laser
  that really does snap on. A hard flash over footage reads as a fault.

The other overlays have not been through this yet. Deep Field and Prism Field
are faint on purpose; leave them.

Point sprites need their size caps scaled with the canvas. `ChromaticLens` had a
flat 90 pixel cap, which made every large disc half the size at 4K.

## Key Wheel

`KeyFinder` keeps its own 16,384-sample window, because the shared analyser's bins
are 47 Hz apart and cannot separate notes. It was tested on generated tracks, 96 of
them over all 24 keys with drums and pitched up to 35 cents either way: 72 exact,
and the other 24 one step away on the wheel, which still mixes. Those are
progressions like i-VI-III-VII, whose notes belong equally to the relative major.
Leaning toward minor fixes them and breaks the same number of major ones, so it
does not lean; the wheel shows the runner-up instead. It has not been scored
against a library of real tracks with known keys.

New instruments go at the end of `SceneCatalog.names` and into `lateInstruments`,
since favourites and MIDI slots are saved as positions.

## Event Horizon

Each ray is stepped through the bent space round the hole, with a step in
proportion to its distance from the centre: about 60 steps for most, up to 110 for
one that circles. Glow and jets are integrated exactly across each step rather than
sampled, which is what lets the steps be that long without banding. Only rays that
pass close to the shadow's edge are supersampled.

The disc reads a ring buffer of the last ten seconds of spectrum. The threads of
gas run as two sets that take turns, because one set left alone is wound finer than
a pixel within a minute.

## Removed

**Stereo Scope.** Needs true L/R, which meant making the ring interleaved
stereo. That was reverted along with the scene. Anything in the scope family
needs that ring change first, and it should be its own piece of work.

**Electric Iris.** Ported, ran at 9.9 ms so it was locked to 60 fps, and looked
wrong. Removed rather than guessed at. If it is revisited: the march runs z from
-2.5 to +0.5 while the iris slab only occupies `|z| < 0.5`, so testing the masks
before the FBM rather than after skips most of the work for most pixels, at
identical output.

## Environment hooks

```bash
VELO_STATS=1        # frame timing: fps, waits, encode, true GPU time, drops
VELO_AUDIO_DEBUG=1  # capture and analysis levels, per channel
VELO_HDR=1          # start in extended range
VELO_SCENE=n        # start on a given visual, zero indexed
VELO_CAP=n          # start at a given frame cap
VELO_FULLSCREEN=1   # start fullscreen
VELO_SCALE=n        # drawable scale
VELO_SELFTEST=1     # render every visual offscreen, check pixels, exit
```

## Not done

* **Meridian.** NOT a fragment port. It is five programs with their own
  geometry (sky, terrain grid, river, water, shards), so it needs multiple
  pipelines, meshes and depth. That does not fit one-pipeline-per-scene and is
  a different piece of work.
* **The stereo half of Waveform.** Android splits the upper half to Left and
  the lower to Right when the source carries real stereo. That needs the stereo
  ring that was reverted, so this port is the mono min/max path only, which is
  what Android shows for a mono source anyway.
* **The two meters.** Level Meter and Mechanical Meter need calibration
  decisions about what full scale means on this input path. Android got that
  wrong twice before it was right, so do it deliberately.
* **Syphon.** How every VJ app hands frames to OBS: a zero copy IOSurface with
  alpha, and OBS ships the client source already. The pipeline is arranged so
  the final frame lands in a texture that can be published directly.
* **Render scale control.** Needed before the heavy scenes run at 5K.
* **Scene categories.** Seventeen visuals and ten digit keys. Android solved this
  with Instruments / Reactive / Immersive filters.
