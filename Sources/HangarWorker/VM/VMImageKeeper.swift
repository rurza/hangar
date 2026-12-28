import Foundation
import HangarCore
import Logging
import Synchronization

/// Keeps a VM Mac's job images in step with its Xcode, with nobody at the Mac: once `/Applications` holds an Xcode no
/// job image was made from (the App Store replaces it in place), it builds that image, and saves the slot states, in
/// the running worker. No sudo is needed: the worker owns the storage, and the base image, the network filter and the
/// sleep settings are there since `vm setup`.
///
/// - Only the Xcode `vm image build` takes by default (`VMSetupXcode.find`) is looked after. An older one kept next to
///   it for one project is the owner's to image: doing it unasked would cost gigabytes and an hour of a slot.
/// - The Xcode must be complete and unchanged for `stableFor`, so one being installed is not copied, and it is checked
///   again after the copy.
/// - A build takes a slot like a job, since macOS runs two macOS VMs at once. With every slot busy it reserves the next
///   one, so a queue of jobs cannot postpone it for ever; jobs meanwhile use the other slot and the images there are.
/// - It starts only with room for the image, its slot states and a job in every slot above the floor.
/// - An Xcode that needs a newer macOS than the base image has gets a newer base first: the one this Hangar pins by
///   digest, imported as `vm image import` does. When that one is too old as well, nothing is tried; the report says so.
/// - A failure is reported (`VMReport.imageBuild`) and tried again after 5, 15, 45 and then every 120 minutes. The count
///   is on disk before a build starts, so a worker that dies in one does not begin again at once, and is forgotten when
///   the Xcode changes.
/// - On a paused Mac nothing new starts, no slot state either: its owner wants it quiet. A build already running ends,
///   as a job does. Until the server has answered once, the worker does not know whether it is paused.
public final class VMImageKeeper: Sendable {
    /// Everything the keeper does to the outside, so its decisions can be tested without VMs.
    struct Work: Sendable {
        var findXcode: @Sendable () -> VMSetupXcode?
        var fingerprint: @Sendable (_ path: String) -> XcodeFingerprint?
        var build: @Sendable (_ order: Order, _ progress: @escaping @Sendable (String) -> Void) async throws -> VMImage
        var saveState: @Sendable (_ image: VMImage, _ slot: Int, _ progress: @escaping @Sendable (String) -> Void) async throws -> Void
        var freeGB: @Sendable () -> Double
        /// What else keeps VM builds from running (the network filter, the storage): nil when only the image is missing.
        var problem: @Sendable () -> String?
        /// The base image this Hangar trusts: pinned by digest in its code, checked blob by blob on import.
        var pinnedBase: OCIReference?
        var importBase: @Sendable (_ reference: OCIReference, _ name: String, _ progress: @escaping @Sendable (String) -> Void) async throws -> Void
        /// This Mac's macOS ("27.3.1"), which cannot run a newer one in a VM.
        var hostMacOS: String
    }

    /// The image to build: the options are the newest job image's, so jobs find what they had.
    struct Order: Sendable, Equatable {
        var base: String
        var xcodePath: String
        var name: String
        var platforms: [String]
        var diskGB: Int
        var homebrew: Bool
        var metalToolchain: Bool
    }

    /// `images/.auto-build.json`: the failures of the Xcode being imaged.
    struct Record: Codable, Equatable, Sendable {
        static let fileName = ".auto-build.json"
        var xcode: String
        var xcodeBuild: String
        var failures: Int
        var lastError: String?
        var nextAttemptAt: Date?
    }

    static let interval: Duration = .seconds(60)
    /// Between looks for a free slot; a job's own wait polls every second, so the slot is reserved, not raced for.
    static let slotInterval: Duration = .seconds(5)
    static let stableFor: TimeInterval = 120
    static let buildTimeout: Duration = .seconds(3 * 3600)
    static let importTimeout: Duration = .seconds(2 * 3600)
    /// Booting a slot's clone, letting it settle and saving it takes a minute or two.
    static let stateTimeout: Duration = .seconds(20 * 60)
    /// An Xcode still without its main parts after this is not being installed any more.
    static let incompleteFor: TimeInterval = 3600
    static let retryAfter: [TimeInterval] = [300, 900, 2700, 7200]
    /// Two VMs ran already, perhaps the owner's: not a failure.
    static let collisionRetry: TimeInterval = 300
    static let stateRetry: TimeInterval = 1800

