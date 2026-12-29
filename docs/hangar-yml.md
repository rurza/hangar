# `.hangar.yml`

Hangar reads `.hangar.yml` from the root of the commit it builds. A missing or invalid file refuses the deploy before a build number is reserved.

## Example (Legilo)

```yaml
version: 1
workflows:
  testflight:
    project: Legilo.xcodeproj        # or `workspace:`; relative to the repo root
    xcode: "27.2"                    # prefix match; the nearest newer one when no Mac has it
    team: YL78V8PY6H                 # optional
    tools: [brew]                    # optional; names the worker must report
    start: { manual: { branches: [main, "release/*"] } }   # optional; default: any branch
    actions:
      - { scheme: Legilo, platform: macos, export: app-store-connect }
      - { scheme: LegiloMobile, platform: ios, export: app-store-connect }
    post-actions:
      - testflight:
          groups: [Internal]
```

## Keys

| Key | Required | Meaning |
| --- | --- | --- |
| `version` | yes | Must be `1`. |
| `workflows` | yes | Map of workflow name to workflow. At least one. |

### Workflow

| Key | Required | Meaning |
| --- | --- | --- |
| `project` / `workspace` | exactly one | Path relative to the repository root. Its directory is where `ci_scripts/` lives. |
| `xcode` | yes | Quoted string, prefix-matched against the Macs' Xcodes (`"27.2"`; unquoted `27.10` would become 27.1, so numbers are rejected). When no Mac has it, see [Xcode versions](#xcode-versions). |
| `team` | no | Apple developer team ID (quote it; numeric values are rejected). |
| `tools` | no | Tool names the worker must report (for example `brew`). Default: none. |
| `start` | no | How the workflow starts. Only manual start (Deploy in Hangar, `hangar deploy`, a skill) exists: `start: { manual: { branches: [main, "release/*"] } }` or `branches: any`. Without `start`, any branch. Anything else under `start` is refused with "Only manual start is supported for now". See [Start](#start). |
| `actions` | yes | One or more archive or test actions. Each becomes one job of the build. |
| `post-actions` | no | Steps run after each archive action succeeds, in order. Test actions have none. Default: none. |

### Xcode versions

`xcode` names a version or the start of one: `"27.2"` matches 27.2 and 27.2.1, `"27"` any 27.x; the highest match is taken. What a Mac offers is its installed Xcodes, or its images' on a Mac that builds in VMs.

The App Store replaces Xcode in place, so a version can be gone from every Mac one morning. A workflow is not stranded by that:

- While a Mac that can take the job has a matching Xcode, only such Macs do. A busy one is waited for, and so is one that went silent less than 10 minutes ago (it restarts, or updates its worker). One that is offline for longer, paused, or out of disk space with nothing running does not hold the job up.
- When none has it but a Mac is building a VM image with a matching Xcode, or installing one it builds with or running its first launch, the job waits for that. An Xcode whose license is known not to be accepted counts as not there.
- Otherwise the job gets the **nearest newer** version: 27.3 before 27.10, and 28.0 only when no Mac has a newer 27.x. The next major counts because every Mac gets there in the end, and a build that says so is better than one that never starts.
- **Never an older one.** With only older versions around, the job waits and its queue note says what is missing.

A build on another version says so: "workflow asks for Xcode 27.2; built with 27.3" in the job's log, the versions on the build page, and a notice in the Deploy sheet beforehand. For a build deployed to one Mac, only that Mac counts. Raise `xcode` when you see it, or name just the major (`"27"`) to follow updates without a notice.

### Start

`start.manual.branches` lists the branches a build may start from, like Xcode Cloud's Manual Start source branch: `any`, or a non-empty list of names and patterns. Deploy suggests the first exact name in the list (else the repository's default branch), offers only matching branches, and warns, without refusing, when you type a branch that doesn't match. A tag or a commit SHA can always be typed.

