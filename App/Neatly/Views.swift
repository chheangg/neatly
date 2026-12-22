import SwiftUI
import QuickLookThumbnailing
import NeatlyCore

enum Section: String, CaseIterable, Identifiable {
    case suggestions = "Suggestions", activity = "Activity", space = "Space", rules = "Rules"
    var id: String { rawValue }
    var icon: String {
        switch self { case .suggestions: "sparkles"; case .activity: "clock.arrow.circlepath"; case .space: "internaldrive"; case .rules: "checklist" }
    }
}

struct ContentView: View {
    @State var confirmTidy = false
    @Environment(Store.self) var store
    /// Starts on Activity; NEATLY_SECTION=rules (demos and screenshots) opens another page.
    @State var section: Section? = ProcessInfo.processInfo.environment["NEATLY_SECTION"]
        .flatMap { v in Section.allCases.first { $0.rawValue.lowercased() == v.lowercased() } } ?? .activity
    @State var onboarding = false
    @State var telling = false

    var body: some View {
        @Bindable var store = store
        Group { if onboarding { Onboarding { withAnimation { onboarding = false } } } else {
        NavigationSplitView {
            List(selection: $section) {
                SwiftUI.Section {
                    ForEach(Section.allCases) { s in
                        Label(s.rawValue, systemImage: s.icon)
                            .badge(s == .suggestions ? store.pendingCount : 0)
                            .tag(s)   // tag last: a modifier after it hides it from the List and rows stop selecting
                    }
                }
                SwiftUI.Section("Watching") {
                    ForEach(store.settings.watchRoots, id: \.self) { root in
                        WatchedRow(root: root)
                    }
                    Button { store.addWatchedFolder() } label: {
                        Label("Add Folder…", systemImage: "plus").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Watch another folder where new files land (a scanner folder, an Inbox…)")
                    .pointerStyle(.link)
                    LookRow()
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 230)
            .safeAreaInset(edge: .bottom) {
                // One card: who can use Neatly (AI apps) and whether it's running.
                VStack(alignment: .leading, spacing: 0) {
                    ConnectBadge { store.showConnect = true }
                    Divider().padding(.horizontal, 10)
                    StatusFooter().padding(.horizontal, 10).padding(.vertical, 8)
                }
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(12)
            }
        } detail: {
            Group {
                switch section ?? .activity {
                case .suggestions: SuggestionsView()
                case .activity: ActivityView()
                case .space: SpaceView()
                case .rules: RulesView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Tell Neatly has its own strip, so it never sits on top of a row's Undo.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack { Spacer(); TellButton(open: $telling).opacity(telling ? 0 : 1) }
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.bar)
            }
            .overlay(alignment: .bottomTrailing) {
                if telling { TellPanel(open: $telling).padding(18).transition(.scale(scale: 0.85, anchor: .bottomTrailing).combined(with: .opacity)) }
            }
        }
        .searchable(text: $store.filter, placement: .toolbar, prompt: "Search \((section ?? .activity).rawValue)")
        .onChange(of: section) { store.filter = "" }   // a search belongs to the page it was typed on
        .toolbar {
            // Neatly works on its own; the one button is for what it wants you to look at.
            ToolbarItem {
                if store.pendingCount > 0 && section != .suggestions {
                    Button { section = .suggestions } label: { Label("Review \(store.pendingCount)", systemImage: "sparkles") }
                        .labelStyle(.titleAndIcon)
                        .buttonStyle(.glassProminent)
                        .help("Neatly wasn't sure about these. Approve what you like.")
                } else {
                    Button { confirmTidy = true } label: { Label("Tidy", systemImage: "wand.and.stars").labelStyle(.titleAndIcon) }
                        .help("Go through your watched folders and Documents now (nothing moves until you approve)")
                        .disabled(store.planning)
                        .confirmationDialog("Tidy everything?", isPresented: $confirmTidy) {
                            Button("Tidy") { store.makePlan() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Neatly will read every loose file in your watched folders and Documents, which can take a few minutes. Nothing moves until you approve it.")
                        }
                }
            }
        }
        } }
        .sheet(isPresented: $store.showConnect) { ConnectSheet() }
        .sheet(item: $store.plan) { PlanSheet(plan: $0) }
        .alert("Couldn't do that", isPresented: .constant(store.error != nil)) {
            Button("OK") { store.error = nil }
        } message: { Text(store.error ?? "") }
        .onAppear { onboarding = store.isFirstRun }
    }
}

extension Plan: @retroactive Identifiable {}

struct StatusFooter: View {
    @Environment(Store.self) var store
    var body: some View {
        if store.planning {
            VStack(alignment: .leading, spacing: 6) {
                Text(store.progress.stage == "looking again" ? "Looking again…" : store.progress.total == 0 ? "Getting ready…"
                     : "Looking at \(store.progress.stage) · \(store.progress.done) of \(store.progress.total)")
                    .font(.callout).foregroundStyle(.secondary).contentTransition(.numericText())
                ProgressView(value: Double(store.progress.done), total: Double(max(1, store.progress.total)))
                    .progressViewStyle(.linear).tint(Color.accentColor)
            }
        } else {
            idle
        }
    }

    var idle: some View {
        HStack(spacing: 8) {
            Circle().fill(store.settings.paused ? .orange : store.serviceRunning ? Color.accentColor : .secondary).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.settings.paused ? "Paused" : store.serviceRunning ? "Watching" : "Not watching")
                    .font(.callout).foregroundStyle(.secondary)
                if store.serviceRunning && !store.settings.paused && store.settings.steady && store.olderLeft > 0 {
                    Text("\(store.olderLeft) older files to go").font(.caption).foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Button(store.settings.paused ? "Resume" : "Pause") { store.update { $0.paused.toggle() } }
                .buttonStyle(.borderless).font(.callout).pointerStyle(.link)
        }
    }
}

// MARK: - Activity

/// History as batches, the way macOS shows history: one line says what happened ("Neatly tidied 6 files
/// into CS 21 and Older versions"), Undo All sits on that line, and the files are one click away. Each file
/// says what changed in words (renamed from…, moved to Documents › School › CS 21) and why.
struct ActivityView: View {
    @Environment(Store.self) var store
    @State var expanded: Set<String> = []
    @State var seeded = false

    var body: some View {
        // Who did what: everyone, or just you / Neatly / an AI app (with how many changes each).
        content.safeAreaInset(edge: .top, spacing: 0) {
            if store.recentActors.count > 1 {
                HStack(spacing: 6) {
                    ActorChip(actor: nil, count: nil, on: store.actorFilter == nil) { store.actorFilter = nil }
                    ForEach(store.recentActors, id: \.actor) { a in
                        ActorChip(actor: a.actor, count: a.count, on: store.actorFilter == a.actor) { store.actorFilter = a.actor }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
    }

    @ViewBuilder var content: some View {
        let batches = store.batches
        if batches.isEmpty {
            if store.filter.isEmpty {
                ContentUnavailableView("Nothing tidied yet", systemImage: "tray",
                                       description: Text("New files in your watched folders show up here."))
            } else { ContentUnavailableView.search(text: store.filter) }
        } else {
            // A scroll view, not a List: a List's rows jump when they grow; this animates opening smoothly.
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(batches) { b in
                        // One file is the whole story: say it on the line, nothing to open.
                        if b.entries.count == 1 { SingleRow(entry: b.entries[0], batch: b).padding(.vertical, 4) }
                        else { DisclosureGroup(isExpanded: Binding(get: { expanded.contains(b.id) },
                                                            set: { on in if on { expanded.insert(b.id) } else { expanded.remove(b.id) } })) {
                            ForEach(b.entries) { EntryRow(entry: $0) }
                        } label: {
                            BatchHeader(batch: b, open: expanded.contains(b.id))
                        }
                        .disclosureGroupStyle(RowDisclosure())
                        .padding(.vertical, 4) }
                        Divider().padding(.leading, 42)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 8)
            }
            .onAppear {
                // Open the newest batch so the latest change is visible at a glance.
                if !seeded, let first = batches.first(where: { !$0.isCorrection && !$0.allUndone && $0.entries.count > 1 }) { expanded.insert(first.id); seeded = true }
            }
        }
    }
}

/// One filter in Activity: who made the changes, with their icon (Neatly's sparkle, you, an AI app's logo).
struct ActorChip: View {
    let actor: String?, count: Int?, on: Bool
    let action: () -> Void
    var name: String { actor.map(Store.whoName) ?? "Everyone" }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                ActorIcon(actor: actor)
                Text(name)
                if let count { Text("\(count)").foregroundStyle(.secondary).monospacedDigit() }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(on ? AnyShapeStyle(Color.accentColor.opacity(0.25)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: Capsule())
            .overlay(Capsule().strokeBorder(on ? Color.accentColor.opacity(0.6) : .clear))
        }
        .buttonStyle(.plain).pointerStyle(.link)
    }
}

/// Who: Neatly's sparkle, you, or an AI app's logo. The same everywhere in Activity.
struct ActorIcon: View {
    let actor: String?
    var body: some View { icon.frame(width: 18, height: 18) }
    @ViewBuilder var icon: some View {
        switch actor.map(Store.who) {
        case nil: Image(systemName: "person.2.fill").font(.system(size: 10)).foregroundStyle(.white).frame(width: 18, height: 18).background(Color.gray, in: Circle())
        case "watch": Image(systemName: "sparkles").font(.system(size: 9, weight: .semibold)).foregroundStyle(.white).frame(width: 18, height: 18).background(Color.accentColor, in: Circle())
        case "you": Image(systemName: "person.fill").font(.system(size: 9)).foregroundStyle(.white).frame(width: 18, height: 18).background(Color.blue, in: Circle())
        case let a? where a.contains("claude"): Image("logo-claude").resizable().scaledToFit().foregroundStyle(.white).padding(3).background(Color(red: 0.85, green: 0.47, blue: 0.34), in: Circle())
        case let a? where a.contains("cursor"): Image("logo-cursor").resizable().scaledToFit().foregroundStyle(.white).padding(3).background(Color(white: 0.12), in: Circle())
        case let a? where a.contains("copilot") || a.contains("github"): Image("logo-githubcopilot").resizable().scaledToFit().foregroundStyle(.black).padding(3).background(Color(white: 0.95), in: Circle())
        default: Image(systemName: "cpu").font(.system(size: 9)).foregroundStyle(.white).frame(width: 18, height: 18).background(Color.purple, in: Circle())
        }
    }
}

/// The whole row opens and closes (no tiny arrow on the left); a chevron on the right turns when open.
struct RowDisclosure: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            configuration.label
                .pointerStyle(.link)
                .contentShape(.rect)
                .onTapGesture { withAnimation(.smooth(duration: 0.28)) { configuration.isExpanded.toggle() } }
            if configuration.isExpanded {
                configuration.content.padding(.leading, 42)
                    .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: -6)), removal: .opacity))
            }
        }
    }
}

