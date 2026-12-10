# Development Profiles for the Bundle IDs an Archive Signs — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A VM archive gets development profiles for exactly the bundle IDs Xcode says it signs, fetched mid-job through the host, with another app's IDs refused and unregistered ones reported.

**Architecture:** In the archive step, after package resolution, the guest asks `xcodebuild -showBuildSettings -json archive` for the signed bundles, prints one `hangar-provisioning` line, and waits on standard input for the host's `provisioning` reply (or `cancel`). The host relays the list to `POST /worker/jobs/{id}/provisioning` with its machine token. The server intersects the list with the team's registered IDs, refuses IDs whose longest matching root belongs to another app, and sends the development key only for a missing ID of this app's own and never alongside a refusal. A request without a list keeps today's guess by name.

**Tech Stack:** Swift 6 (strict concurrency), Hummingbird 2, Swift Testing, `HangarAppStoreConnect` fakes, `RecordingProcessRunner`/`FakeGuestSession` fakes.

**Spec:** `docs/superpowers/specs/2026-12-10-archive-bundle-ids-design.md` (amends decisions 20 and 21 of `docs/superpowers/specs/2026-11-05-vm-builds-design.md`). Read both.

## Builder's calls (the spec left these open)

1. **Xcode invocation:** `xcodebuild -showBuildSettings -json archive` with the archive's own container, `-scheme`, `-destination <platform's generic destination>`, `-derivedDataPath`, `-disableAutomaticPackageResolution` and the archive's (secret-free) environment; no `-xcconfig`, since Hangar's only xcconfig sets signing and is written after the list.
2. **Product-type filter:** keep `com.apple.product-type.` + `application`, `application.on-demand-install-capable`, `application.watchapp`, `application.watchapp2`, `application.watchapp2-container`, `application.messages`, `app-extension`, `app-extension.messages`, `app-extension.messages-sticker-pack`, `app-extension.intents-service`, `extensionkit-extension`, `watchkit-extension`, `watchkit2-extension`, `tv-app-extension`, `xpc-service`, `system-extension`, `driver-extension`, plus any other type starting with `com.apple.product-type.application` or `com.apple.product-type.app-extension`; everything else is dropped.
3. **A listed ID is kept only when valid:** 1–255 ASCII letters, digits, `.` and `-` (so `$(UNRESOLVED)` values are dropped); an empty result after filtering counts as "nothing usable" and falls back to the guess.
4. **Line format:** guest → host `hangar-provisioning {"platform":…,"bundleIDs":[…]}` (`bundleIDs` absent for the fallback); host → guest `provisioning {JobProvisioning json}` or `provisioning-failed <reason>`. The host uses the job's own platform; the line's platform is only logged.
5. **Wait timeout:** 10 minutes on the guest's clock, then the archive step fails with the timeout reason; `cancel` and a vanished host end the wait at once.
6. **Pre-boot request removed,** not kept as a warm-up: a warm-up would create profiles for guessed IDs and double the App Store Connect calls. The host no longer fails an iOS-family archive before boot; the guest fails the archive step instead, with the same reasons.
7. **Other apps' roots:** the team's App Store Connect apps fetched once per listed request with `apps()` (the client already has it, paging through `links.next`); no new client call and no cache. Hangar's `App` stores no bundle ID, so Hangar's own app list only names owners (a Hangar app's name wins over the App Store Connect name for the same App Store Connect app ID).
8. **Server-side bound:** the route refuses a list of more than 64 IDs or any invalid ID with `400 invalid_bundle_ids`; an empty list is treated as no list.
9. **Whole-request failures keep today's key rule:** no server key, individual key, no certificate, certificate not listed, no App Store Connect app, App Store Connect unreachable, or a worker's own identity still bring the development key when one is set. The own-ID rule applies to per-ID `missing` entries of a listed request.
10. **Without a key, an iOS-family archive with something missing fails the archive step before `xcodebuild archive`** (today's `signingProblem`, moved into the guest), rather than letting Xcode fail; the message names every missing ID and reason.

## Global Constraints

- Build and test only with `swift test --scratch-path /Users/adam/Library/Developer/hangar/main/.build` (add `--filter <Suite>` per task); never build inside the repository.
- Swift Testing only; no real App Store Connect, GitHub, `xcodebuild` or SSH in tests; no real-clock waits in new tests (inject a clock or resolve waits by signal).
- No App Store Connect key of the server's ever enters a guest; the development key travels only in the `provisioning` reply line, sent as `SensitiveText`.
- Cap: at most 64 bundle IDs per request ("capped at 64 IDs; more fails the step").
- Exact reasons: refused → `belongs to <app name>`; unregistered → `not registered for this team — register it in Certificates, Identifiers & Profiles`.
- Development key in a listed request: only when a `missing` entry is one of this app's own IDs (`root`, `root.*`, `root-*`) **and** no listed ID was refused.
- A request without a list gets today's guess by name, unchanged (older workers stay compatible).
- Plain commit messages, one coherent change each, no AI attribution or trailers.

## Review Focus

1. **The guest's request line never reaches the host** because standard output to a pipe is block-buffered → the `run-job` emitter must flush after each line; Task 7 tests that the request is emitted before the wait, and review checks the `fflush`.
2. **A reply with many profiles** (64 × ~16 KB, base64 in JSON, ~1.5 MB on one line) through the byte-at-a-time control reader → it must arrive whole and decode; Task 5 tests it through a pipe.
3. **The host goes away or cancels while the guest waits** → the wait ends at once and the job ends cancelled, never hanging until the timeout; Task 5 tests cancel and EOF during the wait.
4. **Nested apps** (`com.acme` and `com.acme.pro` both Hangar apps) → `com.acme`'s build is refused `com.acme.pro.widget`, `com.acme.pro`'s build gets it; Task 2 tests both directions.
5. **Xcode output with the same target twice, unresolved `$(…)` IDs, or only frameworks** → deduplicated and sorted, invalid IDs dropped, and an empty result falls back to the guess instead of asking for nothing; Task 4 tests all three.

---

### Task 1: The server answers for a listed set of bundle IDs

**Files:**
- Modify: `Sources/HangarCore/API/Signing.swift` (`JobProvisioningRequest`, ~134-142)
- Modify: `Sources/HangarServer/Signing/DevelopmentProfileService.swift`
- Test: `Tests/HangarServerTests/DevelopmentProfileTests.swift`

**Interfaces:**
- Produces: `JobProvisioningRequest(useServerIdentity: Bool = true, bundleIDs: [String]? = nil)` (`bundleIDs` nil = guess by name); `static let maximumBundleIDs = 64`; `static func isValidBundleID(_ identifier: String) -> Bool` (call 3).
- Produces: `DevelopmentProfileService.provision(app: App, platform: Platform, useServerIdentity: Bool, bundleIDs: [String]? = nil) async -> JobProvisioning`.

- [ ] **Step 1: Write the failing tests** (in `DevelopmentProfileServiceTests`)

```swift
@Test func aListedRequestGetsProfilesOnlyForTheListedRegisteredIDs() async {
    var state = ProvisioningASC.State(); state.bundleIDs = Self.bundles()
    let asc = ProvisioningASC(state)
    let result = await service(asc).provision(app: Self.app, platform: .iOS, useServerIdentity: true,
        bundleIDs: ["com.acme.legilo.widget", "com.acme.legilo", "com.acme.legilo"])
    #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo", "com.acme.legilo.widget"])
    #expect(result.missing.isEmpty)
}

