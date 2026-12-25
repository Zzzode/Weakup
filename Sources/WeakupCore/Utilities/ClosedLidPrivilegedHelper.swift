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
/// codes. The helper is a fixed shell script embedded in the administrator
/// script; it never copies an executable from a user-writable app path.
public enum ClosedLidPrivilegedHelper {
    /// The installed helper script for one user. Each user gets a separate
    /// path so installing or updating another user's helper cannot change the
    /// UID and session file used by an existing authorization.
    static func helperPath(forUser userID: uid_t = getuid()) -> String {
        "/Library/PrivilegedHelperTools/com.weakup.closed-lid-helper-\(userID)"
    }

    /// Root-owned state shared by every installed helper. It holds the owner
    /// marker and per-UID session files. Neither directory nor file is writable
    /// by users, so privileged cleanup cannot follow a user-controlled parent
    /// symlink into an unrelated directory.
    static let stateDirectory = "/Library/PrivilegedHelperTools/.weakup-closed-lid-state"

    /// Root-owned marker that records a managed authorization for one UID even
    /// if the helper file or local install preference is later lost.
    static func managedRuleMarker(forUser userID: uid_t = getuid()) -> String {
        URL(fileURLWithPath: helperPath(forUser: userID))
            .deletingLastPathComponent()
            .appendingPathComponent(".weakup-closed-lid-managed-\(userID)", isDirectory: false)
            .path
    }

    /// The live app writes its current session token here while running.
    /// Registration must match this file, which makes generation ordering
    /// independent of the wall clock.
    static func instanceTokenPath(forUser userID: uid_t = getuid()) -> String {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return applicationSupport
            .appendingPathComponent("Weakup", isDirectory: true)
            .appendingPathComponent("instance-token-\(userID)", isDirectory: false)
            .path
    }

    /// A persistent lock path shared by every user. The helper must not unlink
    /// it: unlinking a held lock allows a waiter to lock a new inode while
    /// another process still holds the old one.
    static let lockPath = "/Library/PrivilegedHelperTools/.weakup-closed-lid.lock"

    /// Exit statuses that need distinct handling by the app.
    public enum ExitCode: Int32, Sendable {
        case invalidInvocation = 64
        case noPendingIntent = 66
        case sleepStateUnreadable = 67
        case restoreNotConfirmed = 68
        case journalCleanupFailed = 69
        case flagNotOwned = 70
        case enableNotConfirmed = 71
    }

    enum Operation: String, CaseIterable, Sendable {
        case begin
        case acquire
        case release
        case register
        case probe
    }

