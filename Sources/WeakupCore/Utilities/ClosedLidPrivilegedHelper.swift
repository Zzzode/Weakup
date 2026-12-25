import Darwin
import Foundation

/// The live `pmset` sleep setting. `pmset` omits the flag when it has its
/// default value, so a missing flag is handled separately from unreadable
/// output.
public enum SleepDisabledState: Equatable, Sendable {
    case enabled
    case disabled
    case unknown
}

/// Builds the installed, root-owned closed-lid helper and defines its result
/// codes. The helper itself is a fixed shell script embedded in the admin
/// installation script; it never copies an executable from a user-writable app
/// path.
public enum ClosedLidPrivilegedHelper {
    /// The installed helper script for one user. Each user gets a separate
    /// path so installing or updating another user's helper cannot change the
    /// UID and journal compiled into an existing authorization.
    static func helperPath(forUser userID: uid_t = getuid()) -> String {
        "/Library/PrivilegedHelperTools/com.weakup.closed-lid-helper-\(userID)"
    }

    /// Root-owned per-user state directory beneath the protected helper
    /// directory. Neither the directory nor its journal is writable by the
    /// invoking user, so root cleanup cannot follow a user-controlled parent
    /// symlink into an unrelated directory.
    static func stateDirectory(forUser userID: uid_t = getuid()) -> String {
        "/Library/PrivilegedHelperTools/.weakup-closed-lid-state-\(userID)"
    }

    /// A persistent lock path shared by every user of the helper. The helper
    /// must not unlink it: unlinking a held lock allows a waiter to lock a new
    /// inode while another process still holds the old one.
    static let lockPath = "/Library/PrivilegedHelperTools/.weakup-closed-lid.lock"

    /// Exit statuses that need distinct handling by the app.
    public enum ExitCode: Int32, Sendable {
        case invalidInvocation = 64
        case noPendingIntent = 66
        case sleepStateUnreadable = 67
        case restoreNotConfirmed = 68
        case journalCleanupFailed = 69
    }

    enum Operation: String, CaseIterable, Sendable {
        case begin
        case apply
        case restore
    }

    /// The journal location must agree with `ClosedLidSleepManager`'s default
    /// path. The UID is fixed by the per-user sudoers rule, not user input.
    static func recoveryJournal(forUser userID: uid_t = getuid()) -> URL {
        URL(fileURLWithPath: stateDirectory(forUser: userID), isDirectory: true)
            .appendingPathComponent("recovery", isDirectory: false)
    }

    /// The content the administrator installs at the per-user helper path.
    ///
    /// Paths are fixed at installation time. The command paths other than
    /// `pmsetPath` are internal test seams; production uses the system paths.
    nonisolated static func scriptSource(
        userID: uid_t,
        journalPath: String? = nil,
        lockPath: String = lockPath,
        helperPath: String? = nil,
        pmsetPath: String = "/usr/bin/pmset"
    )
        -> String
    {
        let resolvedJournal = journalPath ?? recoveryJournal(forUser: userID).path
        let resolvedHelper = helperPath ?? Self.helperPath(forUser: userID)
        let expectedUID = shellLiteral(String(userID))
        let journal = shellLiteral(resolvedJournal)
        let stateDirectory = shellLiteral(
            URL(fileURLWithPath: resolvedJournal).deletingLastPathComponent().path
        )
        let lockFile = shellLiteral(lockPath)
        let helper = shellLiteral(resolvedHelper)
        let pmset = shellLiteral(pmsetPath)
        return #"""
        #!/bin/sh
        set -eu
        umask 077

        EXPECTED_UID=\#(expectedUID)
        JOURNAL_PATH=\#(journal)
        STATE_DIR=\#(stateDirectory)
        LOCK_PATH=\#(lockFile)
        HELPER_PATH=\#(helper)
        PMSET_PATH=\#(pmset)
        LOCKED=0

        if [ "$#" -ne 2 ]; then exit 64; fi
        MODE="$1"
        USER_ARG="$2"
        case "$MODE" in
            apply|begin|restore) ;;
            locked:begin) MODE=begin; LOCKED=1 ;;
            locked:apply) MODE=apply; LOCKED=1 ;;
            locked:restore) MODE=restore; LOCKED=1 ;;
            *) exit 64 ;;
        esac
        if [ "$USER_ARG" != "$EXPECTED_UID" ]; then exit 64; fi

        if [ "$LOCKED" -eq 0 ]; then
            exec /usr/bin/lockf -k "$LOCK_PATH" /bin/sh "$HELPER_PATH" "locked:$MODE" "$USER_ARG"
        fi
        if [ -L "$STATE_DIR" ]; then exit 69; fi
        if [ "$MODE" = "begin" ]; then
            if [ -e "$STATE_DIR" ] && [ ! -d "$STATE_DIR" ]; then exit 69; fi
            if [ ! -d "$STATE_DIR" ]; then
                /bin/mkdir -m 0755 "$STATE_DIR" || exit 69
                /bin/chmod 0755 "$STATE_DIR" || exit 69
            fi
            if [ -L "$JOURNAL_PATH" ]; then exit 69; fi
            if [ -e "$JOURNAL_PATH" ] && [ ! -f "$JOURNAL_PATH" ]; then exit 69; fi
            : > "$JOURNAL_PATH" || exit 69
            exit 0
        fi

        read_state() {
            if ! OUTPUT=$("$PMSET_PATH" -g); then
                return 67
            fi
            STATE=$(/usr/bin/printf '%s\n' "$OUTPUT" | /usr/bin/awk '
            BEGIN { state = "unknown"; seen = 0; invalid = 0; header = 0; live = 0 }
            {
                line = $0
                sub(/^[ \t]+/, "", line)
                sub(/[ \t\r]+$/, "", line)
                n = split(line, fields, /[ \t]+/)
                if (fields[1] == "SleepDisabled") {
                    if (n != 2 || seen) { invalid = 1; next }
                    seen = 1
                    if (fields[2] == "1") state = "enabled"
                    else if (fields[2] == "0") state = "disabled"
                    else invalid = 1
                } else if (line == "Currently in use:") {
                    header = NR
                } else if (header > 0 && n >= 2 && fields[1] == "sleep" && fields[2] ~ /^[0-9]+$/) {
                    live = 1
                }
            }
            END {
                if (invalid) print "unknown"
                else if (seen) print state
                else if (header > 0 && live) print "disabled"
                else print "unknown"
            }
            ')
            case "$STATE" in
                enabled|disabled) /usr/bin/printf '%s\n' "$STATE" ;;
                *) return 67 ;;
            esac
        }

        if [ "$MODE" = "apply" ]; then
            if [ -L "$JOURNAL_PATH" ] || [ ! -f "$JOURNAL_PATH" ]; then exit 66; fi
            exec "$PMSET_PATH" -a disablesleep 1
        fi

        if ! STATE=$(read_state); then exit 67; fi
        if [ "$STATE" = "enabled" ]; then
            if [ -L "$JOURNAL_PATH" ] || [ ! -f "$JOURNAL_PATH" ]; then exit 66; fi
            "$PMSET_PATH" -a disablesleep 0 || exit $?
            if ! STATE=$(read_state); then exit 67; fi
            if [ "$STATE" != "disabled" ]; then exit 68; fi
        fi
        if [ -L "$JOURNAL_PATH" ]; then exit 69; fi
        if [ -f "$JOURNAL_PATH" ]; then
            /bin/rm -f -- "$JOURNAL_PATH" || exit 69
        fi
        exit 0
        """#
    }

    nonisolated private static func shellLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
