import SwiftUI
import NeatlyCore

/// Preview of a tidy: counts, the list, then one button. Nothing moves until "Tidy".
struct PlanSheet: View {
    @Environment(Store.self) var store
    @Environment(\.dismiss) var dismiss
    let plan: Plan
    var body: some View {
        PlanList(whole: plan, approve: "Tidy", onCancel: { store.plan = nil; dismiss() })
            .frame(width: 560, height: 520)
    }
}

struct PlanList: View {
    @Environment(Store.self) var store
    let whole: Plan
    let approve: String
    let onCancel: (() -> Void)?
    /// The search box, on the Suggestions page. Approving while searching only touches what's listed:
    /// the hidden ones are neither moved nor counted as turned down.
    var filter = ""
    @State var excluded: Set<String> = []

    var plan: Plan {
        guard !filter.isEmpty else { return whole }
        var p = whole
        p.items = p.items.filter { $0.source.localizedCaseInsensitiveContains(filter) || $0.destination.localizedCaseInsensitiveContains(filter) }
        return p
    }
    var kept: Set<String> { Set(plan.items.map(\.id)).subtracting(excluded) }

    var body: some View {
        VStack(spacing: 0) {
            if let round = plan.round, round > 1 {
                Text("Round \(round) · looking again after your last changes").font(.callout).foregroundStyle(.secondary).padding(.top, 14)
            }
            HStack(spacing: 28) {
                Stat(n: plan.items.filter(\.renames).count, label: "Rename")
                Stat(n: plan.items.filter(\.moves).count, label: "Move")
                Stat(n: Set(plan.items.filter(\.newFolder).map { URL(fileURLWithPath: $0.destination).deletingLastPathComponent().path }).count, label: "New folders")
            }
            .padding(.vertical, 20)
            Divider()
            if plan.items.isEmpty {
                if filter.isEmpty { ContentUnavailableView("Already neat", systemImage: "checkmark.circle") }
                else { ContentUnavailableView.search(text: filter) }
            } else {
                // Grouped by what will happen: "Move to Documents › Finance" with its files under it,
                // each saying what changes (rename to…, from where) and why.
                List {
                    ForEach(groups, id: \.key) { g in
                        SwiftUI.Section {
                            ForEach(g.items) { item in row(item, shared: g.why) }
                        } header: { header(g) }
                    }
                }
            }
            Divider()
            HStack {
                if let onCancel { Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction) }
                else { Text("Unchecked ones won't be suggested again.").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button(approve) { store.apply(plan, only: kept); excluded = [] }
                    // Moves from a sentence are applied by a click, never by a stray Return.
                    .keyboardShortcut(plan.brain == "rule" ? nil : .defaultAction)
                    .buttonStyle(.glassProminent)
                    .disabled(kept.isEmpty)
            }
            .padding(16)
        }
    }
}

extension PlanList {
    struct Group { var key: String; var title: String; var newFolder: Bool; var why: String?; var items: [PlanItem] }

    var groups: [Group] {
        var order: [String] = []
        var byKey: [String: [PlanItem]] = [:]
        for i in plan.items {
            let k = i.moves ? (i.destination as NSString).deletingLastPathComponent : "rename"
            if byKey[k] == nil { order.append(k) }
            byKey[k, default: []].append(i)
        }
        return order.map { k in
            let items = byKey[k]!
            let whys = Set(items.map { $0.why.joined(separator: ", ") })
            let title = k == "rename" ? "Rename where they are" : "Move to " + Store.pathBar(k + "/x")
            return Group(key: k, title: title, newFolder: items.contains(where: \.newFolder), why: whys.count == 1 ? whys.first : nil, items: items)
        }
    }