struct BatchHeader: View {
    @Environment(Store.self) var store
    let batch: Store.Batch
    var open = false
    var body: some View {
        HStack(spacing: 12) {
            BatchIcon(batch: batch)
            VStack(alignment: .leading, spacing: 2) {
                Text(batch.title).font(.body.weight(.semibold)).strikethrough(batch.allUndone)
                Text(batch.subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 12)
            When(time: batch.time)
            if batch.undoable > 0 {
                Button(batch.undoable == 1 ? "Undo" : "Undo All") { store.undoBatch(batch) }
                    .help("Put \(batch.undoable == 1 ? "it" : "all \(batch.undoable)") back where \(batch.undoable == 1 ? "it was" : "they were")")
            }
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 14)
                .padding(.leading, 10)   // breathing room: Undo All must not sit on the open/close arrow
        }
        .padding(.vertical, 6)
    }
}

/// The round mark at the start of a line: an agent shows its own logo.
struct BatchIcon: View {
    let batch: Store.Batch
    var tint: Color {
        switch batch.tone { case .neatly: .accentColor; case .you: .blue; case .agent: .purple; case .correction: .orange; case .undone: .gray }
    }
    var body: some View {
        if batch.tone == .agent {
            ActorIcon(actor: batch.actor).scaleEffect(30 / 18).frame(width: 30, height: 30)
        } else {
            ZStack {
                Circle().fill(tint.gradient).frame(width: 30, height: 30)
                Image(systemName: batch.symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            }
        }
    }
}

/// "8 minutes ago", kept true while the window stays open.
struct When: View {
    let time: Date
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { t in
            Text(Store.ago(time, now: t.date)).font(.callout).foregroundStyle(.secondary).lineLimit(1).fixedSize()
        }
    }
}