    private struct State {
        var info: VMImageBuildInfo?
        /// Work that a restart would destroy is running.
        var busy = false
        /// The worker is about to replace itself: nothing starts.
        var updating = false
        /// What the server last said; nil until it answered.
        var paused: Bool?
        var seen: (fingerprint: XcodeFingerprint, since: Date)?
        var incompleteSince: Date?
        var notBefore: Date?
        /// When to go over the slot states next; nil when they are all saved.
        var statesDue: Date?
    }

    private let host: VMHost
    private let pool: VMSlotPool
    private let work: Work
    private let now: @Sendable () -> Date
    private let state: Mutex<State>
    private let logger = Logger(label: "app.hangar.worker.vm.image")

    init(host: VMHost, pool: VMSlotPool, work: Work, now: @escaping @Sendable () -> Date = Date.init) {
        self.host = host
        self.pool = pool
        self.work = work
        self.now = now
        state = Mutex(State(statesDue: now()))
    }

    public convenience init(host: VMHost, pool: VMSlotPool, doctor: VMDoctor) {
        self.init(host: host, pool: pool, work: Work(
            findXcode: { VMSetupXcode.find() },
            fingerprint: { XcodeFingerprint(path: $0) },
            build: { order, progress in
                try await VMImageBuilder(host: host, progress: progress).build(
                    from: order.base, xcodePath: order.xcodePath, name: order.name, platforms: order.platforms,
                    diskGB: order.diskGB, homebrew: order.homebrew, metalToolchain: order.metalToolchain)
            },
            saveState: { try await VMLauncher(host: host).prepareSlot(image: $0, slot: $1, progress: $2) },
            freeGB: { VMVolume.freeGB(at: host.storage.root) },
            problem: { doctor.problemBesidesImage() },
            pinnedBase: OCIReference(VMImageImporter.defaultVanilla),
            importBase: { reference, name, progress in
                try await VMImageImporter(floorGB: host.settings.floorGB, progress: progress)
                    .importImage(reference, as: name, into: host.storage)
            },
            hostMacOS: {
                let version = ProcessInfo.processInfo.operatingSystemVersion
                return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
            }()))
    }

    // MARK: What others ask

    /// For the machine report.
    public var info: VMImageBuildInfo? { state.withLock { $0.info } }

    /// A heartbeat was answered. Nothing is built before one: until then the worker does not know it is paused.
    public func heard(paused: Bool) { state.withLock { $0.paused = paused } }

    /// A job left its slot's saved state stale: on a paused Mac no VM boots to save it again, and the keeper does it once
    /// builds are resumed. False when the job's runner may do it now.
    public func postponeSlotState() -> Bool {
        state.withLock { state in
            guard state.paused == true else { return false }
            state.statesDue = now()
            return true
        }
    }

    /// Keeps the keeper from starting anything while the worker replaces itself; false when it is in the middle of
    /// something, and the update has to wait for that as it does for a job.
    public func beginUpdate() -> Bool {
        state.withLock { state in
            guard !state.busy else { return false }
            state.updating = true
            return true
        }
    }

    public var isBusy: Bool { state.withLock { $0.busy } }

    public func endUpdate() { state.withLock { $0.updating = false } }

    private func beginWork() -> Bool {
        state.withLock { state in
            guard !state.updating else { return false }
            state.busy = true
            return true
        }
    }

    private func endWork() { state.withLock { $0.busy = false } }

    // MARK: The loop