    func header(_ g: Group) -> some View {
        let ids = Set(g.items.map(\.id))
        let allOff = ids.isSubset(of: excluded)
        return HStack(spacing: 6) {
            Image(systemName: g.key == "rename" ? "pencil" : g.newFolder ? "folder.badge.plus" : "folder")
            Text(g.title).font(.headline).foregroundStyle(.primary)
            if g.newFolder { Text("new folder").font(.caption).foregroundStyle(.secondary) }
            Text("· \(g.items.count)").foregroundStyle(.secondary)
            Spacer()
            Button(allOff ? "Include All" : "Skip All") {
                if allOff { excluded.subtract(ids) } else { excluded.formUnion(ids) }
            }
            .buttonStyle(.borderless).font(.callout)
        }
        .padding(.vertical, 4)
    }

    func row(_ item: PlanItem, shared: String?) -> some View {
        let src = (item.source as NSString).lastPathComponent
        let dst = (item.destination as NSString).lastPathComponent
        var what: [String] = []
        if item.renames && src != dst { what.append("Rename to “\(dst)”") }
        if item.moves { what.append("from \(Store.pathBar(item.source))") }
        let why = item.why.joined(separator: ", ")
        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { !excluded.contains(item.id) },
                                     set: { on in if on { excluded.remove(item.id) } else { excluded.insert(item.id) } }))
                .labelsHidden()
            FileIcon(path: item.source, size: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(src).lineLimit(1).truncationMode(.middle)
                Text(what.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if shared == nil, !why.isEmpty { Text(why).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
            }
            Spacer()
        }
        .opacity(excluded.contains(item.id) ? 0.5 : 1)
        .contentShape(.rect)
        .onTapGesture(count: 2) { store.reveal(item.source) }
        .help(why.isEmpty ? src : "Why: " + why)
    }
}

struct Stat: View {
    let n: Int, label: String
    var body: some View {
        VStack(spacing: 2) {
            Text("\(n)").font(.system(size: 28, weight: .semibold, design: .rounded))
            Text(label).font(.callout).foregroundStyle(.secondary)
        }
    }
}

extension PlanItem: @retroactive Identifiable {}

/// Connect AI: Neatly is an MCP server. One click for Claude Code, a snippet for everything else.
struct ConnectSheet: View {
    @Environment(\.dismiss) var dismiss
    @State var status: String?