/// "fw9.pdf → Form W-9.pdf": what the file was called, quietly, then what it is.
struct NameChange: View {
    let entry: JournalEntry
    var body: some View {
        Group {
            if entry.undone { Text(entry.oldName).strikethrough() }
            else if entry.renamed { Text("\(Text(entry.oldName).foregroundStyle(.secondary).fontWeight(.regular)) \(Text("→").foregroundStyle(.secondary)) \(Text(entry.name))") }
            else { Text(entry.name) }
        }
        .truncationMode(.middle)
    }
}

/// A change of one file, on one line.
struct SingleRow: View {
    @Environment(Store.self) var store
    let entry: JournalEntry, batch: Store.Batch
    var detail: String {
        if entry.undone { return "Undone · back in \(Store.pathBar(entry.from))" }
        if entry.isCorrection { return "You moved it to \(Store.pathBar(entry.to)). Neatly learns from this" }
        let who = Store.whoName(entry.actor)
        return entry.moved ? "\(who) moved it to \(Store.pathBar(entry.to))" : "\(who) renamed it in \(Store.pathBar(entry.to))"
    }
    var body: some View {
        HStack(spacing: 12) {
            BatchIcon(batch: batch)
            VStack(alignment: .leading, spacing: 2) {
                NameChange(entry: entry).font(.body.weight(.semibold)).lineLimit(2)
                Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            When(time: entry.time)
            if !entry.undone && !entry.isCorrection { Button("Undo") { store.undo(entry) }.help("Put it back where it was") }
            Color.clear.frame(width: 24, height: 1)   // lines up with the open/close arrows
        }
        .padding(.vertical, 6)
        .contentShape(.rect)
        .onTapGesture(count: 2) { store.reveal(entry.undone ? entry.from : entry.to) }
        .contextMenu { EntryMenu(entry: entry) }
        .help(entry.why ?? "")
    }
}

struct EntryRow: View {
    @Environment(Store.self) var store
    let entry: JournalEntry
    @State var hover = false