Patterns (`RefPattern` in HangarCore, shared with the web UI's `branchMatches`):

- A name without `*` matches exactly that branch; case matters.
- `*` matches any characters within one level, not `/`: `release/*` matches `release/2.0`, not `release/2.0/hotfix`.
- `**` matches across levels: `release/**` matches both, `**` matches every branch.
- The whole name must match; nothing else is special.

In JSON (the API) a workflow carries `"start": {"manual": {"branches": "any" | ["main", "release/*"]}}`, or no `start`.

### Action

An action archives a scheme or runs its tests, like Xcode Cloud's Archive and Test actions. There are no Build or Analyze actions.

```yaml
    actions:
      - { scheme: LegiloMobile, platform: ios, export: app-store-connect }              # archive (flat form)
      - archive: { scheme: Legilo, platform: macos, export: developer-id }              # archive (explicit form)
      - { scheme: Legilo Beta, platform: macos, export: developer-id, notarize: false }   # not notarized
      - test: { scheme: LegiloMobile, platform: ios, destination: "iPhone 17 Pro", test-plan: Smoke }
      - test: { scheme: Legilo, platform: macos }
```

| Key | Archive | Test | Values |
| --- | --- | --- | --- |
| `scheme` | required | required | Xcode scheme name. |
| `platform` | required | required | `ios`, `macos`, `visionos`, `tvos`, `watchos`. |
| `export` | required | not allowed | `app-store-connect`, `developer-id` (see [Developer ID signing](#developer-id-signing)). |
| `notarize` | optional, `developer-id` only | not allowed | `true` (the default) or `false`. See [Notarization](#notarization). |
| `destination` | not allowed | optional | A simulator name, or `recommended` (the default). Not allowed on a macOS test. |
| `test-plan` | not allowed | optional | Test plan passed to `xcodebuild -testPlan`; default: the scheme's. |

#### Developer ID signing

A `developer-id` archive is exported with a Developer ID Application certificate. An App Store Connect key cannot use the one Apple manages in the cloud, so Hangar needs yours:

- Import it once in **Settings › Signing**, or with `hangar signing developer-id import`. Every Mac in Hangar can then export the app.
- A Mac with its own valid certificate for the app's team uses that one. That is the workflow's `team:`, or the team that signed the archive when the workflow names none. Any other gets the imported one when its export starts, in a temporary keychain that is deleted when the export ends. The `export` step's log says which certificate signs.
- With neither, the deploy check says "no Developer ID certificate for team TEAM123456: import one in Settings › Signing" (without the team when the workflow names none). A build deployed anyway waits in the queue with the same note, before anything is compiled.
- A certificate that fastlane `match` installs in `ci_post_clone.sh` has to be imported into Hangar as well. Hangar chooses the Mac before that script runs, and on a VM Mac the script runs in the VM and the export outside it.
- When the server's App Store Connect key is not a team key, the Apple account in the Mac's Xcode signs instead.

An app whose entitlements need a Developer ID provisioning profile (iCloud, push, app groups) also needs that profile installed on the Mac that exports it. Hangar does not create one.

#### Notarization

A `developer-id` archive is notarized by default, like Xcode Cloud's Notarize action. After `export`, a `notarize` step zips the exported `.app`, sends it to Apple with `xcrun notarytool submit --wait` and the server's App Store Connect team key (the one the export uses), staples the ticket with `xcrun stapler staple` and checks it with `xcrun stapler validate`. The `.app.zip` artifact is then the stapled app, zipped with `ditto -c -k --keepParent` without resource forks or extended attributes (a stray `com.apple.FinderInfo` breaks Sparkle's validation). It passes `spctl -a -vv` ("accepted, source=Notarized Developer ID") on any Mac.

- Apple's submission ID is in the step's log and in the job's outputs (`notarization.submissionID`, `notarization.status`), on the build page and in the MCP `get_build`.
- Any status but Accepted fails the job: the log then has `notarytool log` for the submission, with Apple's reasons. Hangar waits for an answer for at most an hour.
- Without a team key on the server the step fails and says so.
- `notarize: false` skips the step: the app is signed with Developer ID but Gatekeeper and Sparkle refuse it until it is notarized.

#### What a test action runs

A test job runs `checkout` → `post-clone` → `pre-xcodebuild` → `test` → `post-xcodebuild` → `upload-artifacts` → `cleanup`. It has no stamp, export or post-actions.

The scheme's Test action must have something to run. When the repository has the scheme's shared `.xcscheme` and its Test action lists no test targets or test plan, `xcodebuild test` would fail at once ("Scheme X is not currently configured for the test action"), so the deploy check reports it under `workflowProblems` and the server refuses the deploy before it reserves a build number. A scheme the repository has no file for (one Xcode generates from a local Swift package, say) is not judged. The workflow editor and `suggest_workflow` mark schemes with tests, including the ones Xcode generates from a local package's `Package.swift`: a test target `<Product>Tests` runs in the product's scheme, any other test target in a scheme of its own. The `test` step resolves Swift packages as an archive does, then runs `xcodebuild test -scheme … -destination … [-testPlan …] -resultBundlePath <job>/result.xcresult` with the same signing flags as an archive (`-allowProvisioningUpdates`, and the team API key when there is one) and without secret variables. The worker does not need the App Store Connect key for a test job, but a deploy still does: the server reserves the build number through App Store Connect, for test-only workflows too.

Destinations:

- macOS tests run on the worker itself (`platform=macOS`).
- iOS, visionOS, tvOS and watchOS tests run on a simulator from `xcrun simctl list devices available`, using the workflow's Xcode. `recommended` picks the newest runtime of the platform and its newest iPhone, Apple Vision, Apple TV or Apple Watch. A name picks the device with that name or device type (case-insensitive) on the newest runtime that has it.
- With no simulator for the platform, the job fails before checkout ("No iOS simulator available on <machine>; install one in Xcode › Settings › Components"). The scheduler already skips machines that report no runtime for the platform ("no iOS simulator"). It knows runtimes only, not device names, so a test that names a device can go to a Mac that lacks it and fail there. Workers list runtimes with the Xcode `xcode-select` points at, every 10 minutes; the job uses the workflow's Xcode, so a runtime only one of them can use may make the two disagree.
- Two test jobs running at once on one Mac (`maxConcurrentJobs` above 1) pick the same simulator; give test-heavy Macs one slot.
- Test jobs need an updated worker: one from before test actions shows "update the worker (run the install command again)" in the queue note and gets no test jobs. Its archive jobs keep running.

The environment has `CI_XCODEBUILD_ACTION=test`, `CI_RESULT_BUNDLE_PATH`, `CI_TEST_DESTINATION_DEVICE_TYPE` and `CI_TEST_DESTINATION_RUNTIME` (for example `iPhone 17` and `iOS 27.2`), and `CI_TEST_PLAN` when set. `CI_ARCHIVE_PATH` is not set.

After the tests, pass or fail, Hangar reads the result bundle with `xcrun xcresulttool get test-results summary` (Xcode 16 or later; with an older Xcode there are no totals and the job keeps xcodebuild's reason) and logs the totals and each failing test. Failing tests fail the job with "test: 3 tests failed"; when xcodebuild fails for another reason (a compile error, say), the reason stays "test: xcodebuild exited with 65". The result bundle is uploaded as `<scheme>.xcresult.zip`, and the totals become job outputs (see the [API](api.md#test-outputs)).

Failed snapshots of [swift-snapshot-testing](https://github.com/pointfreeco/swift-snapshot-testing) go to the job's own folder: Hangar sets `TEST_RUNNER_SNAPSHOT_ARTIFACTS` (xcodebuild passes it to the tests as `SNAPSHOT_ARTIFACTS`), and uploads the folder as `<scheme>-snapshot-failures.zip` when it is not empty. Without it they would land in the user's own temporary folder on a Mac that builds locally, which `TMPDIR` cannot change: Foundation ignores it on macOS. A variable of that name in the workflow wins.

### Secret variables

Secret variables are available to `ci_scripts` hooks and post-actions but not to `xcodebuild`, so not to build phases: xcodebuild records its environment in DerivedData logs and in the result bundle, which is uploaded as an artifact. If a build phase needs a secret, write it to a file from `ci_pre_xcodebuild.sh`.

### Reserved names

Hangar sets `CI_*` (the Xcode Cloud variables), `PATH`, `HOME`, `DEVELOPER_DIR`, `USER`, `LOGNAME`, `TMPDIR` and `SHELL` for every job; a variable with one of these names is ignored with a warning in the job log, and the web UI refuses to create one. `LANG`, `LC_ALL` and `LC_CTYPE` may be overridden. `TMPDIR` is the job's own folder in the worker's work directory (`~/.hangar/worker/tmp/<job id>`, a path without spaces), created before the first hook and deleted with the job; the worker removes leftovers of a crashed run when it starts.

### Private Swift packages

Swift packages are resolved before the archive (or the tests), in a separate `xcodebuild -resolvePackageDependencies` run that uses the system git. That run, and only that run, can authenticate to github.com with the `HANGAR_GITHUB_TOKEN` variable, so private packages hosted on GitHub resolve as long as the token can read them. The archive itself then runs with automatic package resolution disabled and without the token. Packages on other hosts must be reachable without credentials.

As on Xcode Cloud, resolution only uses the versions pinned in the committed `Package.resolved`: if the file is missing, or a dependency was added or changed without updating it, the build fails with "an out-of-date resolved file was detected". Resolve the packages in Xcode and commit the updated `Package.resolved`.

### Post-actions

An entry is either a bare name (`- testflight`) or a one-key map (`- testflight: { ... }`). Every post-action accepts `requires-approval: true`, reserved for approvals, which Hangar does not have yet: a deploy of a workflow with such a step is refused (`approval_not_supported`). Unknown post-action names, unknown settings and wrongly typed settings are rejected when the file is parsed.

#### `testflight`

| Setting | Type | Default | Meaning |
| --- | --- | --- | --- |
| `wait-for-processing` | bool | `true` | Wait until App Store Connect finishes processing the build. |
| `processing-timeout-minutes` | positive integer | `60` | How long to wait for processing. |
| `groups` | list of strings | `[]` | Beta groups to add the build to. |
| `what-to-test` | bool | `true` | Set the "What to Test" text. |
| `submit-for-external-review` | bool | `false` | Submit the build for external beta review. |

While it waits, a build App Store Connect does not list yet counts as processing. An upload App Store Connect refused (an ITMS error, which it also emails) never becomes a build: Hangar reads the upload's state and fails the step with App Store Connect's reasons, instead of waiting out the timeout.

A request after the upload that App Store Connect refuses the key for (HTTP 401) is asked again up to three times, within about a minute, and so is one about groups, What to Test or the review that it does not answer. A key that stays refused fails the step while the build is processing, and is a warning after that; the build is uploaded either way, and is never uploaded twice.

## Defining the workflow in Hangar instead

An app does not need a committed `.hangar.yml`. Its workflow file can be stored in Hangar instead, in the same format, with `hangar workflows <app> --set <file.yml>` (or `PUT /apps/{id}/workflow-file`). The file is validated when you store it and again whenever a build uses it. While an app has a stored file, deploys and `hangar workflows` use it and ignore the repository's `.hangar.yml`; the commit is still resolved and recorded as usual. `hangar workflows <app> --clear` removes it, and the repository's `.hangar.yml` is required again. Stored files are limited to 64 KB. Hangar never writes to your repository, so to move a stored workflow into the repo, copy its YAML to `.hangar.yml` and clear the stored one.