    /// Until the task is cancelled; a build in flight then stops its VM and deletes what it assembled before this returns.
    public func run() async {
        while !Task.isCancelled {
            let pause = await tick()
            do { try await host.clock.sleep(for: pause) } catch { break }
        }
        pool.cancelReservation()
    }

    /// One look at the Mac and whatever it asks for; returns how long to wait before the next.
    func tick() async -> Duration {
        await saveStates()
        guard !Task.isCancelled else { return Self.interval }
        let pause = await keepImage()
        if pause != Self.slotInterval { pool.cancelReservation() }
        return pause
    }

    private func set(_ info: VMImageBuildInfo?) { state.withLock { $0.info = info } }

    private func keepImage() async -> Duration {
        let now = now()
        guard let xcode = work.findXcode(), let fingerprint = work.fingerprint(xcode.path) else {
            // None, or one being replaced this moment.
            state.withLock { $0.seen = nil }
            set(nil)
            return Self.interval
        }
        let images = host.images().map(\.metadata)
        if images.contains(where: { $0.isMade(from: xcode) }) {
            if info != nil || record() != nil { forget() }
            set(nil)
            return Self.interval
        }
        // The checklist says what is wrong, and a build would fail for the same reason.
        guard work.problem() == nil else {
            set(nil)
            return Self.interval
        }
        var info = VMImageBuildInfo(state: VMImageBuildInfo.waiting, xcode: xcode.version, xcodeBuild: xcode.build)
        let name = VMImageBuilder.defaultName(version: xcode.version, build: xcode.build, storage: host.storage)
        let assembling = VMPartialLock.heldPartials(in: host.storage)
        if !assembling.isEmpty {
            // `vm image build` or an import, by hand: this image, or perhaps this one under another name.
            if assembling.contains(name) { info.state = VMImageBuildInfo.building }
            set(info)
            return Self.interval
        }
        let failed = record().flatMap { $0.xcodeBuild == xcode.build && $0.xcode == xcode.version ? $0 : nil }
        info.failures = failed?.failures ?? 0
        info.error = failed?.lastError
        if let failed, let next = failed.nextAttemptAt, next > now {
            info.state = VMImageBuildInfo.failed
            info.nextAttemptAt = next
            set(info)
            return Self.interval
        }
        let incompleteSince = state.withLock { state in
            state.incompleteSince = fingerprint.isComplete ? nil : (state.incompleteSince ?? now)
            return state.incompleteSince
        }
        var plan = plan(xcode, name: name, images: images)
        if let incompleteSince, now.timeIntervalSince(incompleteSince) >= Self.incompleteFor {
            plan = .blocked("\(xcode.path) is not completely installed: install it again")
        }
        if case .blocked(let reason) = plan {
            // Looked at again every minute: nothing was tried, so nothing is counted.
            info.state = VMImageBuildInfo.failed
            info.error = reason
            info.setupHelps = false
            set(info)
            return Self.interval
        }
        let (paused, notBefore, since) = state.withLock { state in
            if state.seen?.fingerprint != fingerprint { state.seen = (fingerprint, now) }
            return (state.paused, state.notBefore, state.seen?.since ?? now)
        }
        set(info)
        guard paused == false, fingerprint.isComplete, now.timeIntervalSince(since) >= Self.stableFor,
            notBefore.map({ $0 <= now }) ?? true
        else { return Self.interval }
        if case .importBase(let reference, let base) = plan {
            // No VM runs for this, so no slot is taken; the next look builds from it.
            guard beginWork() else { return Self.interval }
            defer { endWork() }
            return await importBase(reference, as: base, xcode: xcode, info: info, before: failed) ? .seconds(1) : Self.interval
        }
        guard case .build(let order) = plan else { return Self.interval }
        guard let slot = pool.acquireForMaintenance() else { return Self.slotInterval }
        guard beginWork() else {
            pool.release(slot)
            return Self.interval
        }
        defer {
            pool.release(slot)
            endWork()
        }
        await build(order, xcode: xcode, slot: slot, info: info, before: failed)
        return Self.interval
    }

