# Two-cell Blender storefront benchmark

This is a reproducible engine lab, not Monsoon Republic content. It links one
original storefront collection into two placements, exports a bounded glTF
fixture from Blender, cooks a native static mesh pack, and exercises the same
native sector stream with two revisions. The visible change is sign width; the
unrelated prop is the cook control.

Run on Apple silicon with Xcode, Blender 5.3, a Metal device, and a disposable
work directory. Both Blender and the AEGIS route run in the background without
a window or test movies. Use absolute paths:

```bash
swift build -c release
bin="$(swift build -c release --show-bin-path)"
work="$(mktemp -d)"
python3 -B Scripts/test-storefront-asset-cook.py \
  --blender /absolute/path/to/blender --benchmark "$bin/aegis-benchmark" --output "$work/cook"
python3 -B Scripts/test-storefront-production.py "$bin/aegis-demo" \
  "$work/cook/first/storefront.mesh" "$work/cook/second/storefront.mesh" "$work/native.json"
```

The first command records two source revisions, deterministic cook behavior,
and the unchanged prop. It translates only the original Blender fixture into
the existing narrow static glTF profile; it is not a general Blender or glTF
ingester. The native comparator checks each storefront in isolation at fixed
views, checks views where both storefronts are omitted, and refuses a missing
required pack. The existing streamed route exercises input through sector
boundaries, a terminal collision barrier, its objective beacon, eviction,
return and reset; this is not literal entry through a furnished retail interior.

Report logical mesh bytes, sampled memory and the timed phases separately from
the render digests. Fixed 128 x 128 offscreen captures and serialized readbacks
are not displayed frame pacing, lowest-device performance or an art-quality
bar. A real product must add authored interiors, persistent save/resume
compatibility and recovery for load failure *during* play. Missing-pack
rejection before this route does not claim existing save migration or native
in-flight cache rollback.

## First verified run

Background Blender 5.3 reopened both linked placements after the original
library changed from a 5.2 m to a 5.72 m sign. The composition bytes and
unrelated prop source/export stayed the same. Two clean cooks agreed; the
incremental run rebuilt only `storefront`, reused `prop`, and rejected missing
input and a tampered cache without changing the first package.

The Release sample on Apple M1 Max (macOS 27.0.1, 128 x 128) completed eight
cycles for each cooked revision. Per-placement isolation changed each view;
both-omitted control digests and within-revision reset pixels matched. The
changed revision reached 19,648 logical mesh bytes under a 1,310,720-byte
fixture cap. This is a logical fixture measurement, not GPU/process residency,
a frame budget, or evidence for a different Apple device.