@Test func anUnregisteredListedIDIsMissingAndBringsTheDevelopmentKey() async {
    // iOS: "com.acme.legilo.intents" is the app's own and not registered.
    // missing == [MissingProfile(bundleID: "com.acme.legilo.intents",
    //   reason: "not registered for this team — register it in Certificates, Identifiers & Profiles")]
    // result.developmentKey == Self.developmentKey
}

@Test func onMacOSAnUnregisteredListedIDIsOnlyANote() async {
    // macOS, list ["com.acme.legilo", "com.acme.legilo-dock"], only the first registered:
    // missing.isEmpty, developmentKey == nil even with one set,
    // notes.contains("no development profile for com.acme.legilo-dock: not registered for this team — register it in Certificates, Identifiers & Profiles")
}

@Test func aMissingIDOutsideTheAppDoesNotBringTheKey() async {
    // iOS, list ["com.acme.legilo", "org.other.thing"] (unregistered, no known root matches it):
    // missing.map(\.bundleID) == ["org.other.thing"], developmentKey == nil
}

@Test func requestsWithDifferentListsDoNotShareAnAnswer() async {
    // Two concurrent provision calls for the same app/platform with ["com.acme.legilo"] and
    // ["com.acme.legilo", "com.acme.legilo.widget"]: profiles differ ([1] vs [2] IDs).
}
```

Existing tests keep calling `provision(app:platform:useServerIdentity:)` and must still pass unchanged (the guess path).

- [ ] **Step 2: Run to verify they fail**

Run: `swift test --scratch-path /Users/adam/Library/Developer/hangar/main/.build --filter DevelopmentProfileServiceTests`
Expected: FAIL to compile (`bundleIDs` is not a parameter).

- [ ] **Step 3: Implement**

Add the field and helpers to `JobProvisioningRequest` (synthesized `Codable`, so a body without `bundleIDs` decodes as nil). In the service: dedup and sort the list first; the `inFlight` key gains `bundleIDs?.joined(separator: ",") ?? "guess"`. `profiles(…)` keeps the guess path as is and, with a list, classifies each ID against the platform's registered IDs: registered → today's reuse-or-create; unregistered → `missing` with the exact reason, except on macOS where the line above goes into `notes`. `profiles(…)` also returns whether the key may come: any `missing` for the guess path and for whole-request failures (call 9); for a listed request only when a `missing` ID passes `isOwn(_, root:)`. `lookUp` attaches the key only then. Update the type's doc comment.

- [ ] **Step 4: Run to verify they pass**

Run: same command. Expected: PASS, including every existing test.

- [ ] **Step 5: Commit**

```bash
git add Sources/HangarCore/API/Signing.swift Sources/HangarServer/Signing/DevelopmentProfileService.swift Tests/HangarServerTests/DevelopmentProfileTests.swift
git commit -m "Give development profiles for the bundle IDs a provisioning request lists"
```

---

### Task 2: Another app's bundle IDs are refused

**Files:**
- Modify: `Sources/HangarServer/Signing/DevelopmentProfileService.swift`
- Modify: `Sources/HangarServer/HangarServerApp.swift` (~116-119, the service's construction)
- Test: `Tests/HangarServerTests/DevelopmentProfileTests.swift`

**Interfaces:**
- Consumes: Task 1's listed path.
- Produces: `DevelopmentProfileService.init(credentials:developmentKey:identity:knownApps: @escaping @Sendable () throws -> [App], factory:now:)`; `struct BundleIDOwner: Equatable, Sendable { var root: String; var name: String; var isThisApp: Bool }`; `static func owner(of identifier: String, among owners: [BundleIDOwner]) -> BundleIDOwner?` (longest `root` with `isOwn(identifier, root:)`; nil when none matches).

- [ ] **Step 1: Write the failing tests**

```swift
@Test func theLongestMatchingRootOwnsAnID() {
    let owners = [BundleIDOwner(root: "com.acme", name: "Acme", isThisApp: true),
                  BundleIDOwner(root: "com.acme.pro", name: "Acme Pro", isThisApp: false)]
    #expect(DevelopmentProfileService.owner(of: "com.acme.pro.widget", among: owners)?.name == "Acme Pro")
    #expect(DevelopmentProfileService.owner(of: "com.acme.widget", among: owners)?.name == "Acme")
    #expect(DevelopmentProfileService.owner(of: "com.acme-dock", among: owners)?.name == "Acme")
    #expect(DevelopmentProfileService.owner(of: "org.other", among: owners) == nil)
}