    var body: some View {
        HStack(spacing: 10) {
            FileIcon(path: entry.undone ? entry.from : entry.to, size: 28).opacity(entry.undone ? 0.4 : 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    NameChange(entry: entry).lineLimit(1)
                    ChangeBadge(entry: entry)
                }
                ForEach(changes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                if let why = entry.why, !entry.undone { Text(why).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
            }
            Spacer()
            if hover && !entry.undone && !entry.isCorrection {
                Button("Undo") { store.undo(entry) }.buttonStyle(.borderless).controlSize(.small)
            }
        }
        .padding(.vertical, 3)
        .contentShape(.rect)
        .onHover { hover = $0 }
        .onTapGesture(count: 2) { store.reveal(entry.undone ? entry.from : entry.to) }
        .contextMenu { EntryMenu(entry: entry) }
    }

    /// What changed, in words. Paths read like Finder's path bar.
    var changes: [String] {
        if entry.undone { return ["Undone · back in \(Store.pathBar(entry.from))"] }
        if entry.isCorrection { return ["You moved it to \(Store.pathBar(entry.to))"] }
        var out: [String] = []
        if entry.moved { out.append("Moved to \(Store.pathBar(entry.to)), from \(entry.oldFolder)") }
        return out
    }
}

struct EntryMenu: View {
    @Environment(Store.self) var store
    let entry: JournalEntry
    var body: some View {
        Button("Open") { store.open(entry.undone ? entry.from : entry.to) }
        Button("Show in Finder") { store.reveal(entry.undone ? entry.from : entry.to) }
        Divider()
        if !entry.undone && !entry.isCorrection {
            Button("Undo") { store.undo(entry) }
            if store.canAlwaysDo(entry) { Button("Always Do This") { store.alwaysDoThis(entry) } }
        }
    }
}

struct FileIcon: View {
    let path: String
    let size: CGFloat
    @State var image: NSImage?

    var body: some View {
        Image(nsImage: image ?? NSWorkspace.shared.icon(forFile: path))
            .resizable().aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .task(id: path) {
                guard size > 32 else { return }
                let req = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: CGSize(width: size, height: size),
                                                       scale: 2, representationTypes: .thumbnail)
                if let t = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { image = t.nsImage }
            }
    }
}

/// Who has been tidying: Neatly itself, you, or a connected AI. Small, quiet, glanceable.
/// Who did what lately, in the sidebar: you, Neatly, and any AI that's connected.
struct RecentRow: View {
    let actor: String, count: Int, last: Date
    var selected = false
    var isNeatly: Bool { actor == "watch" }
    var isYou: Bool { actor == "you" || actor == "cli" }
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isNeatly ? "sparkle" : isYou ? "person.fill" : "cpu")
                .font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(Circle().fill(isNeatly ? Color.accentColor : Color.secondary.opacity(0.6)))
            Text(Store.whoName(actor)).fontWeight(selected ? .semibold : .regular)
            Spacer()
            Text("\(count) · " + Self.ago(last))
                .font(.caption).foregroundStyle(.tertiary).monospacedDigit().lineLimit(1).fixedSize()
        }
        .contentShape(Rectangle())
        .help("Show the \(count) change\(count == 1 ? "" : "s") \(isYou ? "you" : Store.whoName(actor)) made this week")
    }

    /// "now", "5m", "2h", "3d": fits the sidebar.
    static func ago(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        return s < 60 ? "now" : s < 3600 ? "\(s / 60)m" : s < 86400 ? "\(s / 3600)h" : "\(s / 86400)d"
    }
}

// MARK: - Space

struct SpaceView: View {
    @Environment(Store.self) var store
    func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
    var root: String { store.spaceRoot ?? Store.spaceHome }

