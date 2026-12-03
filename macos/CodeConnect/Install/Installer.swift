import CodeConnectKit
import Foundation
import os

/// The app installs CodeConnect itself: the binaries it carries (`Contents/Helpers`) go into the
/// CodeConnect folder's `bin`, and the existing `codeconnect daemon install` starts the daemon and keeps it
/// running at login. When the app's binaries are newer than those installed, they are copied again, under
/// the lock `codeconnect update` takes, and a daemon that restarts itself onto new binaries once no shell is
/// open and no session is starting is left to; an older one is reinstalled. Sessions survive either (each
/// run's agent host outlives the daemon). Never older: the daemon updates itself too (`codeconnect update`,
/// daily and when a newer client speaks), and binaries newer than the app's mean the app is the one to
/// update. Their notices go beside them, as every release archive carries them (`Contents/Resources`).
struct Installer {
    /// `codeconnect` last: a daemon that restarts itself onto the new `ccd` finds the agent host already in place.
    static let binaries = ["cc-agent-host", "ccd", "codeconnect"]
    static let notices = ["LICENSE", "AGENT_HOST_NOTICES"]
    /// A copy or a `daemon install` that failed, as the checklist says it. The system's own words go to the log.
    static let failed = "CodeConnect couldn’t set up its background service. Choose Try Again."
    static let log = Logger(subsystem: "com.codeconnect.mac", category: "setup")

    /// The CodeConnect folder, as the binaries resolve it (`protocol::root_dir`).
    let root: URL
    /// The home whose `.zprofile` carries the PATH block.
    let home: URL
    let helpers: URL
    let resources: URL

    var bin: URL { root.appendingPathComponent("bin") }

    /// For this launch, or nil when it may not install: a test launch installs only into a rig of its
    /// own — a CodeConnect folder it was given and a test label for its daemon's job — so it can never
    /// write the owner's binaries.
    static func forThisLaunch() -> Installer? {
        let environment = ProcessInfo.processInfo.environment
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-CC_") }) {
                guard environment["CODECONNECT_HOME"] != nil,
                    environment["CODECONNECT_LAUNCHD_LABEL"]?.hasPrefix("com.codeconnect.ccd.test-") == true
                else { return nil }
            }
        #endif
        let home = environment["HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        let root = environment["CODECONNECT_HOME"].map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".codeconnect")
        return Installer(
            root: root, home: home,
            helpers: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers"),
            resources: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources"))
    }

    /// Whether this build carries all of its binaries.
    var bundled: Bool {
        Self.binaries.allSatisfy { FileManager.default.isExecutableFile(atPath: helpers.appendingPathComponent($0).path) }
    }

    /// Whether what is installed is newer than the app's release, by `codeconnect --version`, or is that release with
    /// every binary and notice the app's own, byte for byte: then nothing is copied.
    var current: Bool {
        let present = Self.binaries.allSatisfy {
            FileManager.default.isExecutableFile(atPath: bin.appendingPathComponent($0).path)
        }
        guard present, let installed = Self.release(of: bin.appendingPathComponent("codeconnect")),
            let carried = Self.release(of: helpers.appendingPathComponent("codeconnect"))
        else { return false }
        guard installed == carried else { return carried.lexicographicallyPrecedes(installed) }
        return Self.binaries.allSatisfy {
            InstalledCopy.matches(bin.appendingPathComponent($0), bundled: helpers.appendingPathComponent($0))
        } && Self.notices.allSatisfy {
            InstalledCopy.matches(bin.appendingPathComponent($0), bundled: resources.appendingPathComponent($0))
        }
    }

    /// Whether what is installed is newer than the app: the app is the one to update.
    var newerThanApp: Bool {
        guard let installed = Self.release(of: bin.appendingPathComponent("codeconnect")),
            let carried = Self.release(of: helpers.appendingPathComponent("codeconnect"))
        else { return false }
        return carried.lexicographicallyPrecedes(installed)
    }

    /// Copies the binaries and their notices, then starts the daemon; nothing more when what is installed is
    /// current and answers, and no copy still waits on its `daemon install` (`.daemon-install-pending`, kept until
    /// one succeeds, so a daemon still running the old binaries is never taken for the new). Returns what went wrong,
    /// in a sentence, or nil; the error or the CLI's output behind it is logged.
    func install() -> String? {
        guard bundled else { return "This build of CodeConnect doesn’t carry its background service." }
        // The lock `codeconnect update` takes, held while `bin` is read and replaced: the daemon's own update and
        // the app's never write it at once.
        let lock = open(root.appendingPathComponent(".update.lock").path, O_CREAT | O_RDWR, 0o600)
        if lock >= 0 { flock(lock, LOCK_EX) }
        defer { if lock >= 0 { close(lock) } }
        let wasCurrent = current
        // Asked before anything is replaced: a daemon already restarting onto the new files would not answer.
        let restartsItself = !wasCurrent && LocalDaemon.restartsWhenIdle(root: root)
        let pending = bin.appendingPathComponent(".daemon-install-pending")
        do {
            if !wasCurrent {
                try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
                if !restartsItself { try Data().write(to: pending) }
                for name in Self.binaries {
                    let target = bin.appendingPathComponent(name)
                    // Replaced, never written over: macOS caches a binary's signature by its inode, and
                    // an overwritten one is killed on its next start (mac/install.sh).
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.copyItem(at: helpers.appendingPathComponent(name), to: target)
                }
                for name in Self.notices {
                    let target = bin.appendingPathComponent(name)
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.copyItem(at: resources.appendingPathComponent(name), to: target)
                }
            }
        } catch {
            Self.log.error("Installing into bin failed: \(String(describing: error), privacy: .public)")
            return Self.failed
        }
        if wasCurrent, !FileManager.default.fileExists(atPath: pending.path), LocalDaemon.answers(root: root) {
            return nil
        }
        if restartsItself { return nil }
        let (status, output) = Self.run(bin.appendingPathComponent("codeconnect"), ["daemon", "install"])
        guard status == 0 else {
            Self.log.error("codeconnect daemon install exited \(status): \(output, privacy: .public)")
            return Self.failed
        }
        try? FileManager.default.removeItem(at: pending)
        return nil
    }

    /// The release a binary says it is (`codeconnect 0.19.42 (…)` → [0, 19, 42]); nil when it says none.
    static func release(of binary: URL) -> [Int]? {
        let (status, output) = run(binary, ["--version"])
        guard status == 0 else { return nil }
        let words = output.split(separator: " ")
        guard words.count >= 2 else { return nil }
        let parts = words[1].split(separator: ".").map { Int($0) }
        guard parts.count == 3, !parts.contains(nil) else { return nil }
        return parts.compactMap { $0 }
    }

    /// Runs a program to its end with this app's environment, returning its exit status and output.
    @discardableResult
    static func run(_ program: URL, _ arguments: [String]) -> (Int32, String) {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
