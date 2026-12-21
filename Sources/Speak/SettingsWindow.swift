import AppKit
import SpeakCore
import SwiftUI

/// Hosts the SwiftUI settings form in a regular window, built on each open.
@MainActor
final class SettingsWindowController {
    private let slot = WindowSlot(name: "settings")
    private let app: AppModel
    private let openHistory: () -> Void

    init(app: AppModel, openHistory: @escaping () -> Void) {
        self.app = app
        self.openHistory = openHistory
    }

    func show() {
        slot.show {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(app: app, openHistory: openHistory)))
            window.title = "Speak Settings"
            window.styleMask = [.titled, .closable]
            return window
        }
    }
}

private struct SettingsView: View {
    @Bindable var app: AppModel
    let openHistory: () -> Void
    @State private var confirmDelete = false
    @State private var confirmResetStats = false
    @State private var statsRange = UsageRange.week
    @State private var testText = ""
    @State private var testResult: Messages?
    @State private var copiedDiagnostics = false
    @FocusState private var testFocused: Bool

    var body: some View {
        Form {
            Section("Permissions") {
                ForEach(Permission.allCases, id: \.self) { permission in
                    PermissionRow(permission: permission, granted: app.permissions.granted[permission] == true,
                                  permissions: app.permissions)
                }
                if app.permissions.needsRelaunch {
                    HStack {
                        Text(Messages.inputMonitoringRelaunch.text)
                        Spacer()
                        Button("Relaunch") { app.relaunch() }
                    }
                }
            }

            Section("Shortcut") {
                Picker("Hold to dictate", selection: $app.hotkey) {
                    ForEach(HotkeyChoice.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("On keyboards where Right Option is AltGr, choose Right Command.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Speech") {
                if app.isFake {
                    Text("Fake mode: no microphone or speech engine is used.")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Language", selection: $app.locale) {
                        ForEach(localeChoices, id: \.identifier) { locale in
                            Text(name(locale)).tag(locale)
                        }
                    }
                }
                LabeledContent("Speech model", value: modelText)
            }

            Section("Rewriting") {
                HStack(alignment: .firstTextBaseline) {
                    let available = app.rewriteAvailability == .available
                    Image(systemName: available ? "checkmark.circle.fill" : "xmark.circle")
                        .foregroundStyle(available ? .green : .secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple Intelligence")
                        Text(app.rewriteAvailability.reason ?? "Concise and Polished are available.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(available ? "Available" : "Unavailable").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Picker("Show preview", selection: $app.previewPolicy) {
                    ForEach(PreviewPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("Never: rewrites are typed straight in. Use Undo insert or Paste last transcript "
                     + "to get your original words.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Privacy") {
                Picker("History", selection: $app.historyOn) {
                    Text("Off").tag(false)
                    Text("Last \(Constants.historyMax)").tag(true)
                }
                Text("Keeps the text of your recent dictations on this Mac, never audio. Open it from the Speak menu → History….")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Text(app.history.entries.isEmpty ? "No history saved" : "\(app.history.entries.count) saved")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Show history") { openHistory() }
                        .disabled(!app.historyOn)
                    Button("Delete all history…") { confirmDelete = true }
                        .disabled(app.history.entries.isEmpty)
                }
                .confirmationDialog("Delete all \(app.history.entries.count) entries?", isPresented: $confirmDelete) {
                    Button("Delete all", role: .destructive) {
                        Log.session.info("history delete all entries=\(app.history.entries.count, privacy: .public)")
                        app.history.deleteAll()
                    }
                }
            }

            Section("Stats") {
                Picker("Range", selection: $statsRange) {
                    ForEach(UsageRange.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                let stats = app.usage.summary(statsRange)
                LabeledContent("Dictations", value: stats.dictations.formatted())
                LabeledContent("Words", value: stats.words.formatted())
                LabeledContent("Time spoken", value: UsageSummary.durationText(stats.seconds))
                LabeledContent("Average length", value: averageText(stats))
                LabeledContent("Estimated time saved", value: UsageSummary.durationText(stats.secondsSaved))
                HStack {
                    Text("Daily totals only, kept on this Mac; never your text. Time saved assumes you type \(Constants.typingWordsPerMinute) words a minute.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset…") { confirmResetStats = true }
                        .disabled(app.usage.days.isEmpty)
                }
                .confirmationDialog("Reset all stats?", isPresented: $confirmResetStats) {
                    Button("Reset", role: .destructive) {
                        Log.session.info("stats reset days=\(app.usage.days.count, privacy: .public)")
                        app.usage.reset()
                    }
                }
                if app.usage.saveFailed {
                    Text("Couldn't save stats. They'll be lost when Speak quits.").font(.caption).foregroundStyle(.red)
                }
            }

            Section("General") {
                Picker("Status bubble", selection: $app.hudPosition) {
                    ForEach(HUDPosition.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("Near input places the bubble next to your typing cursor or text box, falling back to bottom center when unavailable.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Start and stop sounds", isOn: $app.soundsOn)
                Toggle("Launch at login", isOn: Binding(get: { app.launchAtLogin },
                                                        set: { app.setLaunchAtLogin($0) }))
                if app.loginNeedsApproval {
                    HStack {
                        Text(Messages.loginApprove.text).font(.callout)
                        Spacer()
                        Button("Open Login Items") { app.openLoginItems() }
                    }
                }
                HStack {
                    Text("Diagnostics have versions, permissions, settings, and timings, but none of your text.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(copiedDiagnostics ? "Copied" : "Copy diagnostics") {
                        NSPasteboard.general.clearContents()
                        let report = app.diagnostics
                        NSPasteboard.general.setString(report, forType: .string)
                        Log.session.info("diagnostics copied lines=\(report.split(separator: "\n").count, privacy: .public)")
                        copiedDiagnostics = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copiedDiagnostics = false
                        }
                    }
                }
            }

            Section("Test typing") {
                TextField("The sample sentence appears here", text: $testText, axis: .vertical)
                    .lineLimit(2...4)
                    .focused($testFocused)
                HStack {
                    Text("Types the fixed sentence “\(Self.testSample)” into this box, the same way Speak types into other apps. It doesn't listen to you. To check your voice, hold the shortcut and talk in any other app.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Type sample") { runTest() }
                }
                if let testResult {
                    let passed = testResult == .typingTestPassed
                    Label(testResult.text, systemImage: passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(passed ? .green : .red)
                }
            }
        }
        .formStyle(.grouped)
        // Eight sections don't fit a small screen; the form scrolls.
        .frame(width: 480, height: 640)
    }

    /// Always the same words: the test checks typing, not the microphone or recognition.
    private static let testSample = "Speak can type here."

    private func runTest() {
        // Start empty, so a sample left over from an earlier run can't count as landed.
        testText = ""
        testResult = nil
        testFocused = true
        Task {
            // Let the field take focus before the paste looks for it.
            try? await Task.sleep(for: .milliseconds(150))
            let sample = Self.testSample
            let outcome = await app.controller.insertIntoOwnField(sample)
            // "Inserted" means ⌘V was sent; check the field really received it.
            try? await Task.sleep(for: .milliseconds(300))
            let landed = testText.contains(sample)
            testResult = Messages.typingTest(outcome, landed: landed)
            Log.insert.info("test dictation \(String(describing: outcome), privacy: .public) landed=\(landed, privacy: .public)")
        }
    }

    private func averageText(_ stats: UsageSummary) -> String {
        guard let words = stats.averageWords, let seconds = stats.averageSeconds else { return "—" }
        return "\(words) words, \(UsageSummary.durationText(seconds))"
    }

    /// The supported languages, plus the current one even before they've loaded.
    private var localeChoices: [Locale] {
        let all = app.supportedLocales
        return all.contains(where: { $0.identifier == app.locale.identifier }) ? all : [app.locale] + all
    }

    private func name(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    private var modelText: String {
        switch app.model {
        case .installed: "Installed"
        case .downloading(let percent): "Downloading \(percent)%"
        case .unavailable: "Unavailable"
        }
    }
}

private struct PermissionRow: View {
    let permission: Permission
    let granted: Bool
    let permissions: PermissionsModel

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(granted ? .green : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title)
                Text(permission.purpose).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(granted ? "Granted" : "Not granted").foregroundStyle(.secondary)
            if !granted {
                Button("Request") { Task { await permissions.request(permission) } }
            }
            Button("Open System Settings") { Task { await permissions.openSettings(permission) } }
                .accessibilityLabel("Open System Settings for \(permission.title)")
        }
        .accessibilityElement(children: .contain)
    }
}