    var body: some View {
        Form {
            if let d = store.disk {
                SwiftUI.Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("This Mac").font(.headline)
                            Spacer()
                            Text("\(size(d.free)) free of \(size(d.total))").foregroundStyle(.secondary)
                        }
                        let used = 1 - Double(d.free) / Double(max(1, d.total))
                        ProgressView(value: used).tint(used > 0.9 ? .orange : Color.accentColor)
                        if used > 0.9 {
                            Text("Almost full. macOS moves Documents to iCloud when space runs out, and Neatly can't read those files.").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            SwiftUI.Section {
                HStack {
                    Menu {
                        Button("Everything (Home)") { store.loadSpace(Store.spaceHome) }
                        Divider()
                        ForEach([("Downloads", store.settings.downloadsDir), ("Desktop", store.settings.desktopDir), ("Documents", store.settings.documentsDir),
                                 ("Pictures", store.settings.picturesDir), ("Movies", store.settings.moviesDir)], id: \.1) { n, p in
                            Button(n) { store.loadSpace(p) }
                        }
                        Divider()
                        Button("Choose Folder…") { choose() }
                    } label: { Label(Store.folderBar(root), systemImage: "folder").labelStyle(.titleAndIcon) }
                    .menuStyle(.button).fixedSize().pointerStyle(.link)
                    .help("Look at another folder")
                    if root != Store.spaceHome && root.hasPrefix(Store.spaceHome) {
                        Button { store.loadSpace(URL(fileURLWithPath: root).deletingLastPathComponent().path) } label: { Label("Up", systemImage: "chevron.up") }
                            .pointerStyle(.link)
                    }
                    Spacer()
                    if let s = store.space { Text("\(size(s.totalBytes)) · \(s.files) files").foregroundStyle(.secondary) }
                }
                if store.space != nil || store.spaceLoading {
                    HStack {
                        if store.spaceLoading {
                            ProgressView().controlSize(.small); Text("Checking again…").foregroundStyle(.secondary)
                        } else if let m = store.spaceMeasured {
                            Text("Measured \(m, format: .relative(presentation: .named))").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Recheck") { store.loadSpace(recheck: true) }.disabled(store.spaceLoading).pointerStyle(.link)
                    }.font(.callout)
                }
            }
            if let s = store.space {
                let folders = s.folders.filter { store.matches(($0.path as NSString).lastPathComponent) }
                let buckets = s.reclaimable.filter { b in b.top.contains { store.matches(($0.path as NSString).lastPathComponent) } || store.filter.isEmpty }
                if folders.isEmpty && buckets.isEmpty && !store.filter.isEmpty { ContentUnavailableView.search(text: store.filter) }
                if !folders.isEmpty {
                    SwiftUI.Section("Biggest folders") {
                        ForEach(folders, id: \.path) { f in
                            Button { store.loadSpace(f.path) } label: {
                                HStack {
                                    Image(systemName: "folder.fill").foregroundStyle(.blue)
                                    Text(URL(fileURLWithPath: f.path).lastPathComponent).lineLimit(1)
                                    Spacer()
                                    ProgressView(value: Double(f.bytes) / Double(max(1, s.totalBytes))).frame(width: 90)
                                    Text(size(f.bytes)).foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain).pointerStyle(.link)
                        }
                    }
                }
                ForEach(buckets, id: \.name) { b in
                    SwiftUI.Section {
                        ForEach(b.top.filter { store.matches(($0.path as NSString).lastPathComponent) }, id: \.path) { e in
                            HStack {
                                FileIcon(path: e.path, size: 18)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(URL(fileURLWithPath: e.path).lastPathComponent).lineLimit(1).truncationMode(.middle)
                                    if let n = e.note { Text(n).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                Text(size(e.bytes)).foregroundStyle(.secondary)
                                Button { store.reveal(expand(e.path)) } label: { Image(systemName: "magnifyingglass") }
                                    .buttonStyle(.borderless).pointerStyle(.link).help("Show in Finder")
                            }
                        }
                    } header: {
                        HStack {
                            Text(Self.title(b.name))
                            Spacer()
                            Text("\(b.count) · \(size(b.bytes))")
                        }
                    } footer: {
                        if let why = Self.why[b.name] { Text(why).foregroundStyle(.secondary) }
                    }
                }
                SwiftUI.Section {
                    Text("Neatly never deletes anything. Show a file in Finder and decide there.").font(.callout).foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 10) { Spacer(); ProgressView().controlSize(.small); Text("Measuring \(Store.folderBar(root))…").foregroundStyle(.secondary); Spacer() }
                    .onAppear { store.loadSpace() }
            }
        }
        .formStyle(.grouped)
        .toolbar { ToolbarItem { Button { store.loadSpace(recheck: true) } label: { Label("Recheck", systemImage: "arrow.clockwise") } } }
    }

    func choose() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: root)
        if panel.runModal() == .OK, let u = panel.url { store.loadSpace(u.path) }
    }

    static func title(_ n: String) -> String {
        ["installed": "Already installed", "olderInstallers": "Older versions of installers", "unzipped": "Already unzipped",
         "installers": "Other installers", "large": "Large files", "untouched": "Not opened in 90 days", "duplicates": "Duplicates"][n] ?? n.capitalized
    }
    static let why: [String: String] = [
        "installed": "The app is in Applications, so the installer has done its job.",
        "olderInstallers": "A newer installer for the same app is here too.",
        "unzipped": "The folder it unpacked to is right next to it.",
        "duplicates": "Exact copies, byte for byte, of another file.",
    ]
}

// MARK: - Rules

struct RulesView: View {
    @Environment(Store.self) var store
    var body: some View {
        // One page for why things go where they go: your rules first (they always win), then the defaults
        // under them, then what Neatly learned from you, folded away (MemoryView). Search covers all of it.
        Form {
            let searching = !store.filter.isEmpty
            let rules = store.rules.filter { store.matches($0.description, $0.toFolder) }
            let suggested = store.suggestions.filter { store.matches($0.description) }
            SwiftUI.Section {
                if searching && rules.isEmpty && suggested.isEmpty {
                    Text("No rule mentions “\(store.filter)”.").foregroundStyle(.secondary)
                } else if store.rules.isEmpty && store.suggestions.isEmpty {
                    Text("None yet. Use Tell Neatly, or “Always Do This” on a file.").foregroundStyle(.secondary)
                }
                ForEach(suggested, id: \.id) { s in
                    HStack {
                        Image(systemName: "lightbulb").foregroundStyle(.yellow).frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.description)
                            Text("Suggested · you moved \(s.basedOn) like this").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { store.dismiss(s) } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Not now")
                        Button("Add") { store.accept(s) }
                    }
                }
                ForEach(rules) { r in
                    HStack {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor).frame(width: 20)
                        Text(r.description)
                        Spacer()
                        MadeBy(actor: r.createdBy)
                        Button { store.removeRule(r) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove rule")
                    }
                }
            } header: {
                Text("Your rules")
            }
            if !searching {
                WhenFullSection()
                SwiftUI.Section {
                    PresetSection()
                    AccuracyRow()
                } header: {
                    Text("Defaults")
                }
            }
            // What Neatly learned on its own: your words, your moves, what it does alone, what you skipped.
            MemoryView()
            if !searching { SwiftUI.Section { AIEditRow() } }
        }
        .formStyle(.grouped)
        .onAppear { store.loadEval() }
    }
}

/// "When Downloads has more than 20 new files, sort them": the person's own triggers. None by default.
/// Each row edits in place: folder, number, which files, on/off.
struct WhenFullSection: View {
    @Environment(Store.self) var store
    static let kinds: [(String, FileKind?)] = [("files", nil), ("documents", .document), ("images", .image), ("videos", .video),
        ("audio files", .audio), ("archives", .archive), ("installers", .installer), ("spreadsheets", .spreadsheet), ("presentations", .presentation), ("code files", .code)]