@Test func anotherAppsIDIsRefusedAndKeepsTheKeyAway() async {
    // ASC apps: Legilo (42, com.acme.legilo) and BatFi (7, com.acme.batfi); Hangar knows Legilo only.
    // iOS list ["com.acme.legilo", "com.acme.batfi", "com.acme.legilo.intents" (unregistered)], key set:
    // profiles == ["com.acme.legilo"]
    // missing contains MissingProfile(bundleID: "com.acme.batfi", reason: "belongs to BatFi")
    // missing contains the unregistered own ID, yet developmentKey == nil (a refusal withholds it)
    // no "create" call for the BatFi bundle ID resource
}

@Test func aNestedAppTakesItsOwnIDsAndItsParentCannot() async {
    // ASC apps com.acme (Acme, id 1) and com.acme.pro (Acme Pro, id 2), both registered with .widget children.
    // Building Acme with ["com.acme", "com.acme.pro.widget"] → com.acme.pro.widget missing "belongs to Acme Pro".
    // Building Acme Pro with ["com.acme.pro", "com.acme.pro.widget"] → both profiles, nothing missing.
}

@Test func aHangarAppsNameNamesTheOwner() async {
    // ASC app 7 is "BatFi (old)" in App Store Connect; Hangar's app with appStoreConnectAppID "7" is "BatFi":
    // reason == "belongs to BatFi"
}

@Test func anIDNoKnownRootMatchesIsAccepted() async {
    // Registered "net.vendor.helper" listed by Legilo → it gets a profile (the known residual).
}
```

- [ ] **Step 2: Run to verify they fail**

Run: `swift test --scratch-path /Users/adam/Library/Developer/hangar/main/.build --filter DevelopmentProfileServiceTests`
Expected: FAIL to compile (`BundleIDOwner`, `knownApps`).

- [ ] **Step 3: Implement**

For a listed request, call `apps()` once (call 7): this app's root is the entry whose `id == app.appStoreConnectAppID` (same "no app" failure as today when absent); owners are every team app's bundle ID, named by the Hangar app with that App Store Connect ID when `knownApps()` has one (if `knownApps()` throws, log it and use App Store Connect names). Check ownership before registration. A refused ID goes into `missing` with `belongs to <name>` and a server `logger.warning` naming the ID, the owner and this app's slug. Any refusal withholds the key. Pass `knownApps: { [apps] in try apps.all() }` in `HangarServerApp`, and `knownApps: { [Self.app] }` by default in the test helper `service(…)`.

- [ ] **Step 4: Run to verify they pass**

Run: same command. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/HangarServer/Signing/DevelopmentProfileService.swift Sources/HangarServer/HangarServerApp.swift Tests/HangarServerTests/DevelopmentProfileTests.swift
git commit -m "Refuse development profiles for bundle IDs another app owns"
```

