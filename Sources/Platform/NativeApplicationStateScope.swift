import AppKit

/// Wake the standalone AppKit run loop even when its window never receives input.
@MainActor
func stopNativeApplicationLoop(_ application: NSApplication) {
    application.stop(nil)
    if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                      timestamp: 0, windowNumber: 0, context: nil,
                                      subtype: 0, data1: 0, data2: 0) {
        application.postEvent(event, atStart: true)
    }
}

/// Temporarily installs a standalone native host without discarding the embedding app's state.
@MainActor
final class NativeApplicationStateScope {
    private let application: NSApplication
    private let installedDelegate: any NSApplicationDelegate
    private let previousDelegate: (any NSApplicationDelegate)?
    private let installedActivationPolicy: NSApplication.ActivationPolicy
    private let previousActivationPolicy: NSApplication.ActivationPolicy
    private var didRestore = false

    init(application: NSApplication, delegate: any NSApplicationDelegate,
         activationPolicy: NSApplication.ActivationPolicy) {
        self.application = application
        installedDelegate = delegate
        previousDelegate = application.delegate
        installedActivationPolicy = activationPolicy
        previousActivationPolicy = application.activationPolicy()
        application.setActivationPolicy(activationPolicy)
        application.delegate = delegate
    }

    func restore() {
        guard !didRestore else { return }
        didRestore = true

        if application.delegate === installedDelegate {
            application.delegate = previousDelegate
        }
        if application.activationPolicy() == installedActivationPolicy,
           previousActivationPolicy != installedActivationPolicy {
            application.setActivationPolicy(previousActivationPolicy)
        }
    }
}