    var body: some View {
        SwiftUI.Section {
            ForEach(store.settings.whenFull) { r in row(r) }
            Button {
                let folder = store.settings.watchRoots.first ?? store.settings.downloadsDir
                store.update { $0.whenFull.append(WhenFull(folder: folder, over: 20)) }
            } label: { Label("Add", systemImage: "plus") }
            .buttonStyle(.borderless)
            .disabled(store.settings.watchRoots.isEmpty)
        } header: {
            Text("When a folder fills up")
        } footer: {
            Text("Once a watched folder has more new files than this, Neatly sorts them all at once, even ones it would only suggest. Everything can be undone in Activity.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    func edit(_ id: String, _ change: @escaping (inout WhenFull) -> Void) {
        store.update { s in if let i = s.whenFull.firstIndex(where: { $0.id == id }) { change(&s.whenFull[i]) } }
    }

    func row(_ r: WhenFull) -> some View {
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { r.enabled }, set: { v in edit(r.id) { $0.enabled = v } })).labelsHidden().toggleStyle(.switch).controlSize(.mini)
            Text("When")
            Picker("", selection: Binding(get: { r.folder }, set: { v in edit(r.id) { $0.folder = v } })) {
                ForEach(store.settings.watchRoots, id: \.self) { Text(URL(fileURLWithPath: $0).lastPathComponent).tag($0) }
                if !store.settings.watchRoots.contains(r.folder) { Text(URL(fileURLWithPath: r.folder).lastPathComponent).tag(r.folder) }
            }.labelsHidden().fixedSize()
            Text("has more than")
            TextField("", value: Binding(get: { r.over }, set: { v in edit(r.id) { $0.over = max(1, min(10_000, v)) } }), format: .number)
                .frame(width: 44).multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
            Text("new")
            Picker("", selection: Binding(get: { r.kind }, set: { v in edit(r.id) { $0.kind = v; $0.extensions = nil } })) {
                ForEach(Self.kinds, id: \.0) { Text($0.0).tag($0.1) }
            }.labelsHidden().fixedSize()
            if let e = r.extensions, !e.isEmpty { Text(e.map { "." + $0 }.joined(separator: " ")).foregroundStyle(.secondary) }
            Spacer()
            Button { store.update { $0.whenFull.removeAll { $0.id == r.id } } } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).help("Remove")
        }
        .opacity(r.enabled ? 1 : 0.5)
    }
}

/// Who wrote a rule: you, or the agent that added it (its MCP client name), so agent-made rules are easy to spot.
struct MadeBy: View {
    let actor: String
    var body: some View {
        let name = Store.whoName(actor)
        Text(name).font(.caption.weight(.medium))
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(name == "You" ? Color.accentColor.opacity(0.12) : Color.orange.opacity(0.15), in: Capsule())
            .foregroundStyle(name == "You" ? Color.accentColor : Color.orange)
            .help(name == "You" ? "You added this rule" : "Added by \(actor) through Neatly's agent connection")
    }
}

