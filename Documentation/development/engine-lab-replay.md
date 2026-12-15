# Engine lab replay on Apple M1 Max

The measured source and tests are at `9d88c78004287c772f57a6a92f4d21d931ac5647`
on macOS 27.0.1, Xcode 27, Swift 6.4. The following documentation
and registry commit changes no executable inputs. Tests used debug
builds. The demo and benchmark used release builds. All Metal readbacks
were offscreen. These are engine fixtures with no independent game pin,
second hardware tier or maturity change.

    AEGIS_MEASURE_SECTOR=1 AEGIS_MEASURE_FACE=1 AEGIS_MEASURE_GENERATIONS=1 AEGIS_MEASURE_CLUSTER_LOD=1 AEGIS_TEST_RELIEF_VOLUME=1 swift test -j 2
    swift build -c release -j 2
    python3 Scripts/compile-metal-shaders.py
    .build/release/aegis-demo --sector-route-check
    .build/release/aegis-demo --async-sector-route-check
    .build/release/aegis-demo --streamed-sector-route-check
    .build/release/aegis-demo --snapshot-route-check --offscreen
    .build/release/aegis-benchmark 640 360 240
    AEGIS_CAPTURE_WEATHER=1 .build/release/aegis-benchmark --scene-environment-check

The suite ran 962 tests with eight opt-in skips and zero failures. The
640 × 360 direct SDR run measured GPU p95 0.16 ms over 240 serial
commands. None exceeded 33.33 ms. The snapshot check validated eight
checkpoints, rejected a missing cut and drained both sessions.

## Results against frozen controls

- [Sector replay and captions](playback-and-weather.md). For #11 the
  previous generation survived delayed and mismatched loads. Admission
  took 0.084 ms. Return through readback took 0.463 ms, with exactly
  restored pixels, collision and navigation. Peak stream reservations
  were 1,024 bytes. For #172 both branches and localized restore passed.
  AppKit removed the caption at the offline PCM boundary. For #169
  four-point articulation measured 3.38 and 3.33 µs CPU p95. A complete
  speaking rig and rendered facial detail transitions remain unverified.
- For #17 repeated dry, wet and storm images were distinct across states
  and identical within each pair. GPU p95 was 0.196, 0.043 and 0.042 ms.
  The wet tile darkened and storm haze brightened the distance. The
  adapter replay preserved drag with presentation disabled. This leaves
  physical base-tier parity and integrated environmental sound unverified.
- [Pipeline and material lifetime](streamed-pipeline-route.md). For #177
  one registered variant was prepared in 1.67 ms of renderer setup.
  First and repeated laps had zero hitches, with 4.11 and 4.08 ms wall
  p95. For #95 selective and whole replacement overlapped 654 and 872
  logical bytes. The independent game, allocation fault and physical
  qualification requirements remain open.
- [Relief and volume](relief-volume.md). For #163 the normal, parallax
  and geometry cases passed the analytic reference including shared peak,
  shadow and motion checks. Maximum GPU p95 was 0.011 ms with 65,536
  bytes. For #164 the forward, reverse, oblique, parallel miss, pressure
  bypass and recovery cases passed with 262,144 bytes and maximum GPU
  p95 0.017 ms. These results apply to the documented strip and box.
- [Visibility and geometry](../adr/0109-bounded-cpu-scene-visibility-reference.md).
  For #9 the eight-metre rebase changed surface grain before the fix.
  Both paths now preserve exact pixels. Both physical tiers remain due.
  For #165 repeated panels reduced logical renderer bytes from 103,932
  to 9,864 but increased CPU submission p95 in all six comparisons.
  Four whole-sector readmissions per path stayed below 33.34 ms. Keep
  ordinary mesh LOD. Unique page streaming and a qualified comparison
  against that workload remain open.

## Follow-up on the five open checks

Source and tests at `80ce832c126206e400cd5a47f90132c6932915c5`.
Apple M1 Max, macOS 27.0.1, Swift 6.4 and Xcode 27. Commands below
use the project root. Tests used debug builds. The release room sample
used two fresh exports. All rendering was offscreen and audio was offline.

    AEGIS_TEST_VOWEL_RIG=1 AEGIS_MEASURE_CLUSTER_LOD=1 AEGIS_MEASURE_GENERATIONS=1 AEGIS_TEST_RELIEF_VOLUME=1 AEGIS_TEST_BC1=1 AEGIS_TEST_MATERIAL_BINDING=1 swift test -j 2
    swift build -c release -j 2
    python3 Scripts/compile-metal-shaders.py
    .build/release/aegis-benchmark 640 360 240
    .build/release/aegis-demo --snapshot-route-check --offscreen
    .build/release/aegis-benchmark --scene-snapshot-culling-report
    AEGIS_ROOM_WEATHER=1 AEGIS_CAPTURE_WEATHER=1 python3 Scripts/test-room-route.py /Applications/Blender.app/Contents/MacOS/Blender .build/release > weather.log

The suite passed 958 tests with six opt-in skips. Nine Metal sources
compiled. The 240-frame serial benchmark had GPU p95 0.17 ms and no
frames above 33.33 ms. These tests do not establish presented cadence.

- [Mesh generation checks](streamed-pipeline-route.md) for #95 rejected
  stale revisions, duplicate admission, over-budget updates, allocation
  refusal and cancellation. The old image survived. Selective and full
  replacement both encoded three draws and one pipeline change. Selective
  CPU submission p95/p99 was 0.084/0.085 ms, versus 0.078/0.097 ms.
  Overlap was 654 versus 872 logical bytes. Independent game and physical
  tier evidence remain outstanding.
- [Geometry comparison](../adr/0109-bounded-cpu-scene-visibility-reference.md)
  for #9 and #165 used two, four and eight on-disk sectors. Every corrupt
  transition retained its old frame. Neither layout exceeded 33.34 ms
  during admission. At eight sectors the indexed near view measured
  0.074/0.103 ms CPU/GPU p95 for the whole mesh and 0.107/0.356 ms
  for the pages. Peak renderer pair charges fell from 217,080 to
  129,912 logical bytes. Draws rose from two to nine. Maximum mean
  channel error was 0.139 byte or less. Retain ordinary LOD because
  the lower residency did not produce a consistent timing improvement.
  This decision applies to the measured disk fixture. It does not
  establish general visibility or second-tier results.
- [Vowel playback](vowel-rig.md) for #169 checked three synthetic vowel
  landmarks, expressions, interruption and articulation detail on an
  original four-anchor rig. The 243 draws measured 0.049 ms CPU and
  0.852 ms GPU p95, with an 81,920-byte color target. This leaves
  natural connected speech and production facial assets unverified.
- [Room weather](room-route.md) for #17 produced the same cooked bytes
  from both exports. The water level fell and the reed leaned farther
  as haze increased. Dry, wet and storm RMS was 0, 0.02986 and 0.05971.
  Readback p95 was 0.539, 0.552 and 0.490 ms. The logical renderer
  charge was 10,632 bytes. The run drained to zero outstanding charges.
  Base-device parity remains unverified.

The engine owns these fixtures. No independent game, display, speaker
or Level 3 qualification is implied.
