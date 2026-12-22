import SwiftUI
import NeatlyCore

@main
struct NeatlyApp: App {
    @State var store = Store()

    var body: some Scene {
        Window("Neatly", id: "main") {
            ContentView()
                .environment(store)
                .frame(minWidth: 760, minHeight: 460)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Tidy…") { store.makePlan() }.keyboardShortcut("t", modifiers: [.command, .shift]).disabled(store.planning)
            }
        }

        Settings {
            SettingsView().environment(store)
        }

        MenuBarExtra("Neatly", systemImage: "tray.and.arrow.down") {
            MenuBarView().environment(store)
        }
    }
}

struct SettingsView: View {
    @Environment(Store.self) var store
    static func wait(_ s: Double) -> String { s >= 3600 ? "waits \(Int(s / 3600)) hour\(s >= 7200 ? "s" : "")" : "waits \(Int(max(1, s / 60))) min" }
    var body: some View {
        Form {
            Toggle("Watch in the background", isOn: Binding(get: { store.serviceRunning }, set: { store.setStartAtLogin($0) }))
            Toggle("Tidy older files, one at a time", isOn: Binding(get: { store.settings.steady }, set: { v in store.update { $0.steady = v } }))
            Toggle(isOn: Binding(get: { store.settings.sortOld }, set: { v in store.update { $0.sortOld = v } })) {
                Text("Sort old files without asking")
                Text("Files from before Neatly, loose files in Documents you haven't used for a week, and leftover pictures, videos and zips. Undo is in Activity.")
            }
            .disabled(!store.settings.steady && store.settings.lookHours == 0)
            Picker("Tidy automatically every", selection: Binding(get: { store.settings.lookHours }, set: { v in store.update { $0.lookHours = v } })) {
                Text("Hour").tag(1.0)
                Text("3 hours").tag(3.0)
                Text("6 hours").tag(6.0)
                Text("12 hours").tag(12.0)
                Text("Day").tag(24.0)
                Text("Never").tag(0.0)
            }
            Toggle("Only while charging", isOn: Binding(get: { store.settings.lookOnlyCharging }, set: { v in store.update { $0.lookOnlyCharging = v } }))
                .help("Automatic tidying waits until your Mac is plugged in. New files are still sorted on battery.")
            LabeledContent("Last automatic tidy") {
                HStack {
                    Text(store.lastLook.map { "\($0.time.formatted(.relative(presentation: .named))) · tidied \($0.tidied), \($0.waiting) waiting" } ?? "Not yet")
                        .foregroundStyle(.secondary)
                    if store.looking { ProgressView().controlSize(.small) }
                    else { Button("Run Now") { store.lookNow() }.help("Does what Neatly is sure of, and puts the rest in Suggestions") }
                }
            }
            Picker("Folders", selection: Binding(get: { store.settings.style }, set: { v in store.update { $0.style = v } })) {
                Text("Match mine").tag(FolderStyle.auto)
                Text("Nested").tag(FolderStyle.nested)
                Text("One level").tag(FolderStyle.flat)
            }
            Stepper("Folders go up to \(store.settings.maxDepth) levels deep", value: Binding(get: { store.settings.maxDepth }, set: { v in store.update { $0.maxDepth = v } }), in: 1...6)
            Stepper("New folder after \(store.settings.groupThreshold) related files", value: Binding(get: { store.settings.groupThreshold }, set: { v in store.update { $0.groupThreshold = v } }), in: 2...8)
            Picker("When a file needs a home", selection: Binding(get: { store.settings.trust }, set: { v in store.update { $0.trust = v } })) {
                ForEach([TrustLevel.ask, .careful, .balanced, .bold], id: \.self) { Text($0.label).tag($0) }
            }
            .help("Just do it: Neatly acts when it's sure and suggests the rest. Ask me first: nothing moves until you approve.")
            Picker("Wait before tidying", selection: Binding(get: { store.settings.graceSeconds }, set: { v in store.update { $0.graceSeconds = v } })) {
                Text("1 minute").tag(60.0)
                Text("5 minutes").tag(300.0)
                Text("1 hour").tag(3600.0)
            }
            // Each watched folder's real wait (the preset can make some longer, e.g. Desktop).
            ForEach(store.settings.watchRoots, id: \.self) { root in
                LabeledContent("   " + URL(fileURLWithPath: root).lastPathComponent,
                               value: Self.wait(store.settings.restSeconds(for: root, preset: Preset.named(store.settings.preset))))
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Locations") {
                VStack(alignment: .trailing, spacing: 2) {
                    ForEach([("Documents", store.settings.documentsDir), ("Downloads", store.settings.downloadsDir), ("Desktop", store.settings.desktopDir),
                             ("Pictures", store.settings.picturesDir), ("Movies", store.settings.moviesDir), ("Music", store.settings.musicDir)], id: \.0) { n, p in
                        Text("\(n): \(tilde(p))").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            // The brain setting, visible (no hidden state): Apple Intelligence when it's on, or always the basic rules.
            Picker("Intelligence", selection: Binding(get: { store.settings.brain }, set: { v in store.update { $0.brain = v } })) {
                Text(ModelDecider.availability == "available" ? "Apple Intelligence" : "Apple Intelligence (off on this Mac: basic for now)").tag("auto")
                Text("Basic rules only").tag("heuristic")
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .padding(.vertical, 8)
    }
}

/// The same words in onboarding and Settings, so the promise and the setting can't drift apart.
extension TrustLevel {
    var label: String {
        switch self {
        case .ask: "Ask me first"
        case .careful: "Do it only when very sure"
        case .balanced: "Just do it when sure"
        case .bold: "Do it even when less sure"
        }
    }
}

struct MenuBarView: View {
    @Environment(Store.self) var store
    @Environment(\.openWindow) var openWindow
    var body: some View {
        ForEach(store.entries.filter { !$0.undone }.prefix(5)) { e in
            Button(e.renamed ? "\(e.oldName)  →  \(e.name)" : "\(e.name)  →  \(e.folder)") { store.reveal(e.to) }
        }
        if !store.entries.isEmpty { Divider() }
        Button("Open Neatly") { openWindow(id: "main"); NSApp.activate() }
        Button(store.pendingCount > 0 ? "Review \(store.pendingCount)…" : "Tidy…") { openWindow(id: "main"); NSApp.activate(); store.tidy() }
        Button(store.settings.paused ? "Resume" : "Pause") { store.update { $0.paused.toggle() } }
        Divider()
        Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}


/// Presets are files: pick one, edit it, reset it, share it, or bring one in.
struct PresetSection: View {
    @Environment(Store.self) var store
    @State var tick = 0   // re-read the list after file changes
    static let friendly = ["default": "Everyday", "student": "Student", "professional": "Work", "minimal": "Names only"]

    var body: some View {
        let all = Preset.all()
        let current = store.settings.preset
        let _ = tick
        LabeledContent {
            HStack(spacing: 8) {
                Picker("Preset", selection: Binding(get: { current }, set: { v in store.update { $0.preset = v } })) {
                    ForEach(all, id: \.name) { p in
                        Text((Self.friendly[p.name] ?? p.name) + (Preset.isEdited(p.name) ? " (edited)" : Preset.isBuiltIn(p.name) ? "" : " (yours)")).tag(p.name)
                    }
                }
                .labelsHidden().fixedSize()
                Menu {
                    Button("Edit…") { if let u = try? PresetStore.editableFile(current) { NSWorkspace.shared.open(u) }; tick += 1 }
                    if Preset.isEdited(current) || !Preset.isBuiltIn(current) {
                        Button(Preset.isBuiltIn(current) ? "Reset to Original" : "Delete") {
                            try? PresetStore.reset(current)
                            if !Preset.isBuiltIn(current) { store.update { $0.preset = "default" } }
                            tick += 1
                        }
                    }
                    Divider()
                    Button("Import…") { importPreset() }
                    Button("Export…") { exportPreset(current) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
            }
        } label: {
            Text("Preset")
            Text(Preset.named(current).summary).font(.caption).foregroundStyle(.secondary)
        }
    }

    func importPreset() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { let p = try PresetStore.importFile(url); store.update { $0.preset = p.name }; tick += 1 }
        catch { store.error = "That file isn't a Neatly preset: \(error.localizedDescription)" }
    }

    func exportPreset(_ name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Neatly preset - \(Self.friendly[name] ?? name).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? PresetStore.export(name, to: url)
    }
}