    private enum Plan {
        case build(Order)
        /// The base images there are have too old a macOS for the Xcode.
        case importBase(OCIReference, name: String)
        /// Something else has to change first.
        case blocked(String)
    }

    private func plan(_ xcode: VMSetupXcode, name: String, images: [VMImageMetadata]) -> Plan {
        guard let newest = VMSetupFacts.newestBaseImage(in: images) else {
            return .blocked("there is no base macOS image to build it from: run `\(WorkerCommandLine.current().vmSetup)`")
        }
        let base = VMSetupFacts.newestBaseImage(in: images, needing: xcode.minimumMacOS)
        let previous = images.filter(\.isJobImage).max { $0.createdAt < $1.createdAt }
        let size = previous.flatMap {
            try? FileManager.default.attributesOfItem(atPath: host.storage.image($0.name).disk)[.size] as? NSNumber
        }
        let order = Order(
            base: (base ?? newest).name, xcodePath: xcode.path, name: name, platforms: Self.platforms(of: previous?.simulatorRuntimes ?? []),
            diskGB: max(VMImageBuilder.defaultDiskGB, Int(((size?.doubleValue ?? 0) / 1_000_000_000).rounded(.up))),
            homebrew: previous?.homebrew ?? false, metalToolchain: previous?.metalToolchain ?? false)
        if base == nil, let reason = pinnedBaseProblem(xcode, newest: newest) { return .blocked(reason) }
        let needed = Self.requiredGB(order, settings: host.settings) + (base == nil ? VMSetup.baseImageGB : 0)
        let free = Int(work.freeGB())
        guard free >= needed else {
            return .blocked("only \(free) GB free for VMs, and the image needs \(needed) GB (with the floor of \(host.settings.floorGB) GB)")
        }
        guard base == nil, let pinned = work.pinnedBase else { return .build(order) }
        return .importBase(pinned, name: "vanilla-" + (pinned.tag ?? "image"))
    }

    /// Why the pinned base does not help an Xcode that needs a newer macOS than `newest` has, or nil when it does. Only
    /// the image pinned in this Hangar is ever imported unasked, so another one takes a newer Hangar.
    private func pinnedBaseProblem(_ xcode: VMSetupXcode, newest: VMImageMetadata) -> String? {
        let needs = xcode.minimumMacOS ?? "?"
        let start = "Xcode \(xcode.version) needs macOS \(needs), and the base image \(newest.name) has \(newest.macOS): "
        guard let pinned = work.pinnedBase, pinned.digest != nil, let tag = pinned.tag, !XcodeVersion.isOlder(tag, than: needs) else {
            return start + "this version of Hangar has no newer one. Update Hangar once it does, or import one with `\(WorkerCommandLine.current().asWorker("vm", "image", "import", "<image>@sha256:<digest>"))`; the worker then goes on by itself"
        }
        guard !XcodeVersion.isOlder(work.hostMacOS, than: tag) else {
            return start + "the newer one has macOS \(tag), which this Mac cannot run before it is updated from macOS \(work.hostMacOS)"
        }
        return nil
    }

    /// ["iOS 27.2", "iOS 26.4", "watchOS 27.0"] → ["iOS", "watchOS"]: the new Xcode's own version of each is downloaded.
    static func platforms(of runtimes: [String]) -> [String] {
        ["iOS", "watchOS", "tvOS", "visionOS"].filter { platform in runtimes.contains { $0.hasPrefix(platform + " ") } }
    }

    /// What the image and its slot states add, room for a job in every slot (they run beside the build, and in the slot
    /// it held right after), and the floor.
    static func requiredGB(_ order: Order, settings: VMSettings) -> Int {
        VMSetup.jobImageGB + order.platforms.count * 17 + (order.metalToolchain ? 3 : 0) + (order.homebrew ? 1 : 0)
            + settings.slots * settings.memoryGB + settings.slots * settings.jobReserveGB + settings.floorGB
    }

