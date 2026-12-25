#!/usr/bin/swift
import AppKit
import Foundation

// Developer-only launcher. Run from the repository root with
// swift Scripts/ValidationLab.swift [--self-check].
private let outputLimit = 1_048_576

private struct Scenario: Decodable {
    let id: String
    let title: String
    let status: String
    let capability: String
    let issue: Int
    let characterScenario: String?
}
private struct Catalog: Decodable {
    let schemaVersion: Int
    let scenarios: [Scenario]
}

private final class Lab: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 560),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
    private let table = NSTableView()
    private let runButton = NSButton(title: "Run selected", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let output = NSTextView()
    private let status = NSTextField(labelWithString: "Loading catalog")
    private var scenarios: [Scenario] = []
    private var process: Process?
    private var selfCheck = CommandLine.arguments.dropFirst().contains("--self-check")
    private var selfIndex = 0
    private let selfIDs = ["temporal", "recovery"]

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.isReleasedWhenClosed = false
        window.title = "AEGIS Validation Lab"
        window.minSize = NSSize(width: 760, height: 420)
        window.center()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("scenario")))
        table.tableColumns[0].title = "Scenario"
        table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.rowHeight = 28
        table.delegate = self
        table.dataSource = self
        table.setAccessibilityLabel("Validation scenarios")
        let list = NSScrollView()
        list.documentView = table
        list.hasVerticalScroller = true
        list.widthAnchor.constraint(equalToConstant: 260).isActive = true

        output.isEditable = false
        output.isSelectable = true
        output.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        output.setAccessibilityLabel("Scenario result")
        let results = NSScrollView()
        output.autoresizingMask = [.width]
        output.isVerticallyResizable = true
        output.textContainer?.widthTracksTextView = true
        results.documentView = output
        results.hasVerticalScroller = true
        let panels = NSStackView(views: [list, results])
        panels.orientation = .horizontal
        panels.distribution = .fill
        panels.spacing = 12
        runButton.target = self
        runButton.action = #selector(runSelected)
        runButton.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.isEnabled = false
        runButton.isEnabled = false
        let controls = NSStackView(views: [runButton, cancelButton, status])
        controls.orientation = .horizontal
        controls.spacing = 12
        let content = NSStackView(views: [panels, controls])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(content)
        guard let container = window.contentView else { NSApp.terminate(nil); return }
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            list.heightAnchor.constraint(equalTo: panels.heightAnchor),
            results.heightAnchor.constraint(equalTo: panels.heightAnchor),
            panels.widthAnchor.constraint(equalTo: content.widthAnchor),
            panels.heightAnchor.constraint(equalTo: content.heightAnchor, constant: -40),
            results.widthAnchor.constraint(equalTo: panels.widthAnchor, constant: -272)
        ])
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if selfCheck {
            DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
                fputs("Validation Lab self-check timed out\n", stderr)
                exit(1)
            }
        }
        execute(["list"]) { [weak self] bytes, code, _ in
            guard let self else { return }
            do {
                guard code == 0 else { throw Failure.catalog }
                let catalog = try JSONDecoder().decode(Catalog.self, from: bytes)
                guard catalog.schemaVersion == 1, catalog.scenarios.count <= 256,
                      Set(catalog.scenarios.map(\.id)).count == catalog.scenarios.count,
                      catalog.scenarios.allSatisfy({ $0.id.range(of: "^[a-z0-9][a-z0-9-]{0,63}$",
                                                                  options: .regularExpression) != nil })
                else { throw Failure.catalog }
                self.scenarios = catalog.scenarios
                self.table.reloadData()
                self.status.stringValue = "Select a scenario"
                if self.selfCheck { self.startNextSelfCheck() }
            } catch {
                self.fail("Could not load the validation catalog: \(error)")
            }
        }
    }

    enum Failure: Error { case catalog }

    func numberOfRows(in tableView: NSTableView) -> Int { scenarios.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard scenarios.indices.contains(row) else { return nil }
        let scenario = scenarios[row]
        let label = NSTextField(labelWithString: "\(scenario.title)  [\(scenario.status)]")
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityLabel("\(scenario.title), \(scenario.status), issue \(scenario.issue)")
        return label
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        runButton.isEnabled = process == nil && scenarios.indices.contains(row)
        if scenarios.indices.contains(row) {
            let selected = scenarios[row]
            status.stringValue = "\(selected.capability) · issue #\(selected.issue)"
        }
    }

    @objc private func runSelected() {
        let row = table.selectedRow
        guard process == nil, scenarios.indices.contains(row) else { return }
        let selected = scenarios[row]
        var arguments = ["run", selected.id]
        if selected.characterScenario != nil {
            let panel = NSOpenPanel()
            panel.title = "Choose a local Character Lab pack"
            panel.message = "Choose a cooked .acl file. Group scenes use other fits in the same folder."
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let url = panel.url, url.isFileURL, url.pathExtension == "acl" else {
                status.stringValue = "Choose a local .acl file to run this scenario."
                return
            }
            arguments = ["run", "--character-pack", url.path, selected.id]
        }
        status.stringValue = "Running \(selected.title)"
        output.string = ""
        runButton.isEnabled = false
        cancelButton.isEnabled = true
        execute(arguments) { [weak self] bytes, code, canceled in
            guard let self else { return }
            self.cancelButton.isEnabled = false
            self.runButton.isEnabled = self.table.selectedRow >= 0
            if let json = try? JSONSerialization.jsonObject(with: bytes),
               let formatted = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
                self.output.string = String(decoding: formatted, as: UTF8.self)
            } else {
                self.output.string = String(decoding: bytes, as: UTF8.self)
            }
            self.status.stringValue = canceled ? "Canceled" : (code == 0 ? "Finished" : "Failed")
            if self.selfCheck {
                self.window.contentView?.layoutSubtreeIfNeeded()
                guard self.window.isVisible, self.table.visibleRect.width > 100,
                      self.output.visibleRect.width > 100, self.output.visibleRect.height > 20,
                      !canceled, code == 0,
                      let result = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      result["status"] as? String == "passed" else {
                    self.fail("Scenario \(selected.id) failed its self-check")
                    return
                }
                self.selfIndex += 1
                self.startNextSelfCheck()
            }
        }
    }

    @objc private func cancel() {
        guard let process, process.isRunning else { return }
        cancellationRequested = true
        process.terminate()
        status.stringValue = "Canceling"
        cancelButton.isEnabled = false
    }

    private var cancellationRequested = false
    private func execute(_ arguments: [String], completion: @escaping (Data, Int32, Bool) -> Void) {
        guard process == nil else { return }
        cancellationRequested = false
        let child = Process()
        let pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["Scripts/validation-lab.py"] + arguments
        child.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        child.standardOutput = pipe
        child.standardError = pipe
        do {
            try child.run()
        } catch {
            fail("Could not start the validation catalog: \(error)")
            return
        }
        process = child
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var bytes = Data()
            var tooLarge = false
            while let chunk = try? pipe.fileHandleForReading.read(upToCount: 32_768), !chunk.isEmpty {
                if bytes.count <= outputLimit - chunk.count {
                    bytes.append(chunk)
                } else if !tooLarge {
                    tooLarge = true
                    if child.isRunning { child.terminate() }
                }
            }
            child.waitUntilExit()
            let code = tooLarge ? Int32(1) : child.terminationStatus
            DispatchQueue.main.async {
                guard let self else { return }
                let canceled = self.cancellationRequested
                self.process = nil
                completion(bytes, code, canceled)
            }
        }
    }

    private func startNextSelfCheck() {
        guard selfIndex < selfIDs.count else {
            print("Validation Lab native self-check passed")
            exit(0)
        }
        guard let index = scenarios.firstIndex(where: { $0.id == selfIDs[selfIndex] }) else {
            fail("Missing self-check scenario \(selfIDs[selfIndex])")
            return
        }
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        guard runButton.isEnabled else { fail("Scenario selection did not enable Run"); return }
        runButton.performClick(nil)
    }

    private func fail(_ message: String) {
        status.stringValue = message
        output.string = message
        if selfCheck { fputs(message + "\n", stderr); exit(1) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        if let process, process.isRunning { process.terminate() }
    }
}

let app = NSApplication.shared
private let delegate = Lab()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
