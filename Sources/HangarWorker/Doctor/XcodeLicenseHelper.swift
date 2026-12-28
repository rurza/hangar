import Foundation

/// Accepts Apple's license of a new Xcode on this Mac without anyone at the keyboard: a LaunchDaemon
/// (`app.hangar.xcode-license`) the owner installs once with sudo, which is their consent to Apple's later licenses.
///
/// It never runs `xcodebuild`: `/Applications/Xcode.app` belongs to an ordinary user, and whatever that user can write
/// must not run as root. It only reads the license's number and type and the Xcode's version, checks them strictly, and
/// records them as `xcodebuild -license accept` does. The most a hostile user gains is a license recorded as accepted.
///
/// `xcodebuild -license check` (measured with 27.3) reads the file itself, not through cfprefsd, and passes when the
/// bundle's `licenseID` is the last one accepted as GM or as Beta, or when the version recorded for the bundle's own
/// type is newer than the bundle's. Accepting a GM license writes the GM and the PTR keys, a Beta one the Beta keys.
public enum XcodeLicenseHelper {
    public static let daemonLabel = "app.hangar.xcode-license"
    public static let scriptPath = "/Library/Application Support/Hangar/xcode-license.sh"
    public static let daemonPath = "/Library/LaunchDaemons/app.hangar.xcode-license.plist"

    /// Said wherever the helper is installed.
    public static let consent = """
        Installing it means you agree, now and in advance, to the Xcode and Apple SDKs license of every Xcode installed on \
        this Mac later: Hangar accepts each one in your name, without asking. The terms: https://www.apple.com/legal/sla/ \
        and Xcode › About Xcode.
        """

    /// Where the script looks and writes. Baked into the installed file: it takes no arguments and reads no environment.
    struct Paths: Sendable {
        var applications = "/Applications"
        /// What `xcode-select -s` writes, as root: an Xcode the worker finds outside `applications`.
        var selection = "/var/db/xcode_select_link"
        var preferences = "/Library/Preferences/com.apple.dt.Xcode.plist"
        /// Root's own directory, on the same volume as `preferences`.
        var support = "/Library/Application Support/Hangar"
        var logger = "/usr/bin/logger -t app.hangar.xcode-license"
    }

