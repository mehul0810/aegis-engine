# Playback, weather and sector checks

## Playback ownership

A game constructs DialoguePlayback with one locale and a nonzero revision.
Change the revision when line indices, choices, rate or timing change.
Validate translations against the same structure before switching languages.
The game owns audio, locale fallback, speaker labels and the mapping of
choice indices to menu buttons. Each line has at most 256 UTF-8 bytes,
600 seconds and 12 distinct outgoing references. A script has 1–256 lines.
Cycles require explicit player choices. No automatic traversal occurs.

Pass the played frame within the current line to seek, clamping completed
audio to its exact end. The caption interval excludes that end. Interruption
hides the caption and blocks seeks and choices. Pause the audio separately.
Persist only the cursor in bounded game save data. Restore validates the
revision, sample rate, line and offset. On failure keep the current player
or explicitly start the relevant script again.

FacialPerformance samples the same PCM cursor. FacialShapeVertex applies
five additive displacements per authored point in local metres. Rest axes
are limited to ±2 m and each displacement axis to ±0.1 m. These limits
bound arithmetic, not anatomy. The game owns topology, vertex count, eye
rotation and the fade between articulation strengths. Retain the neutral
mesh if a binding or sample is rejected.

    AEGIS_MEASURE_FACE=1 swift test -j 2 --filter 'Dialogue|FacialPerformance|NativeSceneOverlay'

The three-node, two-language control requires exact choices and a cursor
below 256 encoded bytes. At 48 kHz the offline tone ends after frame
47,999. Require the enlarged high-contrast AppKit caption through that
sample and its removal at frame 48,000. No speakers or window are used.
The original four-point rig uses two seconds at 120 Hz with authored
open, rounded and open vowels. Check positions within 0.00001 m at full
and quarter articulation, exact replay, less than 1 KiB of vertex storage
and CPU p95 below 1 ms. This test excludes audible speech, a rendered
face, production rigs and physical output latency.

## Shared time and matched weather

    swift build -c release -j 2
    swift test -j 2 --filter 'WeatherConsumer|EnvironmentClock|EnvironmentTransition|SceneAtmosphere'
    AEGIS_CAPTURE_WEATHER=1 .build/release/aegis-benchmark --scene-environment-check

The game supplies accepted milliseconds once. EnvironmentState exposes
a triangular daylight factor and two triangular tidal cycles per day
relative to an authored datum. Reject nonfinite amplitudes and values
outside 0–100 m. Wind is cm/s. Rain and surface wetness are thousandths.
These signals are independent of the renderer. Consumers choose their
own sound, movement, wind and water adapters.

The lab adapter samples 0, 500 and 1,000 ms. It applies wind to vehicle
drag and a half-second drift, reads tide height above a five-metre datum
and scales a 480-frame mono PCM control by rain intensity. Require impulse
error below 0.00001 N·s and identical gameplay impulses when presentation
is omitted. No weather recordings or physical playback are involved.

The optional report adds three lines of base64 BGRA8 sRGB data, 320 × 180
at a fixed camera with no local lights. Require byte-identical repeats,
distinct dry, wet and storm images, a 16 MiB ledger limit and GPU p95
under 33.34 ms over 30 submissions after five warmups. Leave the capture
variable unset for the strict profile parser. The images show wetness and
haze. Wind and tide are sampled values only.

## Reverse lane admission

    AEGIS_MEASURE_SECTOR=1 swift test -j 2 --filter 'NativeSectorLoadTests|WorldSectorGenerationTests'
    .build/release/aegis-demo --streamed-sector-route-check

After two mismatched component sets and a delayed retry, the lane must
return to its original pixels, collision and exact two-cell path under a
fresh third generation. Limit stream payloads to two 512-byte reservations.
Require outbound CPU admission and return admission through 128 × 128
readback each below 33.34 ms. The latter includes a GPU wait. Neither
measures presentation or storage latency.