---

### Task 3: The provisioning route takes the list

**Files:**
- Modify: `Sources/HangarServer/WorkerAPI/ProvisioningRoutes.swift`
- Test: `Tests/HangarServerTests/DevelopmentProfileTests.swift` (`ProvisioningRouteTests`)

**Interfaces:**
- Consumes: `JobProvisioningRequest.bundleIDs`, `maximumBundleIDs`, `isValidBundleID` (Task 1); `provision(…, bundleIDs:)`.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func aListedRequestIsAnsweredForItsList() async throws {
    // As aVMMacGetsProfilesForItsArchiveAndNeverTheServersKey, with bundle IDs com.acme.legilo and
    // com.acme.legilo-dock registered, body JobProvisioningRequest(bundleIDs: ["com.acme.legilo-dock"]):
    // profiles.map(\.bundleID) == ["com.acme.legilo-dock"]
}

@Test func anOversizedOrInvalidListIsRefused() async throws {
    // 65 valid IDs → 400, APIError.code == "invalid_bundle_ids"
    // ["com.acme.$(X)"] → 400, "invalid_bundle_ids"
}

@Test func anOlderWorkersRequestWithoutAListGetsTheGuess() async throws {
    // Raw body #"{"useServerIdentity":true}"# → 200, profiles for every registered com.acme.legilo* ID.
}
```

- [ ] **Step 2: Run to verify they fail**

Run: `swift test --scratch-path /Users/adam/Library/Developer/hangar/main/.build --filter ProvisioningRouteTests`
Expected: the list and validation tests FAIL.

- [ ] **Step 3: Implement**

After decoding: an empty list becomes nil; more than `maximumBundleIDs` or any ID failing `isValidBundleID` throws `APIError(code: "invalid_bundle_ids", message: "A provisioning request lists at most 64 bundle IDs, each of letters, digits, dots and dashes.")` with status 400 (follow how other worker routes raise a 400). Pass `bundleIDs` to `provision`. Update the route's doc comment.

- [ ] **Step 4: Run to verify they pass**

Run: same command. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/HangarServer/WorkerAPI/ProvisioningRoutes.swift Tests/HangarServerTests/DevelopmentProfileTests.swift
git commit -m "Let the provisioning route take the archive's bundle IDs"
```

---

### Task 4: The guest lists the bundle IDs an archive signs

**Files:**
- Create: `Sources/HangarWorker/Steps/ArchiveBundleIDs.swift`
- Modify: `Sources/HangarWorker/Steps/ArchiveStep.swift` (make `container(_:repository:)` internal)
- Test: `Tests/HangarWorkerTests/ArchiveBundleIDsTests.swift`

**Interfaces:**
- Produces:
  - `enum ArchiveBundleIDs` with `static let signedProductTypes: Set<String>` (call 2) and `static func isSigned(productType: String) -> Bool`.
  - `static func command(workflow: Workflow, action: WorkflowAction, repository: String, layout: WorkspaceLayout, developerDir: String, environment: [String: String]) -> ProcessCommand` (call 1; `discardsStandardError: true`).
  - `static func parse(_ json: Data) -> [String]?`: deduplicated, sorted, valid IDs of signed product types; nil when the JSON is unreadable or nothing usable remains.
  - `struct TooManyBundleIDs: Error, CustomStringConvertible { var count: Int }`, description `"this archive signs \(count) bundle IDs; Hangar provides development profiles for at most 64"`.
  - `static func list(runner: any ProcessRunner, command: ProcessCommand) async throws -> Result<[String], ListingFailure>` where `ListingFailure: Error, CustomStringConvertible` carries why (`"xcodebuild -showBuildSettings exited with status N"`, `"Xcode listed no signed bundle"`); throws only `TooManyBundleIDs` (more than `JobProvisioningRequest.maximumBundleIDs`).

- [ ] **Step 1: Write the failing tests**

```swift
@Test func theCommandAsksXcodeForTheArchivesSettings() {
    // arguments start with ["-showBuildSettings", "-json", "archive"], contain "-scheme" "Demo",
    // "-destination" <iOS generic>, "-derivedDataPath" layout.derivedData, "-disableAutomaticPackageResolution";
    // no "-xcconfig"; environment["DEVELOPER_DIR"] == developerDir
}

@Test func onlySignedBundlesCountDeduplicatedAndSorted() {
    // JSON with targets: app (application, com.acme.demo), widget (app-extension, com.acme.demo.widget) listed twice,
    // helper (application, com.acme.demo-Dock), xpc (xpc-service), framework, static library, bundle, macro (tool),
    // a package target without PRODUCT_TYPE, and an extension with "$(UNSET).ext":
    #expect(ArchiveBundleIDs.parse(json) == ["com.acme.demo", "com.acme.demo-Dock", "com.acme.demo.widget", "com.acme.demo.xpc"])
}

@Test func nothingUsableIsNil() {
    // only a framework → nil; "not json" → nil
}

@Test func moreThanSixtyFourFailsTheListing() async {
    // 65 distinct app-extension targets scripted on a RecordingProcessRunner → throws TooManyBundleIDs(count: 65)
}

@Test func aFailedCommandIsAListingFailure() async throws {
    // exit 65 → .failure whose description mentions "status 65"
}
```