/// One line: how often Neatly is right on this Mac. Details live in the help text and the menu.
struct AccuracyRow: View {
    @Environment(Store.self) var store
    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                if store.evalRunning { ProgressView().controlSize(.small) }
                else if let r = store.evalResult {
                    Text("\(Int((r.precision * 100).rounded()))% right").monospacedDigit()
                        .help("Tested on \(r.files) files you already filed: \(r.right) back in place, \(r.wrong) wrong, \(r.abstain) left alone")
                }
                Menu {
                    Button(store.evalResult == nil ? "Test Now" : "Test Again") { store.runEval() }
                    if let r = store.evalResult { Button("Copy Results") { store.copyEvalSummary(r) } }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
            }
        } label: {
            Text("Accuracy")
            Text("Re-files what you already organized, read-only").font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Sidebar pieces

struct WatchedRow: View {
    @Environment(Store.self) var store
    let root: String
    @State var hovering = false
    var body: some View {
        let left = store.leftByRoot[root] ?? 0
        Button { NSWorkspace.shared.open(URL(fileURLWithPath: root)) } label: {
            HStack {
                Label(URL(fileURLWithPath: root).lastPathComponent, systemImage: root.hasSuffix("/Desktop") ? "menubar.dock.rectangle" : root.hasSuffix("/Downloads") ? "arrow.down.circle" : "folder")
                Spacer()
                // Hover shows how to stop watching, so it isn't hidden behind a right-click.
                if store.blockedRoots.contains(root) {
                    Button { Store.openFilesPrivacy() } label: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        .buttonStyle(.borderless).pointerStyle(.link).help("Neatly can't see this folder. Click to allow it in Privacy & Security.")
                } else if hovering {
                    Button { store.removeWatchedFolder(root) } label: { Image(systemName: "minus.circle").foregroundStyle(.secondary) }
                        .buttonStyle(.borderless).pointerStyle(.link).help("Stop watching \(URL(fileURLWithPath: root).lastPathComponent)")
                } else if left > 0 && store.settings.steady && !store.settings.paused {
                    Text("\(left) to go").font(.caption).foregroundStyle(.tertiary).monospacedDigit()
                } else {
                    Image(systemName: "checkmark").font(.caption).foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help((left > 0 ? "Neatly is going through older files here, one at a time" : "All caught up") + " · new files rest \(rest) first")
        .pointerStyle(.link)
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: root)) }
            Divider()
            Button("Stop Watching") { store.removeWatchedFolder(root) }
        }
    }

    var rest: String {
        let s = store.settings.restSeconds(for: root, preset: Preset.named(store.settings.preset))
        return s >= 3600 ? "\(Int(s / 3600)) hour\(s >= 7200 ? "s" : "")" : "\(Int(max(1, s / 60))) minutes"
    }
}

/// "Works with" badge: AI logos + text, like other apps that plug into Claude.
struct ConnectBadge: View {
    let action: () -> Void
    @State var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                HStack(spacing: -6) {
                    logo("logo-claude", bg: Color(red: 0.85, green: 0.47, blue: 0.34), fg: .white)
                    logo("logo-cursor", bg: Color(white: 0.12), fg: .white)
                    logo("logo-githubcopilot", bg: Color(white: 0.95), fg: .black)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text("Connect AI").font(.callout.weight(.semibold)).lineLimit(1).fixedSize()
                    Text("Claude, Cursor…").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(.quaternary.opacity(hover ? 0.6 : 0), in: UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Let Claude and other AI apps sort, search and undo with Neatly")
        .pointerStyle(.link)
    }

    func logo(_ name: String, bg: Color, fg: Color) -> some View {
        Image(name).resizable().scaledToFit().foregroundStyle(fg).padding(4)
            .frame(width: 20, height: 20)
            .background(bg, in: Circle())
            .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
    }
}

// MARK: - Suggestions

/// What Neatly wasn't sure enough to do by itself. Approve all, or uncheck what you don't want.
struct SuggestionsView: View {
    @Environment(Store.self) var store
    var body: some View {
        if let p = store.pending, !p.items.isEmpty {
            PlanList(whole: p, approve: "Approve", onCancel: nil, filter: store.filter)
        } else {
            ContentUnavailableView {
                Label("Nothing to review", systemImage: "checkmark.circle")
            } description: {
                Text("Neatly handles what it's sure about by itself. Anything else shows up here.")
            } actions: {
                Button("Tidy…") { store.makePlan() }.disabled(store.planning)
            }
        }
    }
}

/// Git-style marker for what happened to a file: R = renamed (orange), M = moved (blue).
struct ChangeBadge: View {
    let entry: JournalEntry
    var body: some View {
        HStack(spacing: 3) {
            if !entry.undone && !entry.isCorrection {
                if entry.renamed { pill("R", .orange, "Renamed from “\(entry.oldName)”") }
                if entry.moved { pill("M", .blue, "Moved from \(entry.oldFolder) to \(entry.folder)") }
            }
        }
    }
    func pill(_ s: String, _ c: Color, _ help: String) -> some View {
        Text(s).font(.system(size: 10, weight: .bold, design: .rounded)).foregroundStyle(.white)
            .frame(width: 16, height: 16)
            .background(c.gradient, in: .rect(cornerRadius: 4, style: .continuous))
            .help(help)
    }
}

/// Auto Tidy (the scheduled look), in the sidebar: when the next one is, how often (a menu), and Run Now.
struct LookRow: View {
    @Environment(Store.self) var store
    /// Ticks on its own: the countdown has to move even when nothing else on the page changes.
    @State private var now = Date()
    private let clock = Timer.publish(every: 20, on: .main, in: .common).autoconnect()
    static let choices: [(String, Double)] = [("Every hour", 1), ("Every 3 hours", 3), ("Every 6 hours", 6), ("Every 12 hours", 12), ("Once a day", 24), ("Never", 0)]