    private func build(_ order: Order, xcode: VMSetupXcode, slot: Int, info: VMImageBuildInfo, before: Record?) async {
        logger.notice("Xcode \(xcode.version) (\(xcode.build)) has no VM image: building \(order.name) in slot \(slot)")
        await attempt("build VM image \(order.name)", xcode: xcode, info: info, before: before) { [self] in
            let image = try await withTimeLimit(Self.buildTimeout, clock: host.clock, error: Self.tookTooLong(Self.buildTimeout)) { [work, logger] in
                try await work.build(order) { logger.info("\($0)") }
            }
            guard image.metadata.isMade(from: xcode) else {
                throw VMError.failed("the image holds Xcode \(image.metadata.xcode ?? "?") (\(image.metadata.xcodeBuild ?? "?")), not \(xcode.build)")
            }
            logger.notice("built VM image \(image.metadata.name): jobs asking for Xcode \(xcode.version) run in it from now on")
            // The held slot first, the others as they come free: a job there cold-boots until then.
            let paused = state.withLock { state in
                state.statesDue = now()
                return state.paused == true
            }
            guard !paused else { return }
            var info = info
            info.state = VMImageBuildInfo.savingStates
            info.error = nil
            info.failures = 0
            set(info)
            await saveState(image, slot: slot)
        }
    }

    /// True once the base is there.
    private func importBase(
        _ reference: OCIReference, as name: String, xcode: VMSetupXcode, info: VMImageBuildInfo, before: Record?
    ) async -> Bool {
        logger.notice("Xcode \(xcode.version) needs macOS \(xcode.minimumMacOS ?? "?"): importing \(reference) as \(name)")
        return await attempt("import the base image \(name)", xcode: xcode, info: info, before: before) { [work, logger, host] in
            try await withTimeLimit(Self.importTimeout, clock: host.clock, error: Self.tookTooLong(Self.importTimeout)) {
                try await work.importBase(reference, name) { logger.info("\($0)") }
            }
        }
    }

    private static func tookTooLong(_ limit: Duration) -> VMError {
        .failed("it took longer than \(limit.components.seconds / 60) minutes")
    }

    /// Does `body` as one attempt at the image: counted before it starts (should the worker die in it, the next one
    /// waits like after any failure), forgotten when it succeeds or nobody is to blame, reported when it fails.
    @discardableResult
    private func attempt(
        _ what: String, xcode: VMSetupXcode, info: VMImageBuildInfo, before: Record?, _ body: () async throws -> Void
    ) async -> Bool {
        var info = info
        info.state = VMImageBuildInfo.building
        info.startedAt = now()
        set(info)
        let failures = (before?.failures ?? 0) + 1
        func failure(_ error: String) -> Record {
            Record(
                xcode: xcode.version, xcodeBuild: xcode.build, failures: failures, lastError: error,
                nextAttemptAt: now().addingTimeInterval(Self.retryAfter[min(failures, Self.retryAfter.count) - 1]))
        }
        save(failure("the worker ended while it built the image"))
        do {
            try await body()
            forget()
            set(nil)
            return true
        } catch {
            info.startedAt = nil
            info.state = VMImageBuildInfo.waiting
            if Task.isCancelled {
                // The worker stops: not the image's fault, so the next worker starts at once.
                restore(before)
                logger.notice("did not \(what): the worker is stopping")
            } else if case VMError.tooManyVMs = error {
                restore(before)
                state.withLock { $0.notBefore = now().addingTimeInterval(Self.collisionRetry) }
                logger.notice("could not \(what) yet: \(error)")
            } else if case VMImageBuildError.xcodeChanged = error {
                restore(before)
                state.withLock { $0.seen = nil }
                logger.notice("could not \(what) yet: \(error)")
            } else if case VMImageBuildError.beingBuilt = error {
                restore(before)
                logger.notice("\(error)")
            } else {
                let reason = "\(error)"
                let record = failure(reason)
                save(record)
                info.state = VMImageBuildInfo.failed
                info.error = reason
                info.failures = failures
                info.nextAttemptAt = record.nextAttemptAt
                logger.error("could not \(what) (attempt \(failures)): \(reason); trying again at \(record.nextAttemptAt.map { "\($0)" } ?? "?")")
            }
            set(info)
            return false
        }
    }