- [ ] **Step 2: Run to verify they fail**

Run: `swift test --scratch-path /Users/adam/Library/Developer/hangar/main/.build --filter ArchiveBundleIDsTests`
Expected: FAIL to compile.

- [ ] **Step 3: Implement** in `ArchiveBundleIDs.swift`

Decode `[{target, buildSettings: {PRODUCT_TYPE, PRODUCT_BUNDLE_IDENTIFIER}}]` leniently (unknown keys ignored, entries without either setting skipped). Run the command with `onLine: { _ in }`, so the JSON does not flood the job log.

- [ ] **Step 4: Run to verify they pass**

Run: same command. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/HangarWorker/Steps/ArchiveBundleIDs.swift Sources/HangarWorker/Steps/ArchiveStep.swift Tests/HangarWorkerTests/ArchiveBundleIDsTests.swift
git commit -m "List the bundle IDs an archive signs from Xcode's build settings"
```

---

### Task 5: The request and reply lines between guest and host

**Files:**
- Modify: `Sources/HangarWorker/VM/GuestJob.swift` (`GuestControl`, `GuestJobRunner` prefixes, `GuestControlReader`)
- Test: `Tests/HangarWorkerTests/VMGuestTests.swift`

**Interfaces:**
- Produces:
  - `public struct GuestProvisioningRequest: Codable, Equatable, Sendable { public var platform: Platform; public var bundleIDs: [String]? }`.
  - `GuestJobRunner.provisioningPrefix = "hangar-provisioning "`, `static func provisioningLine(_: GuestProvisioningRequest) -> String`, `static func parseProvisioningRequest(_ line: String) -> GuestProvisioningRequest?`.
  - `GuestControl` gains `case provisioning(JobProvisioning)` (line `provisioning <json>`) and `case provisioningFailed(String)` (line `provisioning-failed <reason>`, newlines replaced by spaces).
  - `public enum GuestProvisioningReply: Equatable, Sendable { case answer(JobProvisioning), failed(String), cancelled }`.
  - `GuestControlReader.provisioningReply() async -> GuestProvisioningReply`: returns at once if a reply, failure or cancel already arrived; otherwise suspends until one does. The first reply or failure wins; later ones are ignored. A cancel (or `hostGone()`) resumes a waiter with `.cancelled`.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func provisioningLinesRoundTrip() {
    // request with and without bundleIDs survives provisioningLine/parseProvisioningRequest;
    // .provisioning(answer) and .provisioningFailed("a\nb") survive GuestControl(line:) (the latter as "a b");
    // parseProvisioningRequest("hangar-result {}") == nil
}

@Test func aReplyThatCameFirstIsReturnedAtOnce() async {
    // reader.apply(.provisioning(answer)); await reader.provisioningReply() == .answer(answer)
}

@Test func aCancelOrAVanishedHostEndsTheWait() async {
    // a Task awaiting provisioningReply(); then reader.apply(.cancel(reason: "stop")) → .cancelled
    // same with a fresh reader and hostGone()
}

@Test func aLargeReplyArrivesWholeThroughThePipe() throws {
    // 64 JobProvisioningProfile with 16 KB content each; write bundle line, then GuestControl.provisioning(answer).line + "\n"
    // into a Pipe; readBundle(from:) then provisioningReply() == .answer(answer)
}
```

- [ ] **Step 2: Run to verify they fail**

Run: `swift test --scratch-path /Users/adam/Library/Developer/hangar/main/.build --filter VMGuestTests`
Expected: FAIL to compile.

- [ ] **Step 3: Implement**

Keep continuations in the reader's existing `Mutex<State>`; resume outside the lock. The reading thread hands every parsed control line to `apply`.

- [ ] **Step 4: Run to verify they pass**