    var body: some View {
        Menu {
            if let last { Text("\(last), \(store.lastLook!.time.formatted(date: .abbreviated, time: .shortened))") }
            Button("Run Now") { store.lookNow() }.disabled(store.looking)
            Divider()
            Picker("Auto Tidy", selection: Binding(get: { store.settings.lookHours }, set: { v in store.update { $0.lookHours = v } })) {
                ForEach(Self.choices, id: \.1) { Text($0.0).tag($0.1) }
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("Only While Charging", isOn: Binding(get: { store.settings.lookOnlyCharging }, set: { v in store.update { $0.lookOnlyCharging = v } }))
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Auto Tidy")
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let last { Text(last).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
                }
                Spacer()
                if store.looking { ProgressView().controlSize(.mini) }
                else { Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.tertiary) }
            }
            .contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .help("Neatly goes over your watched folders again on this schedule, so new rules apply to older files. With Only While Charging, it waits until your Mac is plugged in and keeps it awake only while it looks.")
        .pointerStyle(.link)
        .onReceive(clock) { now = $0 }
    }

    /// What the last look did, so a quiet one doesn't seem like nothing happened.
    var last: String? {
        guard let l = store.lastLook, store.settings.lookHours > 0 else { return nil }
        return "Last: \(l.tidied) of \(l.looked) moved"
    }

    var detail: String {
        let h = store.settings.lookHours
        guard h > 0 else { return "Off" }
        if store.looking { return "Tidying…" }
        let waiting = store.settings.lookOnlyCharging && !store.onCharger
        guard let last = store.lastLook else { return waiting ? "Waiting for charger" : "Soon" }
        let next = last.time.addingTimeInterval(h * 3600)
        let left = next.timeIntervalSince(max(now, last.time))
        if left <= 60 { return waiting ? "Waiting for charger" : "Soon" }
        let mins = Int(left / 60)
        return "Next in " + (mins >= 60 ? "\(mins / 60)h \(mins % 60)m" : "\(mins)m")
    }
}

/// Opens Tell Neatly, from the strip at the bottom of every page.
struct TellButton: View {
    @Binding var open: Bool
    var body: some View {
        Button { withAnimation(.spring(duration: 0.3)) { open = true } } label: {
            Label("Tell Neatly", systemImage: "bubble.left.fill").padding(.horizontal, 4).padding(.vertical, 2)
        }
        .buttonStyle(.glassProminent)
        .keyboardShortcut("t", modifiers: [.command])
        .help("Say where things go, in your own words (⌘T)")
    }
}

/// Tell Neatly: a floating chat on every page. A sentence becomes a rule, shown before it is saved.
struct TellPanel: View {
    /// A different everyday example each launch, so it reads as "anything you like", not one case.
    static let hint = ["Receipts go in Finance", "Put tax forms in Taxes", "Lecture slides go in School",
                       "Boarding passes go in Travel", "Where's my lease?", "Tidy my Desktop", "Undo that"].randomElement()!

    @Environment(Store.self) var store
    @Binding var open: Bool
    @FocusState var focused: Bool

    var body: some View {
        @Bindable var store = store
        return VStack(spacing: 0) {
            HStack {
                Label("Tell Neatly", systemImage: "bubble.left.fill").font(.headline)
                Spacer()
                Button { withAnimation(.spring(duration: 0.3)) { open = false } } label: { Image(systemName: "xmark").font(.caption.weight(.semibold)) }
                    .buttonStyle(.borderless).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(store.chat) { m in bubble(m).id(m.id) }
                        if store.telling {
                            HStack { ProgressView().controlSize(.small); Spacer() }.id("typing")
                        }
                    }
                    .padding(14)
                }
                .onChange(of: store.chat.count) { withAnimation { proxy.scrollTo(store.chat.last?.id, anchor: .bottom) } }
            }
            Divider()
            HStack(spacing: 8) {
                TextField(TellPanel.hint, text: $store.tellText)
                    .textFieldStyle(.plain).focused($focused)
                    .onSubmit { store.tellSend() }
                Button { store.tellSend() } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .buttonStyle(.borderless).foregroundStyle(Color.accentColor)
                    .disabled(store.tellText.trimmingCharacters(in: .whitespaces).isEmpty || store.telling)
            }
            .padding(12)
        }
        .frame(width: 360, height: 440)
        .glassEffect(.regular, in: .rect(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
        .onAppear { focused = true }
    }

    @ViewBuilder func bubble(_ m: Store.TellMsg) -> some View {
        HStack {
            if m.mine { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 8) {
                Text(m.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let paths = m.reply?.paths, !paths.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(paths, id: \.self) { p in
                            Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: (p as NSString).expandingTildeInPath)]) } label: {
                                Label((p as NSString).lastPathComponent, systemImage: (p as NSString).pathExtension.isEmpty ? "folder" : "doc").lineLimit(1).truncationMode(.middle)
                            }
                            .buttonStyle(.link).help(p)
                        }
                    }
                }
                if m.open, let r = m.reply, let b = r.button {
                    HStack {
                        if r.kind == "rule" { Button("Not Quite") { store.tellNotQuite(m) } }
                        Button(b) { store.tellAct(m) }.buttonStyle(.glassProminent)
                    }
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .foregroundStyle(m.mine ? .white : .primary)
            .background(m.mine ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(.quaternary), in: .rect(cornerRadius: 16, style: .continuous))
            if !m.mine { Spacer(minLength: 40) }
        }
    }
}