    static func script(_ paths: Paths = Paths()) -> String {
        #"""
        #!/bin/bash
        # Records the license of each Xcode on this Mac as accepted (app.hangar.xcode-license). Runs as root; written by
        # hangar-worker. Everything inside an Xcode is untrusted data: nothing there is run, and only values that look
        # exactly as they must are used.
        set -u
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
        umask 077
        applications=\#(GuestSSH.quote(paths.applications))
        selection=\#(GuestSSH.quote(paths.selection))
        preferences=\#(GuestSSH.quote(paths.preferences))
        work=$(/usr/bin/mktemp -d \#(GuestSSH.quote(paths.support))/xcode-license.XXXXXX) || exit 1
        trap '/bin/rm -rf "$work"' EXIT

        say() { \#(paths.logger) "$1"; }

        # A string in a property list; nothing when it is missing or of another type.
        value() { local v; v=$(/usr/bin/plutil -extract "$2" raw -expect string -o - "$1" 2>/dev/null) && printf %s "$v"; }

        # A regular file of an ordinary size, copied where only root can change it.
        copy() {
            local size
            [ -f "$1" ] && [ ! -L "$1" ] || return 1
            /usr/bin/head -c 262145 < "$1" > "$2" 2>/dev/null || return 1
            size=$(/usr/bin/stat -f %z "$2") && [ "$size" -gt 0 ] && [ "$size" -le 262144 ]
        }

        # 1, 0 or -1: whether version $1 is newer than, the same as or older than $2.
        compare() {
            local IFS=. i x y
            local -a a b
            a=($1) b=($2)
            for i in 0 1 2 3; do
                x=$((10#${a[i]:-0})) y=$((10#${b[i]:-0}))
                [ "$x" -gt "$y" ] && { echo 1; return; }
                [ "$x" -lt "$y" ] && { echo -1; return; }
            done
            echo 0
        }

        id_format='^EA[0-9]{1,8}$'
        version_format='^[0-9]{1,3}([.][0-9]{1,3}){0,3}$'

        accept() {
            local app=$1 part id type version keys key known_id known_version owner=0:0 mode=644
            case $app in *[!A-Za-z0-9/._+\ -]*) return ;; esac
            for part in '' /Contents /Contents/Resources; do
                [ -d "$app$part" ] && [ ! -L "$app$part" ] || return
            done
            copy "$app/Contents/Resources/LicenseInfo.plist" "$work/license" || return
            copy "$app/Contents/Info.plist" "$work/info" || return
            id=$(value "$work/license" licenseID)
            type=$(value "$work/license" licenseType)
            version=$(value "$work/info" CFBundleShortVersionString)
            [[ $id =~ $id_format && $version =~ $version_format ]] || return
            case $type in
                GM) keys='GM PTR' ;;
                Beta) keys=Beta ;;
                *) return ;;
            esac

            if [ -e "$preferences" ] || [ -L "$preferences" ]; then
                if ! copy "$preferences" "$work/new" || ! /usr/bin/plutil -lint -s "$work/new" >/dev/null 2>&1; then
                    say "$preferences is unreadable: the license of Xcode $version is not recorded"
                    return
                fi
                owner=$(/usr/bin/stat -f %u:%g "$preferences") && mode=$(/usr/bin/stat -f %Lp "$preferences") || return
            else
                /usr/bin/plutil -create xml1 "$work/new" >/dev/null || return
            fi
            for key in GM Beta; do
                [ "$(value "$work/new" "IDELast${key}LicenseAgreedTo")" != "$id" ] || return
            done
            for key in $keys; do
                known_version=$(value "$work/new" "IDEXcodeVersionForAgreedTo${key}License")
                known_id=$(value "$work/new" "IDELast${key}LicenseAgreedTo")
                [ -z "$known_version" ] || break
            done
            if [[ $known_version =~ $version_format ]]; then
                case $(compare "$known_version" "$version") in
                    1) return ;;
                    # Two Xcodes of one version with different licenses would otherwise take turns for ever.
                    0) [[ $known_id =~ $id_format ]] && [ $((10#${known_id#EA})) -gt $((10#${id#EA})) ] && return ;;
                esac
            fi

            for key in $keys; do
                /usr/bin/plutil -replace "IDELast${key}LicenseAgreedTo" -string "$id" "$work/new" >/dev/null &&
                    /usr/bin/plutil -replace "IDEXcodeVersionForAgreedTo${key}License" -string "$version" "$work/new" >/dev/null || return
            done
            if /usr/sbin/chown "$owner" "$work/new" && /bin/chmod "$mode" "$work/new" && /bin/mv -f "$work/new" "$preferences"; then
                say "accepted the $type license $id of Xcode $version at $app"
            else
                say "could not write $preferences: the license of Xcode $version is not recorded"
            fi
        }

        for app in "$applications"/Xcode*.app; do accept "$app"; done
        selected=$(/usr/bin/readlink "$selection")
        case $selected in
            "$applications"/Xcode*) ;;
            /*.app/Contents/Developer) accept "${selected%/Contents/Developer}" ;;
        esac
        exit 0

        """#
    }

    /// At load, when an Xcode is put in place, and every three minutes in case that went unnoticed.
    static var daemonPlist: String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(daemonLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>/bin/bash</string>
                <string>\(scriptPath)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>WatchPaths</key>
            <array>
                <string>/Applications</string>
                <string>/Applications/Xcode.app/Contents</string>
            </array>
            <key>StartInterval</key>
            <integer>180</integer>
            <key>ProcessType</key>
            <string>Background</string>
        </dict>
        </plist>

        """
    }

    // MARK: Installing

    /// The files and where they go, for the installer and `--dry-run`.
    public static var files: [(path: String, content: String, mode: String, staged: String)] {
        [(scriptPath, script(), "0755", "script"), (daemonPath, daemonPlist, "0644", "daemon")]
    }

    /// Root's commands. `staging` holds `files` and must be root's own: anyone who can write there becomes root.
    public static func installCommands(staging: String) -> [[String]] {
        files.map { ["/usr/bin/install", "-o", "root", "-g", "wheel", "-m", $0.mode, staging + "/" + $0.staged, $0.path] } + loadCommands
    }

    public static var loadCommands: [[String]] {
        [["/bin/launchctl", "bootout", "system/" + daemonLabel], ["/bin/launchctl", "bootstrap", "system", daemonPath]]
    }

    public static var uninstallCommands: [[String]] {
        [["/bin/launchctl", "bootout", "system/" + daemonLabel], ["/bin/rm", "-f", daemonPath, scriptPath]]
    }

    // MARK: The worker's check

    public enum State: String, Sendable {
        case installed, outdated, missing
    }

    /// Installed: both files are root's own and exactly what this worker would write.
    public static func state(
        scriptPath: String = scriptPath, daemonPath: String = daemonPath, ownerID: Int = 0
    ) -> State {
        let installed = [(scriptPath, script()), (daemonPath, daemonPlist)].map { path, content -> State in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return .missing }
            let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777
            let current = (attributes[.type] as? FileAttributeType) == .typeRegular
                && (attributes[.ownerAccountID] as? NSNumber)?.intValue == ownerID && mode & 0o022 == 0
                && FileManager.default.contents(atPath: path) == Data(content.utf8)
            return current ? .installed : .outdated
        }
        if installed.allSatisfy({ $0 == .installed }) { return .installed }
        return installed.allSatisfy { $0 == .missing } ? .missing : .outdated
    }
}