    // MARK: Slot states

    /// Saves the state of every slot of every job image that has none or a stale one (after an image build, a macOS
    /// update, a crash), each while holding the slot so no job uses it meanwhile. One a job holds is left for the next
    /// look; a failure for half an hour, and jobs there cold-boot.
    private func saveStates() async {
        let (statesDue, paused) = state.withLock { ($0.statesDue, $0.paused) }
        guard paused == false, let due = statesDue, due <= now(), work.problem() == nil else { return }
        var retry: Date?
        for image in host.images().filter(\.metadata.isJobImage) {
            for slot in 0..<pool.count where Self.needsState(image, slot: slot, host: host) {
                // Still due when the worker stops or builds are paused meanwhile.
                guard !Task.isCancelled, state.withLock({ $0.paused }) == false else { return }
                guard beginWork() else { return }
                defer { endWork() }
                guard pool.acquireForMaintenance(slot) else {
                    retry = retry ?? now()
                    continue
                }
                defer { pool.release(slot) }
                if !(await saveState(image, slot: slot)) { retry = now().addingTimeInterval(Self.stateRetry) }
            }
        }
        state.withLock { $0.statesDue = retry }
    }

    static func needsState(_ image: VMImage, slot: Int, host: VMHost) -> Bool {
        let state = VMDoctor.slotState(image: image, slot: slot, host: host)
        return state.hasPrefix("no saved state") || state.hasPrefix("stale")
    }

    @discardableResult
    private func saveState(_ image: VMImage, slot: Int) async -> Bool {
        logger.info("saving \(image.metadata.name) slot \(slot)'s state")
        do {
            try await withTimeLimit(Self.stateTimeout, clock: host.clock, error: Self.tookTooLong(Self.stateTimeout)) { [work, logger] in
                try await work.saveState(image, slot) { logger.info("\($0)") }
            }
            return true
        } catch {
            if !Task.isCancelled { logger.error("could not save \(image.metadata.name) slot \(slot)'s state: \(error); its jobs cold-boot") }
            return false
        }
    }

    // MARK: The record

    private static func recordPath(_ storage: VMStorage) -> String { storage.images + "/" + Record.fileName }

    private func record() -> Record? { try? VMBundleFile.read(Record.self, at: Self.recordPath(host.storage)) }

    private func save(_ record: Record) {
        do { try VMBundleFile.write(record, to: Self.recordPath(host.storage)) } catch {
            logger.error("could not write \(Self.recordPath(host.storage)): \(error)")
        }
    }

    private func restore(_ record: Record?) { if let record { save(record) } else { forget() } }

    private func forget() { try? FileManager.default.removeItem(atPath: Self.recordPath(host.storage)) }

    /// What `vm status`, another process, can tell: a build that runs, or the last failure.
    public static func recorded(host: VMHost, xcode: VMSetupXcode? = VMSetupXcode.find()) -> VMImageBuildInfo? {
        guard let xcode, !host.images().contains(where: { $0.metadata.isMade(from: xcode) }) else { return nil }
        let name = VMImageBuilder.defaultName(version: xcode.version, build: xcode.build, storage: host.storage)
        if VMPartialLock.heldPartials(in: host.storage).contains(name) {
            return VMImageBuildInfo(state: VMImageBuildInfo.building, xcode: xcode.version, xcodeBuild: xcode.build)
        }
        guard let record = try? VMBundleFile.read(Record.self, at: recordPath(host.storage)),
            record.xcode == xcode.version, record.xcodeBuild == xcode.build
        else { return nil }
        return VMImageBuildInfo(
            state: VMImageBuildInfo.failed, xcode: xcode.version, xcodeBuild: xcode.build, error: record.lastError,
            failures: record.failures, nextAttemptAt: record.nextAttemptAt)
    }
}
