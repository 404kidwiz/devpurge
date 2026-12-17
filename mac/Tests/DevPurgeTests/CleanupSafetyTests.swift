import XCTest
@testable import DevPurge

private struct OfflineClient: LicenseHTTPClient {
    func postForm(_ url: URL, fields: [String: String]) async throws -> (Data, Int) {
        XCTFail("Trial cleanup must not contact a license server")
        throw URLError(.notConnectedToInternet)
    }
}

private final class FixtureOperations: CleanupOperations, @unchecked Sendable {
    private let lock = NSLock()
    private var commands = [[String]]()
    var calls: [[String]] { lock.withLock { commands } }
    let cache: String
    let trashFolder: URL?

    init(cache: String = "", trashFolder: URL? = nil) {
        self.cache = cache
        self.trashFolder = trashFolder
    }

    func trash(_ url: URL) throws {
        guard let trashFolder else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.moveItem(at: url, to: trashFolder.appendingPathComponent(url.lastPathComponent))
    }

    func run(_ command: [String], in directory: URL) -> (stdout: String, exitCode: Int32) {
        lock.withLock { commands.append(command) }
        return (cache, 0)
    }
}

final class CleanupSafetyTests: XCTestCase {
    private let fm = FileManager.default
    private var home: URL!

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("dp-\(UUID())")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: home)
    }

    private func folder(_ path: String) throws -> URL {
        let url = home.appendingPathComponent(path)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func scanner(failing: String? = nil, invalid: String? = nil, open: String = "/fixture/idle") -> TargetScanner {
        let inspector = ProcessInspector(inventoryCommand: { args, _ in
            let executable = URL(fileURLWithPath: args[0]).lastPathComponent
            if executable == invalid { return ("malformed", 0) }
            let status: Int32 = executable == failing ? -1 : 0
            switch executable {
            case "ps": return ("fixture", status)
            case "lsof": return ("cfixture\nn\(open)\n", status)
            case "hdiutil": return ("<plist version=\"1.0\"><dict><key>images</key><array/></dict></plist>", status)
            default: return ("", -1)
            }
        }, isRunning: { _ in false })
        inspector.refresh()
        let registry = AppRegistry(appRoots: [home.appendingPathComponent("Applications")])
        registry.refresh()
        return TargetScanner(homeDirectory: home, appRegistry: registry, processInspector: inspector)
    }

    func testFailedOrIncompleteInventoryRequiresReview() {
        for tool in ["ps", "lsof", "hdiutil"] {
            let inspector = scanner(failing: tool).processInspector
            XCTAssertEqual(inspector.active(path: "/fixture", bundle: nil)?.status, .review, tool)
        }
        for tool in ["lsof", "hdiutil"] {
            XCTAssertEqual(scanner(invalid: tool).processInspector.active(path: "/fixture", bundle: nil)?.status, .review)
        }
        let inspector = scanner().processInspector
        XCTAssertNil(inspector.active(path: "/elsewhere", bundle: nil))
        XCTAssertEqual(inspector.active(path: "/fixture", bundle: nil)?.status, .inUse)
    }

    private func staleEnvironment() throws -> (DevPurgeConfig, Target) {
        let project = try folder("project")
        let venv = try folder("project/venv")
        try Data("home = /fixture\n".utf8).write(to: venv.appendingPathComponent("pyvenv.cfg"))
        try Data().write(to: project.appendingPathComponent("requirements.txt"))
        try age(venv, project)
        let config = DevPurgeConfig(projectScanRoots: [home.path])
        try config.save(to: home)
        let target = try XCTUnwrap(scanner().collectProjectTargets(config: config).first)
        XCTAssertEqual(target.status, .eligible)
        return (config, target)
    }

    private func age(_ paths: URL...) throws {
        for url in paths {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -30 * 86400)], ofItemAtPath: url.path)
        }
    }

    func testParentManifestAloneCannotAuthorizeVenvDeletion() throws {
        let (config, target) = try staleEnvironment()
        let path = URL(fileURLWithPath: target.path)
        let marker = path.appendingPathComponent("pyvenv.cfg")
        try fm.removeItem(at: marker)
        try age(path, path.deletingLastPathComponent())
        let engine = scanner()
        XCTAssertEqual(engine.collectProjectTargets(config: config).first?.status, .review)
        let result = SafetyExecutor(scanner: engine, operations: FixtureOperations()).executeItem(
            target: target, rescue: true, config: config)
        XCTAssertTrue(result.status.hasPrefix("SKIPPED"))
        XCTAssertTrue(fm.fileExists(atPath: path.path))
        try Data("unrelated".utf8).write(to: marker)
        try age(path, path.deletingLastPathComponent())
        XCTAssertEqual(engine.collectProjectTargets(config: config).first?.status, .review)
        try fm.removeItem(at: marker)
        let elsewhere = home.appendingPathComponent("other.cfg")
        try Data("home = /fixture".utf8).write(to: elsewhere)
        try fm.createSymbolicLink(at: marker, withDestinationURL: elsewhere)
        try age(path, path.deletingLastPathComponent())
        XCTAssertEqual(engine.collectProjectTargets(config: config).first?.status, .review)
    }

    func testSystemTrashRoundTrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DEVPURGE_TEST_SYSTEM_TRASH"] == "1",
                          "Opt in to moving a single disposable fixture to macOS Trash.")
        // Capture the exact destination returned by macOS. Never list Trash or guess a filename.
        final class SystemTrash: CleanupOperations, @unchecked Sendable {
            let source: URL
            private let lock = NSLock()
            private var destination: URL?
            var trashed: URL? { lock.withLock { destination } }

            init(_ source: URL) { self.source = source }

            func trash(_ url: URL) throws {
                guard url.path == source.path else { throw CocoaError(.fileWriteNoPermission) }
                var result: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &result)
                lock.withLock { destination = result as URL? }
            }

            func run(_ command: [String], in directory: URL) -> (stdout: String, exitCode: Int32) {
                XCTFail("A Trash move must not run a native prune")
                return ("", 1)
            }
        }
        let (config, target) = try staleEnvironment()
        let source = home.appendingPathComponent("project/venv")
        let neighbor = home.appendingPathComponent("project/requirements.txt")
        let marker = source.appendingPathComponent("pyvenv.cfg")
        let original = try Data(contentsOf: marker)
        let untouched = try Data(contentsOf: neighbor)
        let op = SystemTrash(source)
        let result = SafetyExecutor(scanner: scanner(), operations: op)
            .executeItem(target: target, rescue: true, config: config)
        XCTAssertTrue(result.success, result.status)
        let trashed = try XCTUnwrap(op.trashed)
        XCTAssertFalse(fm.fileExists(atPath: source.path))
        // A move refuses to replace an intervening file at the original path.
        try fm.moveItem(at: trashed, to: source)
        XCTAssertEqual(try Data(contentsOf: marker), original)
        XCTAssertEqual(try Data(contentsOf: neighbor), untouched)
    }

    func testTrashFailureNeverFallsBackOrContinues() throws {
        let (config, target) = try staleEnvironment()
        let executor = SafetyExecutor(scanner: scanner(), operations: FixtureOperations())
        let results = executor.executePlan(targets: [target, target], rescue: true, config: config)
        XCTAssertTrue(results[0].status.hasPrefix("FAILED"))
        XCTAssertTrue(results[1].status.hasPrefix("SKIPPED"))
        XCTAssertTrue(fm.fileExists(atPath: target.path))
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent(".Trash").path))
    }

    func testRecheckStopsOnNewActivityOrInvalidSettings() throws {
        let (config, target) = try staleEnvironment()
        let trash = try folder("fake-trash")
        let operations = FixtureOperations(trashFolder: trash)
        for engine in [scanner(open: target.path + "/file"), scanner(failing: "hdiutil")] {
            let executor = SafetyExecutor(scanner: engine, operations: operations)
            XCTAssertFalse(executor.executeItem(target: target, rescue: true, config: config).success)
        }
        try Data("{".utf8).write(to: home.appendingPathComponent(".devpurge.json"))
        let executor = SafetyExecutor(scanner: scanner(), operations: operations)
        XCTAssertFalse(executor.executeItem(target: target, rescue: true, config: config).success)
        XCTAssertTrue(fm.fileExists(atPath: target.path))
    }

    private func app(_ prefix: String, bundle: String, version: String, padding: Int = 0) throws {
        let contents = try folder("\(prefix)/OpenCode.app/Contents")
        let data = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": bundle, "CFBundleShortVersionString": version,
            "padding": String(repeating: "x", count: padding)
        ], format: .binary, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
    }

    func testUpdaterArchivesRequireUniqueOwnerAndComparableVersion() throws {
        try app("Applications", bundle: "fixture.app", version: "2.0")
        let staging = try folder("staging")
        let cache = try folder("Library/Caches/@opencode-aidesktop-updater/pending")
        for (name, bundle, version) in [("old", "fixture.app", "1"), ("new", "fixture.app", "3"),
                                        ("other", "other.app", "1"), ("malformed", "fixture.app", "1..2"),
                                        ("oversized", "fixture.app", "1")] {
            try app("staging", bundle: bundle, version: version, padding: name == "oversized" ? 1_048_576 : 0)
            let archive = cache.appendingPathComponent(name + ".zip")
            let result = ProcessInspector.runCommand(["/usr/bin/zip", "-q", archive.path, "OpenCode.app/Contents/Info.plist"],
                                                     currentDirectoryURL: staging)
            XCTAssertEqual(result.exitCode, 0)
            try age(archive)
        }
        let engine = scanner()
        let targets = engine.collectInstallerTargets()
        XCTAssertEqual(targets.count, 5)
        XCTAssertEqual(targets.filter { $0.status == .eligible }.map(\.displayName), ["old.zip"])
        try app("otherApps", bundle: "different.bundle", version: "5")
        let registry = AppRegistry(appRoots: [home.appendingPathComponent("Applications"), home.appendingPathComponent("otherApps")])
        registry.refresh()
        XCTAssertNil(registry.findByAppName("OpenCode"))
    }

    func testPruneRejectsRescueAndMismatchedToolPath() throws {
        let path = try folder(".cache/uv")
        let engine = scanner()
        let target = try XCTUnwrap(engine.collectReviewTargets().first)
        let ops = FixtureOperations(cache: "/fixture/other")
        let executor = SafetyExecutor(scanner: engine, operations: ops)
        XCTAssertFalse(executor.executeItem(target: target, rescue: true, config: .init()).success)
        XCTAssertTrue(ops.calls.isEmpty)
        XCTAssertFalse(executor.executeItem(target: target, rescue: false, config: .init()).success)
        XCTAssertEqual(ops.calls, [["uv", "cache", "dir"]])
        XCTAssertTrue(fm.fileExists(atPath: path.path))
    }

    @MainActor
    func testCancellingPruneRestoresTrashAndPreservesOtherSelections() throws {
        let (_, target) = try staleEnvironment()
        _ = try folder(".npm/_cacache")
        let engine = scanner()
        let prune = try XCTUnwrap(engine.collectReviewTargets().first)
        let ops = FixtureOperations()
        let license = LicenseManager(store: InMemoryLicenseStore(), http: OfflineClient())
        let vm = DevPurgeViewModel(scanner: engine, executor: SafetyExecutor(scanner: engine, operations: ops),
                                   licenseManager: license)
        vm.targets = [target, prune]
        vm.selectAllEligible()
        vm.prepareReview(forPruning: prune)
        XCTAssertEqual(vm.reviewTargets, [prune])
        vm.rescueMode = false
        vm.isReviewPresented = false
        vm.executeCleanup(permanentConfirmed: true)
        XCTAssertTrue(vm.rescueMode)
        XCTAssertEqual(vm.selectedTargets, [target])
        XCTAssertTrue(ops.calls.isEmpty)
        XCTAssertEqual(license.trialUsed, 0)
    }

    @MainActor
    func testPruneNeedsReviewConfirmationAndAvailableTrial() async throws {
        let cache = try folder(".cache/uv")
        let engine = scanner()
        let target = try XCTUnwrap(engine.collectReviewTargets().first)
        let ops = FixtureOperations(cache: cache.path)
        let license = LicenseManager(store: InMemoryLicenseStore(), http: OfflineClient())
        let vm = DevPurgeViewModel(scanner: engine, executor: SafetyExecutor(scanner: engine, operations: ops),
                                   licenseManager: license)
        vm.targets = [target]
        XCTAssertTrue(vm.rescueMode)
        vm.prepareReview(forPruning: target)
        XCTAssertTrue(vm.isReviewPresented)
        XCTAssertFalse(vm.canConfirmReview)
        vm.executeCleanup()
        vm.rescueMode = false
        vm.executeCleanup()
        XCTAssertFalse(vm.isCleaning)
        XCTAssertTrue(ops.calls.isEmpty)
        vm.executeCleanup(permanentConfirmed: true)
        for _ in 0..<100 where vm.isCleaning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(vm.isCleaning)
        XCTAssertTrue(vm.rescueMode)
        XCTAssertEqual(ops.calls, [["uv", "cache", "dir"], ["uv", "cache", "prune"]])
        XCTAssertEqual(license.trialUsed, 1)
        vm.targets = [target]
        vm.prepareReview(forPruning: target)
        vm.rescueMode = false
        license.recordTrialCleanup()
        license.recordTrialCleanup()
        vm.executeCleanup(permanentConfirmed: true)
        XCTAssertTrue(vm.isLicenseSheetPresented)
        XCTAssertFalse(vm.isReviewPresented)
        XCTAssertFalse(vm.isCleaning)
        XCTAssertEqual(ops.calls.count, 2)
    }

    @MainActor
    func testDefaultTrashAndForcedRescueOnlyChargeSuccessfulPlans() async throws {
        let (config, target) = try staleEnvironment()
        var locked = config
        locked.rescueMode = true
        try locked.save(to: home)
        let license = LicenseManager(store: InMemoryLicenseStore(), http: OfflineClient())
        let trash = try folder("fake-trash")
        for destination in [nil, trash] {
            let engine = scanner()
            let operations = FixtureOperations(trashFolder: destination)
            let vm = DevPurgeViewModel(scanner: engine, executor: SafetyExecutor(scanner: engine, operations: operations),
                                      licenseManager: license)
            vm.targets = [target]
            vm.selectAllEligible()
            vm.prepareReview()
            vm.rescueMode = false
            XCTAssertFalse(vm.canConfirmReview)
            vm.rescueMode = true
            vm.executeCleanup()
            for _ in 0..<100 where vm.isCleaning { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(vm.cleanupResults.first?.isSuccess, destination != nil)
            XCTAssertEqual(license.trialUsed, destination == nil ? 0 : 1)
        }
        let data = try Data(contentsOf: trash.appendingPathComponent("venv/pyvenv.cfg"))
        XCTAssertEqual(data, Data("home = /fixture\n".utf8))
    }
}
