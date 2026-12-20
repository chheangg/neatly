import Foundation

/// Runs `neatly watch` at login as a per-user LaunchAgent. The binary is copied into Neatly's
/// home so rebuilding the repo never breaks the running service. `neatly install` / `uninstall`.
public struct WatchService {
    public static let label = "app.neatly.watch"
    public let paths: AppPaths

    public init(paths: AppPaths = AppPaths()) { self.paths = paths }

    public var binary: URL { paths.home.appendingPathComponent("bin/neatly") }
    public var log: URL { paths.home.appendingPathComponent("watch.log") }
    public var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(Self.label).plist")
    }

    public var isInstalled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    public var isRunning: Bool {
        let out = Self.run("/bin/launchctl", ["print", "gui/\(getuid())/\(Self.label)"])
        return out.status == 0 && out.text.contains("state = running")
    }

    /// Copy `executable` in, write the agent, (re)load it. Returns the plist path.
    @discardableResult
    public func install(executable: URL, interval: Int = 15) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: binary.path) { try fm.removeItem(at: binary) } // our own copy, not a user file
        try fm.copyItem(at: executable, to: binary)
        Self.clearQuarantine(binary)   // a downloaded app's flag comes along with the copy; launchd would kill it
        try fm.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        var env: [String: String] = [:]
        if let h = ProcessInfo.processInfo.environment["NEATLY_HOME"] { env["NEATLY_HOME"] = h }
        let dict: [String: Any] = [
            "Label": Self.label,
            "ProgramArguments": [binary.path, "watch", "--interval", String(interval)],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Background",
            "LowPriorityIO": true,
            "Nice": 10,
            "StandardOutPath": log.path,
            "StandardErrorPath": log.path,
            "EnvironmentVariables": env,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: plist)
        _ = Self.run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(Self.label)"])
        let r = Self.run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plist.path])
        if r.status != 0 { throw NeatlyError.io("launchctl: \(r.text)") }
        return plist
    }

    /// Drop the "downloaded from the internet" flag from Neatly's own command-line tool. Once the person
    /// opened the app (Open Anyway), its bundled tool is theirs to run; with the flag, macOS kills it
    /// on launch, so the background watcher and AI connections would silently fail.
    public static func clearQuarantine(_ url: URL) {
        removexattr(url.path, "com.apple.quarantine", 0)
    }

    public func uninstall() throws {
        _ = Self.run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(Self.label)"])
        if isInstalled { try FileManager.default.removeItem(at: plist) }
    }

    static func run(_ tool: String, _ args: [String]) -> (status: Int32, text: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        guard (try? p.run()) != nil else { return (-1, "could not run \(tool)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
