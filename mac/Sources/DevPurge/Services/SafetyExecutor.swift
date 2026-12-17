import Foundation

public struct CleanupResult: Identifiable, Sendable {
    public let id = UUID()
    public let path: String
    public let status: String
    public let isSuccess: Bool
}

protocol CleanupOperations: Sendable {
    func trash(_ url: URL) throws
    func run(_ command: [String], in directory: URL) -> (stdout: String, exitCode: Int32)
}

private struct MacCleanupOperations: CleanupOperations {
    func trash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    func run(_ command: [String], in directory: URL) -> (stdout: String, exitCode: Int32) {
        ProcessInspector.runCommand(command, currentDirectoryURL: directory, timeout: 60)
    }
}

public final class SafetyExecutor: Sendable {
    private let scanner: TargetScanner
    private let operations: any CleanupOperations

    public convenience init(scanner: TargetScanner) {
        self.init(scanner: scanner, operations: MacCleanupOperations())
    }

    init(scanner: TargetScanner, operations: any CleanupOperations) {
        self.scanner = scanner
        self.operations = operations
    }

    public func executeItem(target: Target, rescue: Bool, config: DevPurgeConfig) -> (status: String, success: Bool) {
        guard (try? DevPurgeConfig.read(from: scanner.homeDirectory)) == config else {
            return ("FAILED: settings changed or unreadable. Check your configuration and scan again.", false)
        }
        if config.ignore.contains(target.category) {
            return ("SKIPPED: group is now ignored", false)
        }
        if config.rescueMode && !rescue {
            return ("SKIPPED: rescue mode is enabled in configuration", false)
        }

        scanner.appRegistry.refresh()
        scanner.processInspector.refresh()
        guard scanner.processInspector.activityError.isEmpty else {
            return ("SKIPPED: \(scanner.processInspector.activityError)", false)
        }
        let liveTargets: [Target]
        switch target.category {
        case "browsers": liveTargets = scanner.collectBrowserTargets()
        case "installers": liveTargets = scanner.collectInstallerTargets()
        case "oldstores": liveTargets = scanner.collectOldStoreTargets()
        case "projects": liveTargets = scanner.collectProjectTargets(config: config)
        case "review": liveTargets = scanner.collectReviewTargets()
        default: return ("REFUSED: unsupported category", false)
        }

        guard let current = liveTargets.first(where: { $0.path == target.path }) else {
            return ("SKIPPED: target changed or disappeared", false)
        }
        guard current.status == target.status, current.command == target.command else {
            return ("SKIPPED: target changed. \(current.reason)", false)
        }

        let url = URL(fileURLWithPath: current.path)
        if let reason = ProtectedPaths.reason(for: url, home: scanner.homeDirectory) {
            return ("REFUSED: protected path (\(reason))", false)
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path), url.resolvingSymlinksInPath().path == url.path else {
            return ("SKIPPED: missing or linked path", false)
        }

        let command: [String]
        if current.status == .review, let spec = current.nativePruneSpec {
            command = spec.command
        } else if current.status == .eligible {
            command = current.command
        } else {
            return ("SKIPPED: \(current.reason)", false)
        }
        if !command.isEmpty {
            if rescue {
                return ("SKIPPED: native pruning cannot be rescued to Trash", false)
            }
            guard !scanner.processInspector.isPackageManagerRunning,
                  scanner.processInspector.active(path: current.path, bundle: nil) == nil else {
                return ("SKIPPED: tooling or files in use", false)
            }
            // pnpm store identity was just rechecked by collectOldStoreTargets.
            // uv and npm may point at a different cache through tool settings.
            if command.first == "uv" || command.first == "npm" {
                let isNpm = command.first == "npm"
                let query = isNpm ? ["npm", "config", "get", "cache"] : ["uv", "cache", "dir"]
                let result = operations.run(query, in: scanner.homeDirectory)
                let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                guard result.exitCode == 0, path.hasPrefix("/"),
                      (isNpm ? path + "/_cacache" : path) == current.path else {
                    return ("SKIPPED: tool cache differs from the reviewed path", false)
                }
            }
            let res = operations.run(command, in: scanner.homeDirectory)
            if res.exitCode == 0 {
                return ("PRUNED", true)
            } else if res.exitCode == -1 {
                return ("FAILED: native command timed out or could not launch", false)
            } else {
                return ("FAILED: native command exited with code \(res.exitCode)", false)
            }
        }

        if rescue {
            do {
                try operations.trash(url)
                return ("MOVED TO TRASH (space not yet freed)", true)
            } catch {
                return ("FAILED: could not move to macOS Trash. \(error.localizedDescription)", false)
            }
        } else {
            do {
                try fm.removeItem(at: url)
                return ("REMOVED", true)
            } catch {
                return ("FAILED: \(error.localizedDescription)", false)
            }
        }
    }

    public func executePlan(targets: [Target], rescue: Bool, config: DevPurgeConfig) -> [CleanupResult] {
        var results = [CleanupResult]()
        var abortRemaining = false

        for target in targets {
            if abortRemaining {
                results.append(CleanupResult(path: target.path, status: "SKIPPED: earlier cleanup failed", isSuccess: false))
                continue
            }

            let outcome = executeItem(target: target, rescue: rescue, config: config)
            results.append(CleanupResult(path: target.path, status: outcome.status, isSuccess: outcome.success))

            if outcome.status.hasPrefix("FAILED:") || outcome.status.hasPrefix("REFUSED:") {
                abortRemaining = true
            }
        }

        return results
    }
}