Run: same command. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/HangarWorker/VM/GuestJob.swift Tests/HangarWorkerTests/VMGuestTests.swift
git commit -m "Add the guest's provisioning request and the host's reply lines"
```

---

### Task 6: The guest's archive step asks for its profiles mid-job

**Files:**
- Modify: `Sources/HangarWorker/JobRunner+VM.swift` (`Mode`, `GuestSigning`, `guestArchiveSigning`)
- Modify: `Sources/HangarWorker/JobRunner.swift` (prepare's guest branch ~384-390; archive step ~458-472)
- Test: `Tests/HangarWorkerTests/JobRunnerTests.swift` (the VM archive extension, ~994-1075, and the fixture's `runGuest`)

**Interfaces:**
- Consumes: `ArchiveBundleIDs` (Task 4); `GuestProvisioningRequest` (Task 5).
- Produces:
  - `public struct GuestProvisioner: Sendable { public var request: @Sendable (GuestProvisioningRequest) async throws -> JobProvisioning }`.
  - `public enum GuestProvisioningError: Error, CustomStringConvertible { case failed(String), cancelled }`: descriptions are the reason itself and `"cancelled while waiting for this archive's development profiles"`.
  - `JobRunner.Mode.guest(GuestProvisioner)` (replaces `.guest(GuestSigning)`).
  - `GuestSigning.init(_ provisioning: JobProvisioning)`; `static func problem(_ provisioning: JobProvisioning, platform: Platform) -> String?` (today's `VMJobRunner.signingProblem`, moved, message per call 10:
    `"Hangar has no development profile for this archive (\(reasons)), and no development key came with it: fix that, or add a development key in Settings › App Store Connect (it never comes for another app's bundle ID or one outside this app's)"`).
  - `func guestArchiveSigning(workflow: Workflow, action: WorkflowAction, layout: WorkspaceLayout, developerDir: String, environment: [String: String], log: @escaping @Sendable (String) -> Void) async throws -> (signing: ArchiveSigning, developmentKey: AppStoreConnectKey?)` (standard mode: `(.automatic, nil)`).

- [ ] **Step 1: Write the failing tests**

Replace `Fixture.runGuest(_ signing:)` with `runGuest(_ answer: Result<JobProvisioning, GuestProvisioningError>) async -> (outcome: GuestRunOutcome, requests: [GuestProvisioningRequest])`, backed by a recording `GuestProvisioner`. Rework the three existing guest tests to go through it (same assertions), then add:

```swift
@Test func aGuestArchiveAsksForTheBundleIDsXcodeListsAfterResolvingPackages() async throws {
    // script "-showBuildSettings" with the Task 4 JSON (app + widget + framework)
    // requests == [GuestProvisioningRequest(platform: .iOS, bundleIDs: ["com.acme.demo", "com.acme.demo.widget"])]
    // command order: -resolvePackageDependencies, then -showBuildSettings, then archive
    // log contains "asking for development profiles for the 2 bundle IDs this archive signs: com.acme.demo, com.acme.demo.widget"
}

@Test func whenXcodeCannotListThemTheGuestAsksByName() async throws {
    // "-showBuildSettings" exits 65 → requests == [GuestProvisioningRequest(platform: .iOS, bundleIDs: nil)]
    // log contains "could not list the bundle IDs this archive signs (xcodebuild -showBuildSettings exited with status 65); asking for the app's bundle IDs by name instead"
}

@Test func tooManyBundleIDsFailsTheArchiveStep() async throws {
    // 65 extension targets → .finished, failed; failureReason contains "at most 64"; no request; no archive command
}

@Test func aMissingIOSProfileWithoutTheKeyFailsTheArchiveStepBeforeXcode() async throws {
    // answer JobProvisioning(missing: [MissingProfile(bundleID: "com.acme.demo.widget", reason: "belongs to BatFi")])
    // → failed; reason contains "com.acme.demo.widget: belongs to BatFi"; no "archive" command ran
}

@Test func aMacArchiveWithAMissingProfileStillArchives() async throws {
    // macOS action, missing entry, no key → archive command runs with -xcconfig
}

@Test func aFailedOrCancelledRequestFailsTheArchiveStep() async throws {
    // .failure(.failed("could not ask Hangar for this archive's development profiles: HTTP 500"))
    //   → archive step failed with that reason, no archive command
    // .failure(.cancelled) → no archive command
}
```

- [ ] **Step 2: Run to verify they fail**

Run: `swift test --scratch-path /Users/adam/Library/Developer/hangar/main/.build --filter JobRunnerTests`
Expected: FAIL to compile (`GuestProvisioner`).

- [ ] **Step 3: Implement**

In guest mode, `prepare` returns `teamKey: nil`. In the archive step, after `step.resolve`, call `guestArchiveSigning(…)`: list (Task 4), log the request or the fallback line, call the provisioner, log notes and missing as today, return the `problem` message as an error when there is one, else write the xcconfig, or return `(.automatic, key)` with today's development-key line. Then the archive runs under `prepared.keyFile.with(developmentKey ?? prepared.teamKey)`. Installing profiles stays the provisioner's job (Task 7).

- [ ] **Step 4: Run to verify they pass**

Run: same command. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/HangarWorker/JobRunner+VM.swift Sources/HangarWorker/JobRunner.swift Tests/HangarWorkerTests/JobRunnerTests.swift
git commit -m "Have a VM archive ask for the profiles of the bundle IDs Xcode lists"
```

---

### Task 7: `run-job` asks the host and waits for its reply