    /// The activity file for one user. `begin` writes `intent`; a successful
    /// `acquire` changes it to `active`; `release` removes it. The app only
    /// tests whether the file exists.
    static func recoveryJournal(forUser userID: uid_t = getuid()) -> URL {
        URL(fileURLWithPath: stateDirectory, isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(String(userID), isDirectory: false)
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
        pmsetPath: String = "/usr/bin/pmset",
        bootIdentityCommand: String = "/usr/sbin/sysctl -n kern.bootsessionuuid",
        liveTokenPath: String? = nil
    )
        -> String
    {
        let resolvedJournal = journalPath ?? recoveryJournal(forUser: userID).path
        let resolvedHelper = helperPath ?? Self.helperPath(forUser: userID)
        let expectedUID = shellLiteral(String(userID))
        let journal = shellLiteral(resolvedJournal)
        let sessionsDirectory = shellLiteral(
            URL(fileURLWithPath: resolvedJournal).deletingLastPathComponent().path
        )
        let state = shellLiteral(
            URL(fileURLWithPath: resolvedJournal).deletingLastPathComponent()
                .deletingLastPathComponent().path
        )
        let lockFile = shellLiteral(lockPath)
        let helper = shellLiteral(resolvedHelper)
        let pmset = shellLiteral(pmsetPath)
        let liveToken = shellLiteral(liveTokenPath ?? instanceTokenPath(forUser: userID))
        return #"""
        #!/bin/sh
        set -eu
        umask 077

        EXPECTED_UID=\#(expectedUID)
        JOURNAL_PATH=\#(journal)
        SESSIONS_DIR=\#(sessionsDirectory)
        STATE_DIR=\#(state)
        OWNER_PATH="$STATE_DIR/owner"
        BOOT_FILE="$STATE_DIR/boot"
        CURRENT_TOKEN_FILE="$STATE_DIR/current-token-$EXPECTED_UID"
        RETIRED_DIR="$STATE_DIR/retired-$EXPECTED_UID"
        LIVE_TOKEN_FILE=\#(liveToken)
        LOCK_PATH=\#(lockFile)
        HELPER_PATH=\#(helper)
        PMSET_PATH=\#(pmset)

        if [ "$#" -ne 2 ]; then exit 64; fi
        MODE="$1"
        USER_ARG="$2"
        LOCKED_CHILD=0
        case "$MODE" in
            acquire|begin|release|register|probe) ;;
            locked:acquire) MODE=acquire; LOCKED_CHILD=1 ;;
            locked:begin) MODE=begin; LOCKED_CHILD=1 ;;
            locked:release) MODE=release; LOCKED_CHILD=1 ;;
            locked:register) MODE=register; LOCKED_CHILD=1 ;;
            *) exit 64 ;;
        esac
        if [ "$USER_ARG" != "$EXPECTED_UID" ]; then exit 64; fi
        if [ "$MODE" = "probe" ]; then exit 0; fi

        if [ "$LOCKED_CHILD" -eq 1 ]; then
            SESSION_TOKEN="${WEAKUP_SESSION_TOKEN-}"
            unset WEAKUP_SESSION_TOKEN
        else
            SESSION_TOKEN=''
            if ! IFS= read -r -t 5 -n 64 SESSION_TOKEN; then exit 64; fi
            case "$SESSION_TOKEN" in
                ''|*[!A-Za-z0-9-]*) exit 64 ;;
            esac
            if [ "${#SESSION_TOKEN}" -lt 16 ]; then exit 64; fi
            if [ ! -x /usr/bin/perl ]; then exit 69; fi
            WEAKUP_SESSION_TOKEN="$SESSION_TOKEN"
            export WEAKUP_SESSION_TOKEN
            exec /usr/bin/perl -MFcntl=O_RDWR,O_CREAT,O_NOFOLLOW,F_SETFD,:flock -e '
                use strict;
                use warnings;
                my ($lock, $helper, $mode, $uid) = @ARGV;
                sysopen(my $fh, $lock, O_RDWR|O_CREAT|O_NOFOLLOW, 0600) or exit 69;
                fcntl($fh, F_SETFD, 0) or exit 69;
                my $attempts = 0;
                until (flock($fh, LOCK_EX | LOCK_NB)) {
                    exit 69 if ++$attempts >= 600;
                    select(undef, undef, undef, 0.05);
                }
                exec("/bin/sh", $helper, "locked:$mode", $uid) or exit 69;
            ' "$LOCK_PATH" "$HELPER_PATH" "$MODE" "$USER_ARG"
        fi
        case "$SESSION_TOKEN" in
            ''|*[!A-Za-z0-9-]*) exit 64 ;;
        esac
        if [ "${#SESSION_TOKEN}" -lt 16 ] || [ "${#SESSION_TOKEN}" -gt 64 ]; then exit 64; fi

        if [ -L "$STATE_DIR" ] || [ -L "$SESSIONS_DIR" ] || [ -L "$OWNER_PATH" ] \
            || [ -L "$CURRENT_TOKEN_FILE" ] || [ -L "$RETIRED_DIR" ]; then exit 69; fi

        ensure_state_dirs() {
            if [ -e "$STATE_DIR" ] && [ ! -d "$STATE_DIR" ]; then exit 69; fi
            if [ ! -d "$STATE_DIR" ]; then
                /bin/mkdir -m 0755 "$STATE_DIR" || exit 69
                /bin/chmod 0755 "$STATE_DIR" || exit 69
            fi
            if [ -e "$SESSIONS_DIR" ] && [ ! -d "$SESSIONS_DIR" ]; then exit 69; fi
            if [ ! -d "$SESSIONS_DIR" ]; then
                /bin/mkdir -m 0755 "$SESSIONS_DIR" || exit 69
                /bin/chmod 0755 "$SESSIONS_DIR" || exit 69
            fi
            if [ -e "$OWNER_PATH" ] && [ ! -f "$OWNER_PATH" ]; then exit 69; fi
            if [ -e "$RETIRED_DIR" ] && [ ! -d "$RETIRED_DIR" ]; then exit 69; fi
            if [ ! -d "$RETIRED_DIR" ]; then
                /bin/mkdir -m 0755 "$RETIRED_DIR" || exit 69
                /bin/chmod 0755 "$RETIRED_DIR" || exit 69
            fi
            if [ -e "$CURRENT_TOKEN_FILE" ] && [ ! -f "$CURRENT_TOKEN_FILE" ]; then exit 69; fi
        }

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

        ensure_state_dirs
        if [ -L "$BOOT_FILE" ] || { [ -e "$BOOT_FILE" ] && [ ! -f "$BOOT_FILE" ]; }; then exit 69; fi
        if ! BOOT_ID=$(\#(bootIdentityCommand)); then exit 69; fi
        OLD_BOOT=''
        if [ -f "$BOOT_FILE" ]; then
            if ! OLD_BOOT=$(/usr/bin/head -n 1 "$BOOT_FILE"); then exit 69; fi
        fi
        if [ "$OLD_BOOT" != "$BOOT_ID" ]; then
            # pmset disablesleep can persist across a reboot. If Weakup owned
            # the flag before the reboot, restore it under the lock before
            # discarding the owner/session evidence. Never discard ownership
            # on an unreadable or unconfirmed state.
            if [ -f "$OWNER_PATH" ]; then
                if ! STATE=$(read_state); then exit 67; fi
                if [ "$STATE" = "enabled" ]; then
                    if "$PMSET_PATH" -a disablesleep 0; then
                        :
                    else
                        CODE=$?
                        exit "$CODE"
                    fi
                    if ! STATE=$(read_state); then exit 67; fi
                    if [ "$STATE" != "disabled" ]; then exit 68; fi
                fi
            fi
            for FILE in "$SESSIONS_DIR"/*; do
                if [ -f "$FILE" ]; then /bin/rm -f "$FILE" || exit 69; fi
            done
            for FILE in "$RETIRED_DIR"/*; do
                if [ -f "$FILE" ]; then /bin/rm -f "$FILE" || exit 69; fi
            done
            /bin/rm -f "$OWNER_PATH" || exit 69
            /usr/bin/printf '%s\n' "$BOOT_ID" > "$BOOT_FILE" || exit 69
        fi

        if [ "$MODE" = "register" ]; then
            if [ ! -x /usr/bin/perl ]; then exit 69; fi
            LIVE_TOKEN=$(/usr/bin/perl -MFcntl=O_RDONLY,O_NONBLOCK,O_NOFOLLOW -e '
                use strict;
                use warnings;
                sysopen(my $fh, $ARGV[0], O_RDONLY|O_NONBLOCK|O_NOFOLLOW) or exit 66;
                my @st = stat($fh);
                exit 66 unless @st && -f $fh;
                my $buf = "";
                my $n = sysread($fh, $buf, 65);
                exit 66 unless defined $n;
                $buf =~ s/\n.*//s;
                print $buf;
            ' "$LIVE_TOKEN_FILE") || exit 66
            case "$LIVE_TOKEN" in
                ''|*[!A-Za-z0-9-]*) exit 66 ;;
            esac
            if [ "${#LIVE_TOKEN}" -lt 16 ] || [ "${#LIVE_TOKEN}" -gt 64 ]; then exit 66; fi
            if [ "$LIVE_TOKEN" != "$SESSION_TOKEN" ]; then exit 66; fi
            if [ -f "$RETIRED_DIR/$SESSION_TOKEN" ]; then exit 66; fi
            CURRENT=''
            if [ -f "$CURRENT_TOKEN_FILE" ]; then
                if ! CURRENT=$(/usr/bin/head -n 1 "$CURRENT_TOKEN_FILE"); then CURRENT=''; fi
                case "$CURRENT" in
                    ''|*[!A-Za-z0-9-]*) CURRENT='' ;;
                esac
                if [ "${#CURRENT}" -lt 16 ]; then CURRENT=''; fi
            fi
            if [ -n "$CURRENT" ] && [ "$CURRENT" != "$SESSION_TOKEN" ]; then
                /usr/bin/printf 'retired\n' > "$RETIRED_DIR/$CURRENT" || exit 69
            fi
            if [ -f "$JOURNAL_PATH" ]; then
                if ! FILE_TOKEN=$(/usr/bin/sed -n '2p' "$JOURNAL_PATH"); then exit 69; fi
                if [ -n "$FILE_TOKEN" ] && [ "$FILE_TOKEN" != "$SESSION_TOKEN" ]; then
                    case "$FILE_TOKEN" in
                        *[!A-Za-z0-9-]*) exit 69 ;;
                    esac
                    if [ "${#FILE_TOKEN}" -lt 16 ]; then exit 69; fi
                    /usr/bin/printf 'retired\n' > "$RETIRED_DIR/$FILE_TOKEN" || exit 69
                fi
            fi
            TOKEN_TEMP=$(/usr/bin/mktemp "$STATE_DIR/.token.XXXXXX") || exit 69
            if ! /usr/bin/printf '%s\n' "$SESSION_TOKEN" > "$TOKEN_TEMP"; then
                /bin/rm -f "$TOKEN_TEMP"
                exit 69
            fi
            /bin/chmod 0600 "$TOKEN_TEMP" || { /bin/rm -f "$TOKEN_TEMP"; exit 69; }
            if ! /bin/mv -f "$TOKEN_TEMP" "$CURRENT_TOKEN_FILE"; then
                /bin/rm -f "$TOKEN_TEMP"
                exit 69
            fi
            exit 0
        fi

        require_current_token() {
            if [ ! -f "$CURRENT_TOKEN_FILE" ]; then return 66; fi
            if ! CURRENT=$(/usr/bin/head -n 1 "$CURRENT_TOKEN_FILE"); then return 69; fi
            if [ "$CURRENT" != "$SESSION_TOKEN" ]; then return 66; fi
            return 0
        }

        other_active_session() {
            OTHER_ACTIVE=0
            for FILE in "$SESSIONS_DIR"/*; do
                [ -e "$FILE" ] || continue
                if [ "$FILE" = "$JOURNAL_PATH" ]; then continue; fi
                if [ -L "$FILE" ] || [ ! -f "$FILE" ]; then return 69; fi
                if ! STATUS=$(/usr/bin/head -n 1 "$FILE"); then return 69; fi
                if [ "$STATUS" = "active" ]; then OTHER_ACTIVE=1; return 0; fi
            done
            return 0
        }

        write_record_atomically() {
            VALUE="$1"
            TEMP=$(/usr/bin/mktemp "$SESSIONS_DIR/.session.XXXXXX") || return 69
            if ! /usr/bin/printf '%s\n%s\n' "$VALUE" "$SESSION_TOKEN" > "$TEMP"; then
                /bin/rm -f "$TEMP"
                return 69
            fi
            /bin/chmod 0644 "$TEMP" || { /bin/rm -f "$TEMP"; return 69; }
            if ! /bin/mv -f "$TEMP" "$JOURNAL_PATH"; then
                /bin/rm -f "$TEMP"
                return 69
            fi
            return 0
        }

        write_active_atomically() {
            write_record_atomically active
        }

        if [ "$MODE" = "begin" ]; then
            require_current_token
            if [ -e "$JOURNAL_PATH" ] && [ ! -f "$JOURNAL_PATH" ]; then exit 69; fi
            STATUS=''
            if [ -f "$JOURNAL_PATH" ]; then
                if ! STATUS=$(/usr/bin/head -n 1 "$JOURNAL_PATH"); then exit 69; fi
                if ! FILE_TOKEN=$(/usr/bin/sed -n '2p' "$JOURNAL_PATH"); then exit 69; fi
                if [ "$FILE_TOKEN" != "$SESSION_TOKEN" ]; then exit 66; fi
                if [ "$STATUS" = "active" ]; then exit 0; fi
            fi
            write_record_atomically intent || exit 69
            exit 0
        fi

        rollback_acquire() {
            /bin/rm -f "$JOURNAL_PATH" || return 69
            other_active_session || return 69
            if [ "$OTHER_ACTIVE" -eq 0 ]; then /bin/rm -f "$OWNER_PATH" || return 69; fi
            return 0
        }

        if [ "$MODE" = "acquire" ]; then
            require_current_token
            if [ -L "$JOURNAL_PATH" ] || [ ! -f "$JOURNAL_PATH" ]; then exit 66; fi
            if ! FILE_TOKEN=$(/usr/bin/sed -n '2p' "$JOURNAL_PATH"); then exit 69; fi
            if [ "$FILE_TOKEN" != "$SESSION_TOKEN" ]; then exit 66; fi
            if ! STATE=$(read_state); then exit 67; fi
            if [ "$STATE" = "enabled" ]; then
                if [ -f "$OWNER_PATH" ]; then
                    write_active_atomically || exit 69
                    exit 0
                fi
                /bin/rm -f "$JOURNAL_PATH"
                exit 70
            fi
            write_active_atomically || exit 69
            : > "$OWNER_PATH" || { rollback_acquire || exit 69; exit 69; }
            if "$PMSET_PATH" -a disablesleep 1; then
                :
            else
                CODE=$?
                if STATE=$(read_state) && [ "$STATE" = "disabled" ]; then
                    rollback_acquire || exit 69
                fi
                exit "$CODE"
            fi
            if ! STATE=$(read_state); then exit 67; fi
            if [ "$STATE" != "enabled" ]; then
                if [ "$STATE" = "disabled" ]; then rollback_acquire || exit 69; fi
                exit 71
            fi
            exit 0
        fi

        if [ ! -e "$JOURNAL_PATH" ]; then exit 0; fi
        if [ ! -f "$JOURNAL_PATH" ]; then exit 69; fi
        RELEASE_ALLOWED=0
        if [ -f "$CURRENT_TOKEN_FILE" ]; then
            if ! CURRENT=$(/usr/bin/head -n 1 "$CURRENT_TOKEN_FILE"); then exit 69; fi
            if [ "$CURRENT" = "$SESSION_TOKEN" ]; then RELEASE_ALLOWED=1; fi
        fi
        if [ "$RELEASE_ALLOWED" -eq 0 ] && [ -f "$RETIRED_DIR/$SESSION_TOKEN" ]; then
            RELEASE_ALLOWED=1
        fi
        if [ "$RELEASE_ALLOWED" -eq 0 ]; then exit 0; fi
        if ! STATUS=$(/usr/bin/head -n 1 "$JOURNAL_PATH"); then exit 69; fi
        if ! FILE_TOKEN=$(/usr/bin/sed -n '2p' "$JOURNAL_PATH"); then exit 69; fi
        if [ "$FILE_TOKEN" != "$SESSION_TOKEN" ]; then exit 0; fi
        if [ "$STATUS" != "active" ]; then
            /bin/rm -f "$JOURNAL_PATH" || exit 69
            exit 0
        fi
        if ! other_active_session; then exit 69; fi
        if [ "$OTHER_ACTIVE" -eq 1 ]; then
            /bin/rm -f "$JOURNAL_PATH" || exit 69
            exit 0
        fi
        if [ -f "$OWNER_PATH" ]; then
            if ! STATE=$(read_state); then exit 67; fi
            if [ "$STATE" = "enabled" ]; then
                if "$PMSET_PATH" -a disablesleep 0; then
                    :
                else
                    CODE=$?
                    exit "$CODE"
                fi
                if ! STATE=$(read_state); then exit 67; fi
                if [ "$STATE" != "disabled" ]; then exit 68; fi
            fi
            /bin/rm -f "$OWNER_PATH" || exit 69
        fi
        /bin/rm -f "$JOURNAL_PATH" || exit 69
        exit 0
        """#
    }

    nonisolated private static func shellLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
