# Development profiles for the bundle IDs an archive actually signs

*2026-12-10. Amends decisions 20 and 21 of [the VM builds design](2026-11-05-vm-builds-design.md).*

## Why

A VM archive signs with development profiles the server makes before the VM boots. The server never sees the
project, so it guesses which bundle IDs the archive signs: the App Store Connect app's bundle ID and the registered
IDs under it (`<root>.*`, and since 2026-12-10 `<root>-*`). Any target the guess misses gets no profile, is not
reported missing, and the archive fails with Xcode's "requires a provisioning profile". The development-key fallback
never triggers, because nothing is missing as far as the server knows.

It happened with NepTunes: its embedded helpers are `pl.micropixels.NepTunes-Dock` and
`pl.micropixels.NepTunes-Widget`. The same archive passes on a host Mac, where Xcode's automatic signing sees every
target. Which Mac takes a deploy decides whether it builds, and that must not be.

The owner chose to take the list from the project itself, as Xcode resolves it inside the guest (option B), over
parsing the project on the server from GitHub (option A).

## Goals

- A VM archive gets a development profile for every bundle ID the archive signs that needs one and that is
  registered for the team, whatever the ID's name and however the project is laid out (pbxproj, xcconfig chains,
  XcodeGen, Tuist, build-setting variables).
- An ID the archive needs but cannot have a profile for is reported missing, by name and with the reason, so the
  development-key fallback applies and the log says what to fix.
- An archive that builds on a host Mac builds in a VM too, given registered IDs.

## Non-goals

- Registering bundle IDs or synchronising capabilities at Apple. Still the owner's job, or the development key's.
- Changing host (non-VM) builds. They keep automatic signing with the server's key.
- Distribution profiles. Unchanged: the server makes development profiles only.

## Anti-goals

- Any App Store Connect key of the server's entering a guest (decision 19 stands).
- A guest obtaining a profile for another of the team's apps by naming its bundle ID. The list comes from build
  code, so the server treats it as a request, not a fact.
- A guest reaching the server's API with anything but its own job token (the anti-goal in the VM design stands):
  the request goes through the host, which uses its machine token.

## Approaches

- **A. The server parses the project from GitHub before the VM boots.** Reuses the add-app wizard's pbxproj and
  XcodeGen parser and keeps provisioning before boot. Rejected: a parser is not Xcode. xcconfig-only IDs, XcodeGen
  includes and build-setting variables are guessed or missed, and a miss fails exactly as today, silently.
- **B. The guest asks Xcode, the host fetches the profiles mid-job.** *(Chosen.)* After checkout and package
  resolution the guest asks Xcode which bundle IDs the archive signs, sends that list to the host over the SSH
  session they already share, and the host asks the server for profiles for that list. Exact for every project
  layout. Costs a request–reply in the middle of the job and a server-side check of an untrusted list.
- **Keep guessing by name, wider.** The dash rule shipped on 2026-12-10 is this. It fixes NepTunes and nothing
  else, so it stays only as the fallback below.

## Design

### When

Provisioning moves from before the VM boots to the archive step, between package resolution and the archive
itself (where the signing `-xcconfig` is written today). The host no longer asks for profiles before boot, and the
job bundle carries no profiles or development key any more, only the identity as today. *(Builder's call whether
the pre-boot request is removed or kept as a warm-up; the answer the archive uses must be the mid-job one.)*

Consequence, accepted: an iOS-family archive that cannot be signed now fails in the archive step, after the VM has
booted and checked out, instead of before boot. The failure names every missing ID and why, as today.

### What the guest lists

The bundle IDs of every target the scheme's archive builds and signs as a bundle that can carry a provisioning
profile: applications, app extensions, XPC services, system extensions, login-item and other helper apps, App
Clips, watch apps. Not frameworks, static or dynamic libraries, package targets, resource bundles or macros, which
refuse a profile. Taken from Xcode for the archive action of the job's scheme, configuration, platform and
destination, with the job's `-xcconfig`/variables applied as the archive will see them, so the IDs are the resolved
values. *(Builder's call how: for example `xcodebuild -showBuildSettings -json` for the archive action, filtered by
product type.)* De-duplicated, sorted, capped at 64 IDs; more fails the step.