**Files:**
- Modify: `Sources/HangarWorker/VM/GuestJob.swift` (`GuestJobRunner.init`, `run`)
- Modify: `Sources/hangar-worker/VMCommand.swift` (`RunJob.run`, ~495-504)
- Test: `Tests/HangarWorkerTests/VMGuestTests.swift`, `Tests/HangarWorkerTests/VMArchiveSplitTests.swift` (`theGuestInstallsTheProfilesWhereXcodeLooks` stays)

**Interfaces:**
- Consumes: Task 5's lines and reader; Task 6's `GuestProvisioner`, `GuestProvisioningError`.
- Produces: `GuestJobRunner.init(runner:home:clock: any Clock<Duration> = ContinuousClock(), provisioningTimeout: Duration = .seconds(600))`; `run(_ bundle:, control: GuestControlReader, emit: @escaping @Sendable (String) -> Void, connection:)` (`cancelled`/`stopReason` now come from `control`); `func provisioner(control: GuestControlReader, emit: @escaping @Sendable (String) -> Void) -> GuestProvisioner`.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func theProvisionerEmitsTheRequestThenInstallsTheAnswer() async throws {
    // emit records lines; when it sees a provisioning line, reader.apply(.provisioning(answer with one profile))
    // provisioner.request(GuestProvisioningRequest(platform: .iOS, bundleIDs: ["com.acme.demo"])) returns answer;
    // the emitted line parses back to that request; the profile file exists in both profileDirectories(home:)
}

@Test func theProvisionerGivesUpAfterTheTimeout() async throws {
    // TestClock, timeout 600 s, nothing replies; advance the clock by 600 s
    // → throws GuestProvisioningError.failed("the host did not answer the request for development profiles within 10 min")
}

@Test func aCancelWhileWaitingThrowsCancelled() async throws {
    // reader.apply(.cancel(reason: nil)) during the wait → throws .cancelled
}
```

Update `theGuestRunsThePipelineWithTheJobTokenAndHomebrewQuiet` to the new `run` signature.

- [ ] **Step 2: Run to verify they fail**

Run: `swift test --scratch-path /Users/adam/Library/Developer/hangar/main/.build --filter VMGuestTests`
Expected: FAIL to compile.

- [ ] **Step 3: Implement**

`run` no longer reads `bundle.signing` or installs profiles up front; it builds `.guest(provisioner(…))` when `handsOffArchive`. The provisioner emits the line, starts a timeout task on `clock` that applies `.provisioningFailed(<timeout reason>)` to the reader, awaits `provisioningReply()`, cancels the timeout task, installs the profiles on `.answer`, and throws on `.failed`/`.cancelled`. In `RunJob`, pass `control` and `emit: { print($0); fflush(stdout) }` (Review Focus 1).

- [ ] **Step 4: Run to verify they pass**

Run: `swift test --scratch-path /Users/adam/Library/Developer/hangar/main/.build --filter "VMGuestTests|VMArchiveSplitTests"`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/HangarWorker/VM/GuestJob.swift Sources/hangar-worker/VMCommand.swift Tests/HangarWorkerTests/VMGuestTests.swift
git commit -m "Ask the host for development profiles from inside the build VM"
```

---

### Task 8: The host relays one request per job and stops asking before boot

**Files:**
- Create: `Sources/HangarWorker/VM/GuestProvisioningRelay.swift`
- Modify: `Sources/HangarWorker/VM/VMJobRunner.swift` (pre-boot request ~116-138, `signingProblem` ~280-286, `runGuest` ~326-360)
- Modify: `Sources/HangarWorker/VM/GuestJob.swift` (remove `GuestJobBundle.signing`)
- Modify: `Sources/HangarCore/API/Signing.swift` (doc comments that say "before its VM boots")
- Test: `Tests/HangarWorkerTests/VMArchiveSplitTests.swift`, `Tests/HangarWorkerTests/VMFakes.swift`

**Interfaces:**
- Consumes: Task 5's lines; `ServerConnection.provisioning(jobID:_:)`; `JobProvisioningRequest(useServerIdentity:bundleIDs:)`.
- Produces: `final class GuestProvisioningRelay: Sendable` with `init(jobID: UUID, isArchive: Bool, useServerIdentity: Bool, connection: any ServerConnection, logger: Logger)`, `func attach(_ session: any GuestSession)`, `func handle(_ request: GuestProvisioningRequest)`, `func cancel()`. `runGuest(…, useServerIdentity: Bool, …)` replaces its `signing:` parameter.

- [ ] **Step 1: Write the failing tests**

Change `VMArchiveSplitTests.handingOff` to the new exchange: on the bundle line print `GuestJobRunner.provisioningLine(GuestProvisioningRequest(platform: .iOS, bundleIDs: ["com.acme.demo"]))`; on a `provisioning ` line print the hand-off and end. Replace `aMissingIOSProfileWithoutADevelopmentKeyFailsBeforeTheVMStarts`, `aMissingProfileWithTheDevelopmentKeyGoesToTheGuestWithIt` and `aMacArchiveWithAMissingProfileStillRuns` (now covered by Task 6) with:

