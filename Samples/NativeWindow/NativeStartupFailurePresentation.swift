import AppKit
import AegisPlatform

/// The demo opts into presenting startup failures; its command-line entry point chooses the exit code.
@MainActor
func presentNativeHostStartupFailure(_ failure: NativeHostStartupFailure) {
    let alert = NSAlert(error: failure.underlyingError)
    alert.runModal()
}
