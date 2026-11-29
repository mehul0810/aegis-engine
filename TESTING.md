# Testing

On Apple Silicon, use Xcode with Swift 6 and run:

    swift test
    swift build -c release
    python3 Scripts/test-demo-arguments.py "$(swift build -c release --show-bin-path)/aegis-demo"
    python3 Scripts/test-compare-offscreen-benchmarks.py
    python3 Scripts/test-analyze-frame-intervals.py
    swift run -c release aegis-benchmark 3840 2160 240
    swift run -c release aegis-demo --window-smoke
    swift run -c release aegis-demo

Unit tests cover core behavior; security tests exercise scene-pack validation. GitHub Actions runs the SwiftPM tests, release build, and timing-tool regressions. The Metal benchmark needs a real device; it is offscreen and does not establish frame pacing or visual correctness. In the native sample, test walking, vehicle entry and exit, goal feedback, replay, and focus loss.

Rendering allocation arithmetic is covered without a GPU. The integration, fuzz, performance, and stress folders reserve test categories. They do not yet represent automated coverage.

The window smoke check needs an unlocked macOS desktop session. It opens a background AppKit window and requires three nonzero Metal drawable presentation timestamps in five seconds. The lab requests 60 FPS by default; add `--fps 30` or `--fps 120` to test another request. The reported request and the screen's advertised maximum are not measurements of presentation rate. The smoke does not validate input, visual quality, or sustained frame pacing; keep the interactive and offscreen checks separate.

To smoke-test the optional recorder without foregrounding a window, use `swift run -c release aegis-demo --window-smoke --record-presentation intervals.txt` with a new output path, then run the interval analyzer on that file. Check the summary for presented drawable dimensions and any incomplete or mixed-resolution capture. This short background capture tests the recording path only; it is not an interactive pacing baseline.