```swift
@Test func theHostRelaysTheGuestsListAndAnswersOnItsStandardInput() async throws {
    // connection.provisioningRequests == [JobProvisioningRequest(useServerIdentity: true, bundleIDs: ["com.acme.demo"])]
    // the bundle line (sent first) has no "signing" key and no "ADMIN"; a later sent line starts with "provisioning "
    // and decodes to the fake's answer; result succeeded
}

@Test func theDevelopmentKeyReachesTheGuestOnlyInTheReply() async throws {
    // answer with missing + developmentKey DEV1: the reply line contains "DEV1"; the bundle line does not
}

@Test func aSecondRequestIsIgnored() async throws {
    // the guest prints the request line twice → exactly one connection.provisioning call, one reply line
}

@Test func aServerErrorIsSentBackAsAFailure() async throws {
    // provisioningAnswer = .failure(...) → a sent line starts with "provisioning-failed could not ask Hangar for this archive's development profiles:"
}

@Test func nothingIsAskedBeforeTheVMBoots() async throws {
    // a guest that ends with a result without asking → connection.provisioningRequests.isEmpty
}
```

- [ ] **Step 2: Run to verify they fail**

Run: `swift test --scratch-path /Users/adam/Library/Developer/hangar/main/.build --filter VMArchiveSplitTests`
Expected: FAIL.

- [ ] **Step 3: Implement**

Remove the pre-boot `provisioning` call and `signingProblem` (the guest checks now). In `runGuest`, create the relay before `sessions.launch`, route `parseProvisioningRequest` lines to `relay.handle`, `attach` the session right after launch, and `cancel()` the relay's task when the session ends. `handle` takes the first request only; a second one is logged (`"ignored a second request for development profiles from the build VM"`). A non-archive job's request is answered `provisioning-failed only an archive gets development profiles`. Replies go out as `SensitiveText`; a thrown error becomes `provisioning-failed could not ask Hangar for this archive's development profiles: <error>`. Drop `GuestJobBundle.signing` (host and guest are always the same binary) and fix the "before its VM boots" doc comments.

- [ ] **Step 4: Run the whole suite**

Run: `swift test --scratch-path /Users/adam/Library/Developer/hangar/main/.build`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/HangarWorker/VM/GuestProvisioningRelay.swift Sources/HangarWorker/VM/VMJobRunner.swift Sources/HangarWorker/VM/GuestJob.swift Sources/HangarCore/API/Signing.swift Tests/HangarWorkerTests/VMArchiveSplitTests.swift Tests/HangarWorkerTests/VMFakes.swift
git commit -m "Relay the build VM's provisioning request instead of asking before boot"
```

---

### Task 9: Docs

**Files:**
- Modify: `docs/superpowers/specs/2026-11-05-vm-builds-design.md` (decisions 20 and 21, ~750-787; the "fails before the VM boots" line ~694)
- Modify: `docs/api.md` (the provisioning row ~181, *VM archives* ~190)

- [ ] **Step 1: Amend decisions 20 and 21**

After each, add an indented *Amended 2026-12-10* note linking `2026-12-10-archive-bundle-ids-design.md`. Decision 20: profiles are now asked for mid-job, in the archive step after package resolution, for the bundle IDs Xcode lists (guess by name only as the fallback), relayed by the host. Decision 21: the iOS-family failure moves from before boot to the archive step; the "not reported missing" limit is gone (an unregistered listed ID is missing, a note on macOS); the key comes only for this app's own missing IDs and never alongside another app's. Fix line ~694 to match.

- [ ] **Step 2: Update `docs/api.md`**

The row: the body becomes `{useServerIdentity, bundleIDs?}`, add `400 invalid_bundle_ids` (more than 64, or not letters, digits, dots and dashes). *VM archives*: the host asks during the archive step for the guest's list; ownership by longest matching root among this app's, the team's App Store Connect apps' and Hangar's; refused, unregistered and key rules; no list means the guess by name.

- [ ] **Step 3: Commit**

```bash
git add docs/superpowers/specs/2026-11-05-vm-builds-design.md docs/api.md
git commit -m "Document mid-job provisioning for the bundle IDs an archive signs"
```

---

### Task 10: Check on a VM Mac (owner-run, after release)

- [ ] **Step 1:** With a server and worker built from this branch deployed through the usual release, deploy NepTunes `Internal` to rurzobuk-max (VM).
  Expected: the archive log has `asking for development profiles for the N bundle IDs this archive signs: …` (not the fallback line) naming `pl.micropixels.NepTunes-Dock` and `pl.micropixels.NepTunes-Widget`, a profile line for each, and the archive succeeds as on the mini. If the fallback line shows instead, `-showBuildSettings archive` did not list the embedded targets: report it before going further.
