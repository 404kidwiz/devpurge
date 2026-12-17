import Foundation
import AppKit

public final class ProcessInspector: @unchecked Sendable {
    public private(set) var processes: String = ""
    public private(set) var openPaths: Set<String> = []
    public private(set) var openPathHolders: [String: String] = [:]
    public private(set) var mountedImages: Set<String> = []
    public private(set) var activityError: String = ""

    private static let spawnLock = NSLock()

    typealias InventoryCommand = @Sendable ([String], TimeInterval) -> (stdout: String, exitCode: Int32)
    private let inventoryCommand: InventoryCommand
    private let isRunning: @Sendable (String) -> Bool

    public convenience init() {
        self.init(inventoryCommand: { args, timeout in Self.runCommand(args, timeout: timeout) },
                  isRunning: { bundle in
                      NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundle }
                  })
    }

    init(inventoryCommand: @escaping InventoryCommand, isRunning: @escaping @Sendable (String) -> Bool) {
        self.inventoryCommand = inventoryCommand
        self.isRunning = isRunning
    }

    /// Runs an external tool without risking a pipe-buffer deadlock when output exceeds 64 KB
    /// or pipe FD inheritance across concurrent process launches.
    public static func runCommand(_ args: [String], currentDirectoryURL: URL? = nil, timeout: TimeInterval = 15) -> (stdout: String, exitCode: Int32) {
        let result = runData(args, currentDirectoryURL: currentDirectoryURL, timeout: timeout)
        guard let output = String(data: result.stdout, encoding: .utf8) else { return ("", -1) }
        return (output, result.exitCode)
    }

    /// Return complete output only. Bound memory when inspecting compressed metadata.
    static func runData(_ args: [String], currentDirectoryURL: URL? = nil, timeout: TimeInterval = 15,
                        limit: Int = 64 * 1024 * 1024) -> (stdout: Data, exitCode: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        if let cwd = currentDirectoryURL {
            process.currentDirectoryURL = cwd
        }

        // Augment PATH for GUI .app bundles launched by LaunchServices so homebrew/nvm/volta tools resolve.
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extraPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/Library/pnpm",
            "\(home)/.volta/bin",
            "\(home)/.nvm/current/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (extraPaths + [existingPath]).joined(separator: ":")
        if args.first == "/usr/bin/unzip" {
            for key in ["UNZIP", "UNZIPOPT", "ZIPINFO", "ZIPINFOOPT"] { env[key] = nil }
        }
        process.environment = env

        spawnLock.lock()
        let outPipe = Pipe()
        let readHandle = outPipe.fileHandleForReading
        let writeHandle = outPipe.fileHandleForWriting
        _ = fcntl(readHandle.fileDescriptor, F_SETFD, FD_CLOEXEC)
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        let launched: Bool
        do {
            try process.run()
            launched = true
        } catch {
            launched = false
        }
        try? writeHandle.close()
        spawnLock.unlock()

        guard launched else {
            try? readHandle.close()
            return (Data(), -1)
        }

        final class DataBox: @unchecked Sendable { var data: Data? }
        let box = DataBox()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { try? readHandle.close(); readGroup.leave() }
            do {
                var data = Data()
                while let chunk = try readHandle.read(upToCount: 65_536), !chunk.isEmpty {
                    guard chunk.count <= limit - data.count else { return }
                    data.append(chunk)
                }
                box.data = data
            } catch { return }
        }

        let exitGroup = DispatchGroup()
        exitGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            process.waitUntilExit()
            exitGroup.leave()
        }

        if exitGroup.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = exitGroup.wait(timeout: .now() + 1)
            return (Data(), -1)
        }

        guard readGroup.wait(timeout: .now() + timeout) == .success,
              let output = box.data else { return (Data(), -1) }
        return (output, process.terminationStatus)
    }

    /// Passive macOS system daemons that memory-map bundle localization tables (.strings / .loctable)
    /// without actually running or mutating the cached bundle.
    private static let passiveSystemCommands: Set<String> = [
        "Notificat",
        "NotificationCenter",
        "usernoted",
        "lsd",
        "iconservicesagent"
    ]

    public func refresh() {
        activityError = ""
        openPaths = []
        openPathHolders = [:]
        mountedImages = []

        processes = ""
        let psResult = inventoryCommand(["/bin/ps", "-axo", "args="], 15)
        if psResult.exitCode != 0 || psResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            activityError = "process inventory unavailable"
            return
        }
        processes = psResult.stdout

        // Exclude passive working-directory fds (-d ^cwd) and capture command + path (-F cn)
        // so we can ignore passive NotificationCenter localization reads and identify active holders.
        let lsofResult = inventoryCommand(["/usr/sbin/lsof", "-w", "-nP", "-d", "^cwd", "-F", "cn"], 20)
        guard lsofResult.exitCode == 0, !lsofResult.stdout.isEmpty else {
            activityError = "open-file inventory unavailable"
            return
        }
        do {
            let lines = lsofResult.stdout.split(separator: "\n")
            var paths = Set<String>()
            var holders: [String: String] = [:]
            var currentCommand = ""
            for line in lines {
                if line.hasPrefix("c") {
                    currentCommand = String(line.dropFirst())
                } else if line.hasPrefix("n") {
                    let filePath = String(line.dropFirst())
                    guard filePath.hasPrefix("/") else { continue }
                    if Self.passiveSystemCommands.contains(currentCommand) &&
                        (filePath.hasSuffix(".strings") || filePath.hasSuffix(".loctable") || filePath.hasSuffix(".icns")) {
                        continue
                    }
                    paths.insert(filePath)
                    if !currentCommand.isEmpty && holders[filePath] == nil {
                        holders[filePath] = currentCommand
                    }
                }
            }
            guard !paths.isEmpty else {
                activityError = "open-file inventory incomplete"
                return
            }
            openPaths = paths
            openPathHolders = holders
        }

        let hdiResult = inventoryCommand(["/usr/bin/hdiutil", "info", "-plist"], 15)
        guard hdiResult.exitCode == 0,
              let plist = try? PropertyListSerialization.propertyList(from: Data(hdiResult.stdout.utf8), format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else {
            activityError = "mounted-image inventory unavailable"
            return
        }
        for item in images {
            guard let path = item["image-path"] as? String, !path.isEmpty else {
                activityError = "mounted-image inventory incomplete"
                return
            }
            mountedImages.insert(path)
        }
    }

    public func active(path: String, bundle: String?, appPaths: [String] = []) -> (status: TargetStatus, reason: String)? {
        if !activityError.isEmpty {
            return (.review, activityError)
        }

        let prefix = path.hasSuffix("/") ? path : path + "/"
        if let matchedOpenPath = openPaths.first(where: { $0 == path || $0.hasPrefix(prefix) }) {
            if let holder = openPathHolders[matchedOpenPath], !holder.isEmpty {
                return (.inUse, "Open files or a mounted disk image (\(holder))")
            }
            return (.inUse, "Open files or a mounted disk image")
        }
        if mountedImages.contains(where: { $0 == path || $0.hasPrefix(prefix) }) {
            return (.inUse, "Open files or a mounted disk image")
        }

        if let bundle = bundle {
            if appPaths.isEmpty {
                return (.review, "Owning app could not be identified")
            }
            let isRunningInPs = appPaths.contains { appPath in
                let target = appPath.hasSuffix("/") ? appPath : appPath + "/"
                return processes.contains(target)
            }
            if isRunning(bundle) || isRunningInPs {
                return (.inUse, "Owning app is running")
            }
            if Self.updaterRunning(processes: processes, bundle: bundle, appPaths: appPaths) {
                return (.inUse, "An app updater is running")
            }
        }

        return nil
    }

    /// Only the owning app's updater can be rewriting its caches or installers.
    /// Sparkle and ShipIt name the app's bundle id or .app path in their command
    /// line; an unrelated updater (e.g. Tailscale's) must not block every target.
    public static func updaterRunning(processes: String, bundle: String, appPaths: [String]) -> Bool {
        processes.split(separator: "\n").contains { line in
            ["Autoupdate", "ShipIt", "org.sparkle-project"].contains { line.contains($0) } &&
                (line.contains(bundle) || appPaths.contains { line.contains($0) })
        }
    }

    public var isPackageManagerRunning: Bool {
        let pattern = #"\b(?:pnpm|npm)(?:\.cjs|\.js)?\s+(?:install|add|update|prune|store)\b"#
        return processes.range(of: pattern, options: .regularExpression) != nil
    }
}