    /// The installed copy, never the mounted disk image (that path breaks once it's ejected).
    var cli: String { Store.cli?.path ?? "/Applications/Neatly.app/Contents/Helpers/neatly" }
    var fromDiskImage: Bool { Bundle.main.bundlePath.hasPrefix("/Volumes/") }
    var snippet: String {
        """
        {
          "mcpServers": {
            "neatly": { "command": "\(cli)", "args": ["mcp"] }
          }
        }
        """
    }
    /// VS Code (Copilot) reads .vscode/mcp.json or its user settings with "servers", not "mcpServers".
    var vscodeSnippet: String {
        """
        {
          "servers": {
            "neatly": { "type": "stdio", "command": "\(cli)", "args": ["mcp"] }
          }
        }
        """
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect AI").font(.title2.weight(.semibold))
            Text("Claude and other AI apps can sort, search and undo with Neatly. Everything stays on this Mac.")
                .foregroundStyle(.secondary)
            GroupBox {
                HStack {
                    Image(systemName: "terminal").frame(width: 22)
                    Text("Claude Code")
                    Spacer()
                    Button("Add") { addToClaudeCode() }
                }
                Divider()
                HStack(alignment: .top) {
                    Image(systemName: "curlybraces").frame(width: 22)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Claude Desktop, Cursor, Windsurf and others")
                        Text(snippet).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Copy") { copy(snippet) }
                }
                Divider()
                HStack(alignment: .top) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right").frame(width: 22)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("VS Code (Copilot)")
                        Text("Paste into .vscode/mcp.json").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Copy") { copy(vscodeSnippet) }
                }
            }
            if fromDiskImage {
                Label("Neatly is running from the disk image. Drag it to Applications first, or AI apps lose it when the disk is ejected.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }
            HStack {
                if let status { Text(status).foregroundStyle(.secondary) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 520)
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        status = "Copied"
    }

    func addToClaudeCode() {
        status = "Adding…"
        let cli = cli
        Task.detached {
            let message = Self.runClaudeAdd(cli: cli)
            await MainActor.run { status = message }
        }
    }

    /// Finds `claude` the way a terminal would (the login shell's PATH covers npm, nvm, Homebrew…).
    nonisolated static func runClaudeAdd(cli: String) -> String {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        // Arguments are passed as $1, never pasted into the command text.
        p.arguments = ["-l", "-c", #"command -v claude >/dev/null || exit 127; claude mcp add --scope user neatly -- "$1" mcp"#, "neatly", cli]
        let err = Pipe(); p.standardOutput = Pipe(); p.standardError = err
        do { try p.run() } catch { return "Couldn't run Claude Code" }
        p.waitUntilExit()
        let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        switch p.terminationStatus {
        case 0: return "Added to Claude Code"
        case 127: return "Claude Code not found. Copy the snippet instead."
        default: return text.lowercased().contains("already exists") ? "Already added" : "Claude Code said: " + text.prefix(120)
        }
    }
}

/// First run, in the whole window (Apple's welcome-screen pattern): what Neatly does, which folders,
/// how bold, and whether to sort what's there now. One wide button per step. Everything can change in Settings.
struct Onboarding: View {
    @Environment(Store.self) var store
    var done: () -> Void
    @State var page = 0

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            Group {
                switch page {
                case 0: welcome
                case 1: folders
                case 2: trust
                default: sortNow
                }
            }
            .frame(maxWidth: 480)
            .id(page)
            .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
            Spacer(minLength: 24)
            buttons
        }
        .padding(.horizontal, 40).padding(.bottom, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .animation(.smooth(duration: 0.3), value: page)
    }

    // MARK: Steps

    var welcome: some View {
        VStack(spacing: 40) {
            VStack(spacing: 16) {
                TuckLogo().frame(width: 76, height: 76)
                Text("Welcome to Neatly").font(.system(size: 34, weight: .bold))
            }
            VStack(alignment: .leading, spacing: 26) {
                point("character.cursor.ibeam", "Better names", "“scan0007.pdf” becomes “Auto Insurance Card.pdf”.")
                point("folder.fill", "Filed where they belong", "Next to similar files, in the folders you already have.")
                point("arrow.uturn.backward.circle.fill", "Nothing is ever lost", "Neatly never deletes. One click undoes anything.")
                point("lock.fill", "Private by design", "Runs on this Mac with Apple Intelligence.")
            }
        }
    }

    var folders: some View {
        VStack(spacing: 32) {
            title("Which folders should Neatly look after?", "New files are sorted a few minutes after they arrive.")
            VStack(spacing: 10) {
                ForEach([(store.settings.downloadsDir, "arrow.down.circle.fill"), (store.settings.desktopDir, "menubar.dock.rectangle")], id: \.0) { root, icon in
                    let on = store.settings.watchRoots.contains(root)
                    card(on) {
                        store.update { s in if on { s.watchRoots.removeAll { $0 == root } } else if !s.watchRoots.contains(root) { s.watchRoots.append(root) } }
                    } content: {
                        Image(systemName: icon).font(.system(size: 26)).foregroundStyle(Color.accentColor).frame(width: 34)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(URL(fileURLWithPath: root).lastPathComponent).font(.headline)
                            if Store.cantRead(root) {
                                Text("No access yet: allow it in Privacy & Security").font(.subheadline).foregroundStyle(.orange)
                            } else {
                                Text("\(Self.looseCount(root)) items").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 22))
                            .foregroundStyle(on ? Color.accentColor : Color.secondary.opacity(0.5))
                    }
                }
            }
            Text("Add more folders any time from the sidebar. macOS will ask for access: choose Allow.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    var trust: some View {
        VStack(spacing: 32) {
            title("Should Neatly just do it?", "Only when it's sure. When it isn't, it always asks.")
            VStack(spacing: 10) {
                choice(.balanced, "Just do it", recommended: true, "Files land in the right place by themselves. New kinds of folders are suggested first. You can undo anything.")
                choice(.ask, "Ask me first", recommended: false, "Neatly suggests. Nothing moves until you approve.")
            }
        }
    }

    var sortNow: some View {
        let n = loose
        return VStack(spacing: 24) {
            Image(systemName: n > 0 ? "tray.full.fill" : "checkmark.circle.fill").font(.system(size: 56, weight: .light)).foregroundStyle(Color.accentColor)
            title(n > 0 ? "Tidy the \(n) items already here?" : "You're all set",
                  n > 0 ? "You'll see every move and new name first. Nothing changes until you click Tidy." : "Neatly will sort new files as they arrive.")
            let blocked = store.settings.watchRoots.filter(Store.cantRead)
            if !blocked.isEmpty {
                VStack(spacing: 8) {
                    Text("macOS hasn't let Neatly into \(blocked.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: " and ")) yet, so nothing there will be sorted.")
                        .font(.callout).foregroundStyle(.orange).multilineTextAlignment(.center)
                    Button("Open Privacy & Security") { Store.openFilesPrivacy() }.pointerStyle(.link)
                }
            }
        }
    }

    // MARK: Buttons

    var buttons: some View {
        VStack(spacing: 12) {
            Button {
                if page < 3 { page += 1 } else { finish(sort: loose > 0) }
            } label: {
                Text(page == 0 ? "Get Started" : page < 3 ? "Continue" : loose > 0 ? "Tidy" : "Done")
                    .font(.headline).frame(width: 260, height: 26)
            }
            .buttonStyle(.borderedProminent).controlSize(.extraLarge).tint(.accentColor)
            .keyboardShortcut(.defaultAction)
            Group {
                if page == 3 && loose > 0 { Button("Not Now") { finish(sort: false) } }
                else if page > 0 { Button("Back") { page -= 1 } }
                else { Text(" ") }
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary).frame(height: 18)
        }
    }

    // MARK: Pieces

    var loose: Int { store.settings.watchRoots.map(Self.looseCount).reduce(0, +) }

    func title(_ t: String, _ detail: String) -> some View {
        VStack(spacing: 10) {
            Text(t).font(.system(size: 28, weight: .bold)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Text(detail).font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    func point(_ icon: String, _ t: String, _ detail: String) -> some View {
        HStack(alignment: .center, spacing: 18) {
            Image(systemName: icon).font(.system(size: 30)).foregroundStyle(Color.accentColor).frame(width: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(t).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func card<C: View>(_ on: Bool, _ action: @escaping () -> Void, @ViewBuilder content: () -> C) -> some View {
        Button(action: action) {
            HStack(spacing: 14) { content() }
                .padding(.horizontal, 18).padding(.vertical, 16).contentShape(.rect)
                .background(Color.primary.opacity(on ? 0.07 : 0.035), in: .rect(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(on ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: on ? 2 : 1))
        }
        .buttonStyle(.plain)
    }

    func choice(_ level: TrustLevel, _ t: String, recommended: Bool, _ detail: String) -> some View {
        let on = (level == .ask) == (store.settings.trust == .ask)
        return card(on) { store.update { $0.trust = level } } content: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(t).font(.headline)
                    if recommended {
                        Text("Recommended").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 8).padding(.vertical, 2).background(Color.accentColor.opacity(0.14), in: .capsule)
                    }
                }
                Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 22))
                .foregroundStyle(on ? Color.accentColor : Color.secondary.opacity(0.5))
        }
    }

    /// Visible items at the top of a folder (what a first tidy would look at).
    static func looseCount(_ root: String) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).filter { !$0.hasPrefix(".") }.count
    }

    func finish(sort: Bool) {
        // Finishing is what makes this the last first run, whether or not the watcher was already installed.
        if store.settings.watchSince == nil { store.update { $0.watchSince = Date() } }
        if !store.serviceRunning { store.setStartAtLogin(true) }
        done()
        if sort { store.makePlan() }
    }
}

/// The Tuck mark: a sheet tucked into a folder.
struct TuckLogo: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.accentColor.gradient)
            Image(systemName: "tray.and.arrow.down.fill").font(.system(size: 38, weight: .medium)).foregroundStyle(.white)
        }
    }
}
