# Worker setup

`hangar-worker` runs on each build Mac, as the Mac's owner: a launch agent in their login session (`~/Library/LaunchAgents/app.hangar.worker.plist`), installed by the command in **Machines › Add Mac**. It heartbeats to the server every 30 s, long-polls for jobs and builds them in one of two ways:

- **VM builds** (the default on Apple silicon): each job runs in a **fresh macOS VM**, a clone of a prepared image thrown away when the job ends. The VM sees none of the Mac's files, cannot reach its services, the LAN or the tailnet, and never gets the machine token. This is how every new Mac should build.
- **Local builds**: each job runs directly on the Mac, as the owner, signing with the owner's login keychain. A build can read the owner's files. An Intel Mac always builds this way. See [Local builds](#local-builds).

## Add a new Mac

What VM builds need: Apple silicon, macOS at least as new as the VM image (26.6.2), Xcode, and about 105 GB free on one APFS volume (an external SSD works). Do this on the new Mac, logged in as the user the worker should run as (setting up VM builds needs an administrator's password).

1. **Install Tailscale** and log in to the tailnet the server is on.
2. **Install Xcode** from the App Store (or with `xcodes`) and open it once. Nothing else: no simulator platforms, no Homebrew. Jobs install what they need inside their VM.
3. **In Hangar, open Machines and click Add Mac.** On the new Mac, open Terminal and run the command the sheet shows, then type the pairing code:
   ```sh
   curl -fsSL http://<tailnet-host>:8787/install | sh
   ```
   The script first checks the Mac (Apple silicon, macOS, Xcode and its license, free space, Tailscale, the server) and prints a ✓/✗ list. It installs the worker into `~/.local/bin` and asks **How should <Mac> build?**: **1** in a fresh macOS VM per build (the default), **2** directly on this Mac, as you. For VM builds it enrolls the Mac **with its builds paused**, so it never builds on the host, starts the worker and runs `sudo ~/.local/bin/hangar-worker vm setup` in the same Terminal, which takes about 15 minutes (most of it a 26 GB download). For local builds it enrolls the Mac with builds on and runs `sudo ~/.local/bin/hangar-worker xcode-license install`, which installs the [license helper](#the-license-helper). Press Control-C at the password to leave that out.
4. **Watch the Mac's card on the Machines page.** It says **Not Taking Builds** (or **Builds Paused**) and lists what VM builds still need, with the command to run. When it shows its VM slot and Xcode image, click **Resume Builds**.
5. **Signing, once per server.** VM archives sign with Hangar's own Apple Development certificate: create it once in **Settings › Signing**, or take one you already have from a keychain. Settings › Signing lists the Apple Development certificates in the keychains of every Mac in Hangar (each worker reports them, never a key) and of the server's Mac; pick one and click Allow when macOS asks on the Mac that has it. Or run `hangar signing import --keychain` in Terminal on that Mac. The card says whether there is one. To share Mac apps outside the App Store, import your Developer ID certificate there in the same way (`hangar signing developer-id import --keychain`): a new Mac then needs no copy of it.

To use an external SSD for the VMs, or two VMs at once, install with `HANGAR_VM_SETUP=0` after the pipe and run the setup yourself, e.g. `sudo ~/.local/bin/hangar-worker vm setup --storage /Volumes/<SSD>/hangar-vm --slots 2`. The card always shows the right path.

**Use This Mac for Builds** on the setup page does the same for the Mac the server runs on, for the server's own user, without Terminal. On Apple silicon the page asks the build question itself, with a suggestion from the disk (local builds under 300 GB of disk or 100 GB free). VM builds enroll the Mac paused, and the page shows the `sudo … vm setup` command to run in Terminal (the server never runs sudo); local builds enroll it with builds on, building as the server's user, where a build can also read the server's data, and the page shows the `sudo … xcode-license install` command for the [license helper](#the-license-helper).

## `vm setup`

`sudo <path to hangar-worker> vm setup` does everything VM builds need, in one sudo session. It finds the worker through your own launch agent, the one the install command wrote. It checks the Mac first and stops, changing nothing, when something required is missing: Apple silicon, the virtualization entitlement, macOS against the image, Xcode, free space against the budget (the images still to make, a saved state and a job's growth per slot, and the 20 GB floor). It reports the server and Tailscale too. Then:

1. keeps the Mac awake (`pmset -a sleep 0 disksleep 0`);
2. accepts the Xcode license, and installs the helper that accepts the license of every later Xcode in your name (see [The license helper](#the-license-helper); `--skip-license-helper` leaves it out);
3. on the Mac's own disk, creates the encrypted volume `HangarVM` for the VMs (see [The VM volume](#the-vm-volume)) with the storage directory `/Volumes/HangarVM/vm` for the worker's user, mode 0700; on an external volume (`--storage`), turns its ownership on (`diskutil enableOwnership`) and creates the storage directory there;
4. turns VM builds on in the worker's configuration (`vm enable`, as the worker's user) and restarts the worker at once, so it stops taking host builds;
5. installs the network filter (see [How VM builds work](#how-vm-builds-work));
6. imports the vanilla macOS image (as the worker's user; about 5 minutes, 26 GB);
7. builds the job image from this Mac's Xcode (as the worker's user; about 10 minutes): `/Applications/Xcode.app`, else the newest `/Applications/Xcode*.app`, or `--xcode <path>`;
8. on a Mac whose VMs were in `~/.hangar/vm` (before 0.19), deletes that folder: the images are on the volume now;
9. restarts the worker, which saves each slot's state when it starts.

### The VM volume

On the system's Data volume, Time Machine's local snapshots (taken every hour or two, kept a day) hold the blocks of every deleted job clone and every re-saved slot state, so VM builds there turn into tens of GB of "System Data" that macOS frees only when it runs short. Time Machine takes no snapshots of a volume it does not back up, so the VMs get an APFS volume of their own, excluded from Time Machine (`tmutil addexclusion -v`) and Spotlight (`mdutil -i off`): a deleted clone frees its space at once. The volume shares the disk's free space with the rest of the Mac; nothing is set aside for it.

FileVault covers only the Data volume, so the VM volume is encrypted with its own random passphrase, in `/Library/Application Support/Hangar/vm-volume.key` (root only, on the Data volume, so FileVault covers it). A LaunchDaemon, `app.hangar.vm-volume`, unlocks the volume with it at every boot; the worker waits up to two minutes for it when it starts. If the card says the volume is not mounted, run `vm setup` again: it unlocks the volume and restarts the worker. To remove it all: `sudo launchctl bootout system/app.hangar.vm-volume`, `sudo diskutil apfs deleteVolume HangarVM` (its images go with it), then delete the key, `vm-volume.sh` next to it and `/Library/LaunchDaemons/app.hangar.vm-volume.plist`.

Steps that are done already are skipped, so running it again finishes an interrupted setup, and on a Mac that is set up it changes nothing and leaves the worker running. `--dry-run` prints the checks and the steps without sudo. Options: `--storage` (another APFS volume, such as an external SSD, instead of the VM volume), `--slots`, `--cpus`, `--memory-gb`, `--xcode`, `--config`.

The image itself holds only what a job needs: macOS, the Xcode, a standard user `builder` that owns an empty `/opt/homebrew`, and the `/Volumes/workspace` volume. `vm image build --homebrew`, `--metal-toolchain` and `--platform iOS` (a simulator runtime, for test jobs) add more, when a project needs them.

## When Xcode is updated

For the VM images, nothing to do; the Mac's own Xcode may want its license accepted, which the [license helper](#the-license-helper) does by itself. The App Store (or you, with a download from Apple) replaces `/Applications/Xcode.app`, and builds go on meanwhile: each VM image has its own copy of Xcode. The worker looks every minute, and once the new Xcode is complete and has not changed for two minutes it builds an image from it by itself, without sudo and without a restart (10 to 20 minutes, longer with simulators), then saves the slots' states. The Mac's card says how far it is.

- **What the image holds.** The same as the newest image there: its simulator platforms, its disk size, and Homebrew and the Metal toolchain when that image was built with them. An image from before the worker did this does not say whether it has those two. If yours has, add `"homebrew": true` or `"metalToolchain": true` to its `images/<name>/image.json` in the VM storage, once; later images carry it on.
- **Which Xcode.** `/Applications/Xcode.app`, or the newest `/Applications/Xcode*.app` when there is none by that name. For another one kept next to it, run `vm setup --xcode <path>`, which the card shows. A new build of the same version (a release candidate, then the final) gets an image of its own, `xcode-27.3-<build>`, and builds use the newer one.
- **An Xcode with files that are not Apple's.** Xcode's own build service sometimes leaves a file inside `Xcode.app` while it builds a project. The Mac does not mind, but in a new VM macOS checks the whole signature first, finds the extra file and asks a person, which would hang the VM for ever. So the worker makes a copy next to its work directory (an APFS clone: under a minute, next to no space), removes from it whatever Apple's signature does not cover, logs what that was, and has `codesign` check that the rest is complete, unchanged and signed by Apple as Xcode. Only that copy goes into the VM, where it is checked again before anything runs it. Your Xcode is only read. One with a changed or missing file, or another signer, gets no image, and the card says so: install it again.
- **A downloaded Xcode.** One downloaded with a browser is quarantined. The flag is removed too, from the copy in the VM; the Mac's own Xcode keeps it.
- **A newer macOS.** An Xcode that does not run on the macOS of the base image gets a newer base first, by itself, when this version of Hangar names one: it is the only image the worker downloads unasked, checked against the digest in Hangar's code. Otherwise nothing is copied or tried again and again: the card says which macOS is missing, and the worker goes on by itself once a suitable base is there. Meanwhile builds use the images that exist, or another Mac.
- **Room.** macOS runs two macOS VMs at once, so the image build takes a VM slot. With two slots, builds go on in the other one; with one, they wait until it is done. When every slot is busy, the image gets the next one that comes free. It starts only with room for the image, its slot states and `jobReserveGB` for a build in every slot, above `floorGB`; the card says how much is missing. Your own VMs count towards the two: the worker then tries again every five minutes.
- **When it hangs.** Every step in the VM has a time limit, several times what it normally takes (30 minutes for Xcode's first launch). Past it the build counts as failed, its VM and files go, and the reason names the step.
- **When it fails**, the card shows the reason and when the worker tries again: after 5, 15, 45, then every 120 minutes. `vm status` and the worker's log have it too.
- **A paused Mac** starts no image build and boots no VM to save a slot's state, because you want it quiet; it starts when you resume builds. One already running finishes, as a build does.
- **By hand**, when it keeps failing: pause builds, then run `sudo ~/.local/bin/hangar-worker vm setup` in Terminal (the card shows the exact command). It builds the image and restarts the worker.

**Workflows that name the old version.** The old image goes once the new one exists and no queued or running job needs it. A workflow that asks for `xcode: "27.2"` keeps getting 27.2 while any Mac that can take the job has it. When none has, it is built with the nearest newer Xcode, and says so in the job's log, on the build page and in the Deploy sheet ("workflow asks for Xcode 27.2; built with 27.3"). It never gets an older one. A build that asks for 27.3 while its image is being made waits in the queue ("building its VM image with Xcode 27.3") and starts by itself. The rule in full: [`xcode` in .hangar.yml](hangar-yml.md#xcode-versions).

### The Mac's own Xcode

A Mac that builds locally builds with it, and a VM Mac exports its archives with it. After an update it may want its license accepted or its first launch run. The worker checks both on every new Xcode, in the background. What it finds is on the Mac's card, with the exact command:

- **The license** is accepted by the [license helper](#the-license-helper) within three minutes, once you have installed it. The card says so meanwhile. Without the helper, or when the license is still missing after five minutes, it is yours to accept: `sudo /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild -license accept`. Until then `xcodebuild` refuses everything, so the Mac gets no local build and no archive that would use that Xcode. They go to another Mac, or wait with the reason in the queue note, and start by themselves within two minutes of the fix. Tests on a VM Mac go on.
- **The first launch** the worker runs itself, without sudo, while no build runs on the Mac and builds are not paused there. On a Mac that is never idle it waits half an hour, then lets the running builds end before it takes new ones. Builds that need the Xcode wait while it runs, for ten minutes at most. When it fails, builds go on and the worker tries again after 5, 15, 45, then every 120 minutes. The card shows a warning; run the same command with `-runFirstLaunch` only if builds fail with that Xcode.
- **No answer from `xcodebuild`** within three minutes is a warning too, and builds go on. macOS may be asking on that Mac whether to open a downloaded Xcode: open it there once.

**What still needs you:** the license when the license helper is not installed, and the other two if builds fail; a newer Hangar (or `vm image import` by hand) when the new Xcode wants a newer macOS than the base image Hangar names; a macOS update on the Mac when even that image is newer than the Mac; and room, when the card says how much is missing.

### The license helper

Accepting Xcode's license takes root, so after an update with a new license every build that needs the Mac's own Xcode would wait for somebody with a password. The helper does it instead. The [install command](#the-install-command) sets it up on every new Mac: `vm setup` on one that builds in VMs, the script itself on one that builds locally. `HANGAR_LICENSE_HELPER=0` leaves it out of both. An update installs nothing with sudo; when the helper is missing or out of date, it prints the command. To install it yourself, once per Mac:

```sh
sudo ~/.local/bin/hangar-worker xcode-license install
```

**Installing it means you agree, now and in advance, to the [Xcode and Apple SDKs license](https://www.apple.com/legal/sla/) of every Xcode installed on that Mac later.** Hangar accepts each one in your name, without asking. `vm setup` installs it as well unless you pass `--skip-license-helper`. Running the command again is safe: it changes something only when the installed files differ from this worker's. After a worker update that changed the helper, a Mac with a new license shows the command again. `--dry-run` prints the files and commands, `xcode-license status` says whether it is installed and current (`doctor` too, as `xcodeLicenseHelper`), and `sudo … xcode-license uninstall` removes it. Licenses accepted so far stay accepted.

It is a LaunchDaemon, `app.hangar.xcode-license`, that runs a root-owned script when it is loaded, when something in `/Applications` changes, and every three minutes. The script looks at every `/Applications/Xcode*.app` and at the Xcode chosen with `xcode-select`. Those belong to an ordinary user, so it runs nothing from them, not even `xcodebuild`, and nothing else a user can change, such as `hangar-worker`. It only reads the license's number and type and the Xcode's version, ignores anything that does not look exactly as it should, and records them in `/Library/Preferences/com.apple.dt.Xcode.plist` as `xcodebuild -license accept` does. Somebody who tampers with an Xcode gains no more than a license recorded as accepted. Each acceptance is one line in the system log:

```sh
log show --last 7d --predicate 'process == "logger" AND eventMessage CONTAINS "license"'
```

## How VM builds work

With VM builds on, a Mac runs **every** job in a fresh macOS VM and none on the host: a clone of a prepared image, restored from a saved state in a few seconds, thrown away when the job ends. In the VM the job runs as a standard user `builder` that owns an empty `/opt/homebrew`, so a `ci_post_clone.sh` can unpack Homebrew there and `brew install` without sudo (`curl -fsSL https://github.com/Homebrew/brew/tarball/main | tar xz --strip-components 1 -C /opt/homebrew`). The VM sees none of your files, cannot reach this Mac's services, the LAN or the tailnet (a pf filter), and never gets the machine token: it talks to the server through the worker with a token that works only for its own job. Why, and what was measured: [the VM builds design](superpowers/specs/2026-11-05-vm-builds-design.md).

A Mac with VM builds on but not ready (no network filter, no image, a worker without the virtualization entitlement) takes **no** jobs, rather than building on the host; its card on the Machines page says what is missing. A Mac without VM builds builds locally.

What it needs: Apple silicon, an up-to-date worker (the install scripts sign it with the `com.apple.security.virtualization` entitlement), and room on one APFS volume: about 26 GB for the vanilla macOS image, 6 GB more for an image with Xcode (plus 8 to 17 GB per simulator runtime, and 3 GB for the Metal toolchain if asked for), a few GB per slot's saved state, and up to `jobReserveGB` (15) per running job, above a floor of `floorGB` (20) that the worker never goes below. A Mac whose internal disk cannot hold that uses an external APFS SSD.

A VM Mac gets a build only with `floorGB` and `jobReserveGB` free, and another `jobReserveGB` for every build it is running; the build waits otherwise ("only 30 GB free (needs 35 GB)").

**What a job sees in its VM.** The same steps and `CI_*` variables as on the host, with the workspace in `/Volumes/workspace/hangar`, `HOMEBREW_NO_AUTO_UPDATE=1` set, and Xcode at `/Applications/Xcode.app`. The job log's first line says how the VM came up ("VM: restored slot 0's saved state in 4.5 s"). `tools:` in `.hangar.yml` is not checked on a VM Mac: a `ci_post_clone.sh` installs what it needs, as on Xcode Cloud. The workflow's `xcode:` is matched against the images (see [When Xcode is updated](#when-xcode-is-updated)).

**When things go wrong.** A job that runs longer than `vm.jobTimeoutMinutes` (default 120) is cancelled and its VM stopped. A cancelled job's VM gets a minute to report, then is stopped. A VM that stops or stops answering fails its job with the reason. The worker deletes every leftover clone when it starts, and a crashed worker's VMs end with it. When macOS on the Mac is updated, a saved state may no longer restore: the next job cold-boots (about 20 s more) and the slot is saved again afterwards.

**Other VM commands.** They run as the worker's user, which owns the storage: `~/.local/bin/hangar-worker vm …`. `vm status` prints the card's report as JSON, `vm image list` lists images and slot states, `vm smoke` boots a job's VM from slot 0, runs a command in it and deletes it, `vm slots prepare` saves the states again (stop the worker first), `vm disable` turns VM builds off (images and states stay), and `vm image remove <name>` deletes an image. `vm network install` and `vm network uninstall` need root (`sudo ~/.local/bin/hangar-worker vm network …`; `--dry-run` prints the rules and commands). The network filter is the pf anchor `com.apple/250.HangarVM` (`/etc/pf.anchors/app.hangar.vm`) and a LaunchDaemon, `app.hangar.pf`, that loads it at every boot; `/etc/pf.conf` is not changed. It lets this Mac open connections into the VMs (SSH) and lets the VMs use DNS and the internet; everything from a VM to this Mac, private ranges (10/8, 172.16/12, 192.168/16), the tailnet (100.64/10), link-local, multicast and IPv6 is dropped.

**The signing identity.** VM archives sign with the Hangar server's one Apple Development identity, which each archive's assignment carries into its VM; a VM never creates certificates of its own. In the VM it goes into a keychain made for that job, with a random password that stays in the guest worker's memory; the key is imported so it cannot be exported again, and the keychain goes with the clone. Create it once in Settings › Signing (or `hangar signing create`), or import one you have: from a keychain (`hangar signing import --keychain` on the Mac that holds it; macOS asks once to allow exporting the key) or a `.p12` (`hangar signing import <file.p12>`). VM archives wait until the server has one; tests do not need it. Only to make one worker use a different identity: `HANGAR_P12_PASSWORD=… hangar-worker vm identity import <file.p12>` as the worker's user; `vm identity remove` goes back to the server's.

**Developer ID exports.** They run on the Mac itself, after the VM is gone. The worker signs with a Developer ID certificate from its own user's keychain when it has a valid one for the app's team, and else asks the server for the one in Settings › Signing. That one goes into a keychain made for the export: a random password that stays in the worker's memory, a key that cannot be exported again, and a place at the end of your keychain search list, because Xcode looks nowhere else. Your default keychain does not change. The keychain is deleted when the export ends, also when it fails or is cancelled; a worker that was killed in the middle deletes it when it starts again. A VM never gets this certificate.

**External storage by hand.** `vm setup --storage` does this; by hand: format the SSD as APFS, `sudo diskutil enableOwnership /Volumes/<SSD>`, then create the directory owned by the worker's user with mode 700. An external volume ignores ownership by default, which would let every user of the Mac read a running job's clone; the worker refuses such a volume. FileVault or an encrypted volume is recommended: a deleted clone is not scrubbed.

## Pause builds on a Mac

To keep a Mac free for your own work (the Mac that runs the server, say), turn builds off there: **Pause builds** on its card on the Machines page, or `hangar machines pause <name>`. The scheduler then gives it no new jobs; a build it is running finishes. Nothing is uninstalled and no administrator is needed: the worker keeps reporting, so the Mac stays online on the Machines page, and it still updates itself. A VM Mac boots no VM of its own while paused: no image build for a new Xcode, no slot state saved. Builds that only that Mac could run wait in the queue ("builds paused"), and the Deploy sheet says so before you deploy. **Resume builds** (or `hangar machines resume <name>`) turns it back on, and waiting builds start at once. A new Mac meant for VM builds is enrolled paused until they are ready (see [Add a new Mac](#add-a-new-mac)).

## Disk space

The worker cleans up after itself; nothing needs removing by hand. When it starts and every hour it removes:

- on a VM Mac: job clones and unfinished images no process is still assembling, slots beyond `vm.slots`, a job image whose Xcode is no longer on the Mac once a newer image exists (never the newest, and never one a queued or running job gets, be it a newer one than its `xcode:` names), a base image once a newer base exists, and the host workspaces left from building on the host. The newest base stays: a job image is its APFS clone, so it costs only the blocks the image build changed (about 2 GB), while getting it again is a 25 GB download;
- on a host-build Mac: an app's workspace (checkout and package caches) once the app has not been built there for 14 days. Its next build clones again;
- everywhere: Hangar's own folders in the temporary directory (`hangar-*`) once nothing in them changed for a day, and job `TMPDIR`s of jobs that are not running.

Each removal stays inside the Hangar folder it belongs to, and each sweep that removes something logs one line saying what went and how much it freed. The Mac's card shows what Hangar uses there ("Hangar uses 51 GB"), counted the way APFS stores it: an image, its slots and the job clones share most of their blocks, which `du` counts once per file (136 GB for the same folder).

## Where builds happen

Checkouts, DerivedData, job folders and each job's `TMPDIR` go to the worker's work directory (mode 0700), which never has a space in its path: projects written for Xcode Cloud (`/Volumes/workspace/repository`) often use `$CI_PRIMARY_REPOSITORY_PATH` unquoted. By default it is `~/.hangar/worker` for the usual configuration under `~/Library/Application Support/Hangar/worker` (the data directory itself when its path has no spaces). Set another with `hangar-worker setup --work-dir <path>` or `"workDirectory"` in `config.json`. The first time a worker starts with a new work directory it moves the cached workspaces there (a rename, instant on the same volume), so the next build fetches instead of cloning; Xcode rebuilds what it keyed to the old path once.

On SIGTERM (`launchctl bootout`, a restart, an update) the worker stops asking for jobs, cancels a running build with the reason ("hangar-worker on <Mac> was stopped (SIGTERM) during archive"), cleans up and exits. Check the Machines page for running jobs before restarting a worker by hand: `launchctl kill SIGTERM gui/$(id -u)/app.hangar.worker` restarts it (launchd starts it again), `launchctl bootout gui/$(id -u)/app.hangar.worker` stops it until the next login. Its log is `~/Library/Logs/Hangar/worker.log`. The worker runs while you are logged in: after a reboot, log in (or turn on automatic login) for it to start.

## Local builds

A local Mac runs the repository's scripts on the Mac itself, as the owner, uses the Mac's Homebrew, and signs with the owner's login keychain, so a build can read the owner's files: the Machines page and the worker's log say so. Install with `HANGAR_VM=0` after the pipe (`curl … | HANGAR_VM=0 sh`), or answer **2** when the script asks; the Mac is enrolled with builds on and never asked about VMs. An Intel Mac always builds this way. To move a local Mac to VM builds later, run `sudo ~/.local/bin/hangar-worker vm setup` on it.

### Local-build checklist

1. **Stop the Mac from sleeping** (sleep stops builds):
   ```sh
   sudo pmset -a sleep 0 disksleep 0
   ```
2. **Install Xcode**, then:
   ```sh
   sudo xcodebuild -license accept
   xcodebuild -downloadPlatform iOS
   ```
   The licenses of later Xcodes are accepted in your name by the [license helper](#the-license-helper), which the install command sets up.
   The install command runs `sudo xcodebuild -runFirstLaunch` when it is still needed.
3. **Install Homebrew**, then:
   ```sh
   brew install xcodegen rclone
   ```
   (From a checkout of this repository, `brew bundle --file scripts/worker/Brewfile` does the same.)
4. **Install the worker** with the command from **Add Mac**, as in [Add a new Mac](#add-a-new-mac), choosing local builds.
5. **Run the doctor**: `~/.local/bin/hangar-worker doctor`. Confirm `"canSignWithoutPrompt" : true`. If it cannot sign, open Keychain Access, find the Apple Development private key, and under Access Control allow `codesign`. Until then the scheduler gives this Mac no signing jobs.
6. **Check from the server** that the machine is online: `hangar machines list` shows its Xcode, `canSignWithoutPrompt: true`, and `tools` containing `xcodegen` and `brew`.

You do not create the signing identity by hand. The first archive with the App Store Connect team API key (or, with an individual key, the Xcode account) creates the Apple Development identity and its private key in the login keychain. The worker reports `canSignWithoutPrompt` `false` until it exists; after the first archive, run the doctor again and, if needed, do the Access Control step above.

A Mac that builds without VMs needs this Apple Development identity for Developer ID apps too: the archive step signs with it, and the Developer ID certificate only signs the export. The export works as on a VM Mac (**Developer ID exports**, above), so the Developer ID certificate in Settings › Signing is enough for that part. Build scripts here run as you, though, and can read the worker's token. During any Developer ID job on this Mac, a malicious script could use the token to get that certificate and its key from the server and keep them, not only sign with them. VM builds do not have this risk. Without them, build only repositories you trust on this Mac.

## The install command

The script checks the downloaded `hangar-worker` against the SHA-256 the server wrote into it and stops with "SHA-256 mismatch" if they differ. It downloads it into `~/.local/bin` (no `sudo`), enrolls the Mac with the code, which gives it its machine token, runs `hangar-worker setup` (the configuration goes to `~/Library/Application Support/Hangar/worker/config.json` with mode 0600), writes `~/Library/LaunchAgents/app.hangar.worker.plist`, loads it with `launchctl bootstrap gui/$(id -u)` and runs the doctor. The one thing it does with `sudo` comes last, on a new Mac only: `vm setup`, or the license helper on a Mac that builds locally. The token travels from the server's answer to `hangar-worker setup` in the environment: it is never in a command line, on screen or in a log. The sheet shows the Mac as connected once its worker sends its first heartbeat.

Use the server's own address and port, `http://<tailnet-host>:8787` (the one the server listens on), not an HTTPS name from `tailscale serve` or another proxy: the script downloads the worker and enrolls through the address it was fetched from, always over plain `http://`, and the worker keeps that address in its configuration.

A code is good for one Mac and 15 minutes; **Get a New Code** in the sheet makes another. After 10 wrong codes from one Mac within 10 minutes the server refuses that Mac's codes for the rest of those 10 minutes.

Options go in the environment of `sh`, after the pipe, e.g. `curl -fsSL http://<tailnet-host>:8787/install | HANGAR_MACHINE_NAME=mini-2 sh`:

| Variable | Default | |
| --- | --- | --- |
| `HANGAR_MACHINE_NAME` | the Mac's local host name (`scutil --get LocalHostName`) | How the Mac appears in Hangar. If the name is taken, the script stops and says so; the code stays valid |
| `HANGAR_PAIRING_CODE` | asked for on the terminal | For unattended installs |
| `HANGAR_VM` | asked on Apple silicon; `1` without a terminal | `1` builds in VMs, `0` builds locally (enrolled with builds on, no VM setup) |
| `HANGAR_VM_SETUP` | asked (yes when VM builds were picked at the question) | `1` runs `vm setup` after a new install without asking, `0` skips it and prints the command |
| `HANGAR_LICENSE_HELPER` | `1` | `0` leaves out the [license helper](#the-license-helper), on a VM Mac too (`vm setup --skip-license-helper`), and prints the command. Without a terminal or an administrator, a Mac that builds locally only gets the command printed |
| `HANGAR_BIN_DIR` | `~/.local/bin` | Must be writable by you; the plist points at the binary there, so the idle self-update can replace it |
| `HANGAR_MAX_JOBS` | `1` | Builds this Mac runs at once |
| `HANGAR_WORKER_CONFIG` | `hangar-worker`'s default | Another configuration file; the agent is then started with `--config` |
| `HANGAR_NO_LAUNCHD=1` | | For testing: download, enroll and write the configuration only; no launchd agent, no doctor |

The server must have `hangar-worker` next to `hangar-server` (install-server.sh puts it there); otherwise the sheet says so and the script stops with "the server has no hangar-worker to hand out". The command needs the server's tailnet address: if you opened Hangar on `localhost`, replace that in the command.

**To update, run the command again** (the worker also updates itself when idle, never during a build). The script installs the new binary and runs `hangar-worker check`, which asks the server whether this Mac's token is still valid. If it is (and the configuration points at the same server), it skips the code and the build-mode question, restarts the agent (a build in flight is cancelled with the reason, see [Where builds happen](#where-builds-happen)), runs the doctor and prints "Updated <name>". It never asks for a password. If the machine was removed in Hangar, it asks for a new code and enrolls the Mac again. If the server cannot be reached, it stops without enrolling anything. A configuration for a different server is replaced after a warning.

`hangar-worker check [--config <file>]` exits 0 when the token is accepted (it prints the machine's name), 3 when the server refuses it, 4 when the server cannot be reached and 2 when the configuration cannot be read.

The worker the server hands out is universal (Apple silicon and Intel). Before enrolling, the script checks that it can write the configuration, so a permissions problem never leaves a machine in Hangar without a worker.

## Team and individual API keys

The App Store Connect key is a server setting (Settings › App Store Connect), never a job variable: the assignment carries it, and the worker writes its `.p8` only while the archive, test or export `xcodebuild` and each post-action run. With a team key (one with an issuer ID), archive, export and the TestFlight upload pass `-authenticationKeyPath`, `-authenticationKeyID` and `-authenticationKeyIssuerID` to xcodebuild. xcodebuild does not accept individual keys, so with an individual key those flags are left out and `-allowProvisioningUpdates` uses the Apple account signed in to Xcode on the Mac; the job log says "No team API key; xcodebuild signs with the Xcode account on this Mac." Build numbers and TestFlight processing, groups and review still go through the App Store Connect API with the individual key. An archive fails before checkout when the server has no key. Build phases and package plugins run as the worker's user while those steps run and can read the `.p8`: on a local Mac that exposure remains, and only VM builds keep the key away from the build.

**A VM has no Xcode account.** So with an individual key, archives do not go to a VM Mac: they wait with "needs a team App Store Connect key (with an issuer ID): a VM has no Xcode account", in the queue and in the Deploy sheet, and run on a local Mac whose owner is signed in to Xcode. Add the issuer ID in Settings to archive on VM Macs. Test jobs need no key and run there either way.

## Secrets and xcodebuild

Variables marked secret are masked in every log line and are never passed to `xcodebuild archive` or `-exportArchive`, because xcodebuild records its environment in DerivedData logs and in the result bundle, which is uploaded as an artifact. The one exception is Swift package resolution: the separate `xcodebuild -resolvePackageDependencies` run before the archive gets `HANGAR_GITHUB_TOKEN` (and nothing else secret), so private packages on GitHub resolve. Hooks and post-actions still receive every variable. As-file variables are written under the job directory with mode 0600 and overwritten with zeros when the job ends.

## Crash recovery

When the worker starts it removes job directories left in `<work directory>/jobs/` (and an older `<data directory>/jobs/`) by a previous crash, wiping each one's secrets first, and the job `TMPDIR`s left in `<work directory>/tmp/`. The cached per-app checkouts are kept.
