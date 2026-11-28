# Testing

On Apple Silicon, use Xcode with Swift 6 and run:

    swift test
    swift build -c release
    swift run -c release aegis-benchmark 3840 2160 240
    swift run -c release aegis-demo

Unit tests cover core behavior; security tests exercise scene-pack validation. GitHub Actions runs the SwiftPM tests and release build. The Metal benchmark needs a real device; it is offscreen and does not establish frame pacing or visual correctness. In the native sample, test walking, vehicle entry and exit, goal feedback, replay, and focus loss.

Rendering allocation arithmetic is covered without a GPU. The integration, fuzz, performance, and stress folders reserve test categories. They do not yet represent automated coverage.
