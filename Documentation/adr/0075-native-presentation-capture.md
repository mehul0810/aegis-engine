# ADR 0075: Share native presentation capture with game-owned Metal windows

## Context

The first game needs frame intervals, sampled memory, and thermal evidence from the same visible route. A game can own its renderer and AppKit window without using the street lab host. Duplicating the recorder in each host risks counting pauses, late callbacks, and incomplete captures differently.

## Decision

Expose the bounded recorder through `AegisPlatform.NativePresentationCapture`. The host starts it on the main actor with the renderer's Metal device, observes each drawable before scheduling presentation, marks the first submission after a pause, and finishes before renderer teardown. Drawable callbacks provide timestamps and can arrive off the main thread. The recorder stores at most 10,000 submissions in submission order and calculates intervals only between adjacent, valid presentations within the same segment.

Sample process footprint, Metal device allocation, and thermal state at startup, at most once per second during accepted submissions, and at finish. Keep only aggregate resource readings. Process footprint and Metal allocation can overlap and are reported separately. Sampling can miss short peaks and may affect the cadence it measures.

Maintain the existing interval format and refuse to overwrite a file. The finished report keeps its summary and intervals independently of the destination, so a failed write can be retried from the same evidence. A pause marks the run incomplete for uninterrupted cadence comparisons even when its drawable dimensions stayed fixed. The caller chooses where to save and how to retain the console diagnostics. The capture registers no callbacks or queries counters unless the host creates it. It sends no data externally.

An automated host can cap its workload with `maximumSubmissions` and stop submitting before polling `pendingCallbacks` with a deadline. A callback can arrive with an invalid timestamp, and a dropped frame can leave a callback pending indefinitely. After `finish()`, check `isCompleteAtFixedSize` and match `intervalCount` against the expected submission count minus one before using the report as uninterrupted cadence evidence.

## Validation

Regression tests exercise missing and reordered callbacks, pause boundaries, bounded storage, mixed dimensions, and resource sampling. The interval analyzer remains the check for the saved format. Use a native run on the same device and drawable dimensions to assess cadence and sampling overhead before treating measurements as a game performance result.