If Xcode cannot list them (the command fails or returns nothing usable), the guest logs why and the request falls
back to today's guess by name (root, `root.*`, `root-*`). Builds that work today keep working.

### Guest → host → server

- The guest prints one request line on standard output, the way it prints `hangar-result`/`hangar-handoff`
  today, with the job's platform and the list. It then waits for one reply line on standard input, alongside
  `cancel`, which keeps working while it waits. *(Builder's call on the line format and the wait's timeout.)*
- The host reads the request, calls `POST /worker/jobs/{id}/provisioning` with its machine token (allowed while
  the job runs), now with the list in the body, and writes the answer back: profiles, notes, missing, and the
  development key when something is missing, exactly what the job bundle carries today.
- One request per job. A second request line is ignored and logged.
- The guest installs the profiles in both of Xcode's profile directories and writes the `-xcconfig` as today, or
  archives automatically with the development key when one came.

### What the server accepts

The server answers for the intersection of the list with the team's registered bundle IDs of the archive's
platform, minus the IDs that belong to another app:

- **Another app's:** each listed ID is owned by the app whose root is its longest match (equal to, or under it by
  `.`/`-`), among this app's root, the bundle IDs of the team's App Store Connect apps (fetched at request time)
  and the roots of the other apps Hangar knows. An ID owned by an app other than this one is refused. So a parent
  app's build (`com.acme`) cannot take a nested app's IDs (`com.acme.pro.*`), and a nested app's build can still
  take its own. *(Designer's call, from the builder check.)* A registered ID that no known app's root matches is
  accepted: a known residual, since neither App Store Connect nor Hangar records an owner for it.
- **Unregistered:** an ID in the list but not registered for the team becomes missing, with
  "not registered for this team — register it in Certificates, Identifiers & Profiles". On macOS it is only a
  note, not missing: the guest cannot tell whether a macOS target needs a profile at all, and an unregistered
  helper without restricted entitlements signs with the certificate alone today, so it must not flip the archive to
  the development key. *(Designer's call, from the builder check.)*
- **Refused as another app's:** missing, with "belongs to <other app>", and logged on the server as a refused
  request.
- **When the development key comes** *(owner's call, 2026-12-10)*: only when a profile is missing for one of this
  app's own IDs (its root, `root.*` or `root-*`), and never when the list also holds a refused ID. Otherwise a build
  could summon the key by listing a made-up ID, or use it to have Xcode create the profile the server just refused.
  Without the key, an iOS-family archive with anything missing fails the archive step before `xcodebuild archive`,
  naming every missing ID and its reason; a macOS archive goes on, since its targets may sign with the certificate
  alone. *(Builder's call 10 in the plan.)*
- Everything else works as today: reuse an active profile holding Hangar's certificate, create one otherwise,
  log each created profile on the server and in the archive's log.

The concurrent-call merge (`inFlight`) keys on the list as well, so two jobs with different lists never share an
answer. No new cache.

A request without a list (the fallback, or an older worker) gets today's guess by name. A newer server therefore
works with older workers, and the dash rule remains the guess.

### Docs

Decisions 20 and 21 of the VM design get an amendment pointing here, including the moved failure point and the
removal of the "not reported missing" limit. `docs/api.md` describes the provisioning request's list and the
ownership rule.

## What's left to the builder

- The exact Xcode invocation and product-type filter, and how the job's xcconfig/variables are applied to it.
- The line format, the wait's timeout and how cancel interrupts the wait.
- Whether the pre-boot provisioning request disappears or stays as a warm-up.
- How the server fetches the team's other apps (and whether it may reuse one fetch per request).
- Tests, following the repository's existing suites for the guest, the host relay and `DevelopmentProfileService`.

## Done when

- A NepTunes `Internal` archive builds on a VM Mac (rurzobuk-max) as it does on the mini, with profiles for
  `pl.micropixels.NepTunes-Dock` and `pl.micropixels.NepTunes-Widget` in the log.
- A test shows a guest list naming another app's bundle ID gets no profile and is reported missing with the reason.
- A test shows an unregistered ID is reported missing and brings the development key when one is set.
