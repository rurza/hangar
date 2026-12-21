# One Developer ID certificate for every Mac

**Date:** 2026-12-21
**Status:** Design, built in the same branch. Asked for by the author after Herald's first build: it
archived on the Mac mini and then could not be exported, because only the MacBook had the
Developer ID certificate.

## What it does

The owner gives Hangar their Developer ID Application certificate once, in Settings › Signing or with the
CLI. From then on any Mac can export a Developer ID app. A Mac without a certificate of its own gets
Hangar's for the length of the export, in a temporary keychain that is deleted afterwards.

This is the native equivalent of fastlane `match` that the first design kept as a fallback. It is
needed: an App Store Connect API key cannot use Apple's cloud-managed Developer ID certificate, whatever
its role. TestFlight and App Store exports are not affected; those stay cloud-managed.

## Decisions

1. **Handed out per export, not installed on each Mac.** Installing Hangar on a Mac copies no key to it.
   The result is what was asked for, a new Mac signs at once, and there is one place to replace the
   certificate and no Mac to clean up when one is retired.
2. **Not `match` itself.** It needs Ruby, a repository or bucket and one more password, and it installs the
   certificate permanently on every Mac. Hangar already has a server with sealed secrets. An app that uses
   `match` needs its certificate imported into Hangar once, too: a Mac is chosen before `ci_post_clone.sh` runs
   (decision 7), and on a VM Mac that script runs in the VM and the export outside it.
3. **A Mac's own certificate wins.** When the worker's keychain has a valid Developer ID certificate of the
   right team, the export uses it as before and the server's key never leaves the server.
4. **Asked for at the export, not sent with the job.** The worker asks when the export starts, after the
   app was built. The server answers only the Mac the job is assigned to, only for a Developer ID
   archive, and only while its export step runs. The certificate has to be the team's that the workflow names, or
   else the one the worker found in the archive. A VM guest can never get it: its job token is refused,
   and the export runs on the host.
5. **The key cannot be taken out of the temporary keychain**, and only Apple's signing tools may use it
   without asking. The keychain has a random password that exists only in the worker's memory. It is added
   at the end of the user's search list, because Xcode looks nowhere else, and the default keychain is
   never changed.
6. **Nothing is left behind, and the user's list survives.** The keychain goes when the export ends, however it
   ends. A worker that was killed in the middle removes it at its next start. `security` empties the user's list
   before it writes the new one, so a change once begun is never stopped, not by a cancelled job and not by a time
   limit. One that hangs for 30 seconds is no longer waited for, and nothing else changes the list until it ends.
   Exports that need Hangar's certificate fail meanwhile, with that reason.
7. **A Mac that could not sign is not given the build.** The scheduler and the deploy check say that there is
   no Developer ID certificate, before anything is compiled and before a build number is spent.
8. **The certificate that issued it travels with it.** A fresh Mac may not have Apple's intermediate
   certificate, and signing fails without it. The server finds it when the certificate is imported and refuses
   an import it cannot complete.
9. **Only the owner can import or remove it**: from one of their devices, or with an API token of the `owner`
   scope, which only `hangar-server token create` on the server's Mac makes. A `read`, `deploy` or `configure`
   token cannot. Neither can an agent: `hangar mcp` and the server's MCP address refuse an `owner` token. Hangar
   never creates or revokes a Developer ID certificate: Apple allows few of them, and revoking one breaks apps
   already shipped.

## What remains exposed

On a Mac that builds without VMs, build scripts run as the worker's own user and can read the worker's token.
During any Developer ID job on that Mac, a malicious script could use the token to get the certificate and its
key from the server, and so keep them, not only sign with them while the keychain exists. Decisions 4 and 5 do
not prevent that: whoever has the token can also report that the export runs. Such a Mac is already trusted with
the App Store Connect key in the same way.

VM builds do not have this exposure: no build code runs on the host, and a VM never gets the worker's token. Use
them, or build only repositories you trust on a Mac without VMs.

## Out of scope

Developer ID Installer certificates (`.pkg`), Developer ID provisioning profiles for apps whose
entitlements need one, and more than one team's certificate.
