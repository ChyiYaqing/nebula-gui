import Foundation
import CryptoKit

/// A reviewable fixed-purpose installer. Building a plan never executes it.
public struct AuthorizationPlan: Sendable {
    public static let helperPath = "/Library/PrivilegedHelperTools/net.nebula.gui/nebula-gui-helper"
    public static let plistPath = "/Library/LaunchDaemons/net.nebula.gui.helper.plist"
    public let script: String
    public static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private static let preflight = #"""
    set -eu
    umask 022
    ensure_directory() {
      if [ -L "$1" ]; then exit 70; fi
      if [ ! -e "$1" ]; then /bin/mkdir "$1"; fi
      [ -d "$1" ] || exit 70
      [ "$(/usr/bin/stat -f %u "$1")" = 0 ] || exit 70
      mode=$(/usr/bin/stat -f %Lp "$1")
      [ $((0$mode & 022)) -eq 0 ] || exit 70
    }
    ensure_directory /Library
    ensure_directory /Library/PrivilegedHelperTools
    ensure_directory /Library/LaunchDaemons
    ensure_directory /Library/PrivilegedHelperTools/net.nebula.gui
    # macOS 13 launchctl cannot wait during bootout (usage error 64). Boot out, then wait,
    # bounded beyond the plist's 15 s ExitTimeOut, until launchd forgets the
    # service and its old process has exited, so the control socket is released.
    stop_helper() {
      old_pid=$(/bin/launchctl print system/net.nebula.gui.helper 2>/dev/null | /usr/bin/awk '$1 == "pid" && $2 == "=" {print $3; exit}')
      /bin/launchctl bootout system/net.nebula.gui.helper >/dev/null 2>&1 || true
      tries=0
      while /bin/launchctl print system/net.nebula.gui.helper >/dev/null 2>&1 || { [ -n "$old_pid" ] && /bin/kill -0 "$old_pid" 2>/dev/null; }; do
        tries=$((tries + 1))
        [ "$tries" -le 100 ] || return 1
        /bin/sleep 0.2
      done
    }
    # The lock names its holder, so one left behind by a killed transaction or a power
    # loss (#118) is recognised: the system has restarted since, or the holder is gone.
    lock=/Library/PrivilegedHelperTools/net.nebula.gui/.install.lock
    legacy_lock=/Library/PrivilegedHelperTools/net.nebula.gui/.install-lock
    # Not kern.boottime: a clock correction moves it and would make a live lock look stale.
    boot=$(/usr/sbin/sysctl -n kern.bootsessionuuid)
    [ -n "$boot" ] || exit 79
    lock_is_stale() {
      [ -f "$lock" ] && [ ! -L "$lock" ] || return 1
      holder=''; started=''
      read -r holder started < "$lock" || true
      case "$holder" in ''|*[!0-9]*) return 1 ;; esac
      [ "$started" = "$boot" ] || return 0
      ! /bin/kill -0 "$holder" 2>/dev/null
    }
    acquire_lock() {
      # Releases before #118 locked with a directory and no holder; one that has
      # sat for ten minutes was left behind.
      if [ -d "$legacy_lock" ] && [ ! -L "$legacy_lock" ]; then
        [ -n "$(/usr/bin/find "$legacy_lock" -maxdepth 0 -mmin +10)" ] || return 1
        /bin/rmdir "$legacy_lock" || return 1
      fi
      claim=$(/usr/bin/mktemp /Library/PrivilegedHelperTools/net.nebula.gui/.claim.XXXXXX)
      echo "$$ $boot" > "$claim"
      # A hard link either creates the lock complete with its holder or fails.
      if ! /bin/ln "$claim" "$lock" 2>/dev/null; then
        if ! lock_is_stale || ! /bin/rm -f "$lock" || ! /bin/ln "$claim" "$lock" 2>/dev/null; then
          /bin/rm -f "$claim"
          return 1
        fi
      fi
      /bin/rm -f "$claim"
    }
    """#
    public static func install(bundle: URL, uid: UInt32, upgrading: Bool = false) throws -> AuthorizationPlan {
        guard uid > 0 else { throw BackendProblem(code: "invalid_user", message: "请用普通用户打开应用。") }
        let helper = bundle.appendingPathComponent("Contents/Helpers/nebula-gui-helper")
        let digest: String
        do {
            let values = try helper.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadInvalidFileName) }
            digest = SHA256.hash(data: try Data(contentsOf: helper)).map { String(format: "%02x", $0) }.joined()
        } catch { throw BackendProblem(code: "helper_missing", message: "应用缺少完整的网络组件，请重新构建。") }
        // No user-selected executable, shell command, config path or network key crosses this boundary.
        let prepare: String
        if upgrading {
            prepare = """
            for target in \(shellQuote(helperPath)) \(shellQuote(plistPath)); do
              [ -f "$target" ] && [ ! -L "$target" ] || exit 78
              [ "$(/usr/bin/stat -f %u "$target")" = 0 ] || exit 70
              mode=$(/usr/bin/stat -f %Lp "$target")
              [ $((0$mode & 022)) -eq 0 ] || exit 70
            done
            /usr/bin/sudo -u '#\(uid)' \(shellQuote(helperPath)) -health
            old_helper=$(/usr/bin/mktemp /Library/PrivilegedHelperTools/net.nebula.gui/.backup.XXXXXX)
            old_plist=$(/usr/bin/mktemp /Library/LaunchDaemons/.nebula-gui-backup.XXXXXX)
            /bin/cp -p \(shellQuote(helperPath)) "$old_helper"
            /bin/cp -p \(shellQuote(plistPath)) "$old_plist"
            """
        } else {
            prepare = """
            if /bin/launchctl print system/net.nebula.gui.helper >/dev/null 2>&1; then exit 78; fi
            [ ! -e \(shellQuote(helperPath)) ] && [ ! -L \(shellQuote(helperPath)) ] || exit 78
            [ ! -e \(shellQuote(plistPath)) ] && [ ! -L \(shellQuote(plistPath)) ] || exit 78
            """
        }
        let script = preflight + "\n" + """
        if /bin/launchctl print system/com.slack.nebula >/dev/null 2>&1; then
          echo 'The previous Nebula service is still loaded.' >&2
          exit 73
        fi
        acquire_lock || exit 79
        stage=''
        plist_stage=''
        old_helper=''
        old_plist=''
        preserve_backups=0
        committed=0
        published=0
        cleanup() {
          [ -z "$stage" ] || /bin/rm -f "$stage"
          [ -z "$plist_stage" ] || /bin/rm -f "$plist_stage"
          if [ "$committed" -eq 0 ] && [ "$published" -eq 1 ]; then
            stop_helper || true
            if [ -n "$old_helper" ] && [ -n "$old_plist" ]; then
              if /bin/mv "$old_helper" \(shellQuote(helperPath)) && /bin/mv "$old_plist" \(shellQuote(plistPath)); then
                /bin/launchctl bootstrap system \(shellQuote(plistPath)) || echo 'Previous component could not restart.' >&2
              else
                preserve_backups=1
                echo 'Previous component could not be restored; protected backups retained.' >&2
              fi
            else
              /bin/rm -f \(shellQuote(helperPath)) \(shellQuote(plistPath))
            fi
          fi
          if [ "$preserve_backups" -eq 0 ]; then
            [ -z "$old_helper" ] || /bin/rm -f "$old_helper"
            [ -z "$old_plist" ] || /bin/rm -f "$old_plist"
          fi
          /bin/rm -f "$lock"
        }
        trap cleanup EXIT
        \(prepare)
        stage=$(/usr/bin/mktemp /Library/PrivilegedHelperTools/net.nebula.gui/.install.XXXXXX)
        plist_stage=$(/usr/bin/mktemp /Library/LaunchDaemons/.nebula-gui.XXXXXX)
        /bin/cp \(shellQuote(helper.path)) "$stage"
        actual=$(/usr/bin/shasum -a 256 "$stage" | /usr/bin/awk '{print $1}')
        [ "$actual" = \(shellQuote(digest)) ] || exit 74
        /usr/bin/codesign --verify --strict "$stage"
        /usr/sbin/chown root:wheel "$stage"
        /bin/chmod 755 "$stage"
        /bin/cat > "$plist_stage" <<'NEBULA_GUI_PLIST'
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>Label</key><string>net.nebula.gui.helper</string>
          <key>ProgramArguments</key><array>
            <string>\(helperPath)</string><string>-uid</string><string>\(uid)</string>
          </array>
          <key>RunAtLoad</key><true/>
          <key>KeepAlive</key><true/>
          <key>ExitTimeOut</key><integer>15</integer>
          <key>Umask</key><integer>18</integer>
        </dict></plist>
        NEBULA_GUI_PLIST
        /usr/sbin/chown root:wheel "$plist_stage"
        /bin/chmod 644 "$plist_stage"
        \(upgrading ? "published=1\nstop_helper || exit 75" : "")
        /bin/mv "$stage" \(shellQuote(helperPath))
        published=1
        /bin/mv "$plist_stage" \(shellQuote(plistPath))
        /bin/launchctl bootstrap system \(shellQuote(plistPath))
        ready=0
        for attempt in 1 2 3 4 5; do
          if /usr/bin/sudo -u '#\(uid)' \(shellQuote(helperPath)) -health; then ready=1; break; fi
          /bin/sleep 0.2
        done
        [ "$ready" -eq 1 ] || exit 76
        committed=1
        """
        return AuthorizationPlan(script: script)
    }
    public static func uninstall() -> AuthorizationPlan {
        AuthorizationPlan(script: preflight + "\n" + """
        acquire_lock || exit 79
        trap '/bin/rm -f "$lock"' EXIT
        stop_helper || exit 75
        /bin/rm -f \(shellQuote(plistPath)) \(shellQuote(helperPath))

        """)
    }
    public var appleScript: String {
        let encoded = script.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        return """
        try
          do shell script "\(encoded)" with administrator privileges
          return "{\\"version\\":1,\\"errorCode\\":0}"
        on error number errorNumber
          return "{\\"version\\":1,\\"errorCode\\":" & (errorNumber as text) & "}"
        end try
        """
    }
    public static func validateResult(_ data: Data) throws {
        struct Reply: Decodable { let version: Int; let errorCode: Int }
        let failure = BackendProblem(code: "authorization_failed", message: "后台安装、升级或移除失败。升级会尝试恢复旧组件；请刷新状态后检查。")
        guard let result = try? JSONDecoder().decode(Reply.self, from: data), result.version == 1 else { throw failure }
        switch result.errorCode {
        case 0: return
        case -128:
            throw BackendProblem(code: "authorization_cancelled", message: "你已取消管理员授权，尚未启用连接后台。")
        case 73:
            throw BackendProblem(code: "legacy_service_running", message: "旧 Nebula 服务仍在运行。请先停用旧服务及其自动启动，再启用连接后台；旧配置无需删除。")
        default: throw failure
        }
    }
}
public struct AuthorizationState: Decodable, Sendable, Equatable {
    public let available: Bool
    public let revision: String?
    public let reason: String?
    public let helperRelease: String?
    public var updateRequired: Bool? = nil
    /// The installed component is from a later release than this App (#115); "upgrading" would downgrade it.
    public var helperNewer: Bool? = nil
    public var helperIsNewer: Bool { available && updateRequired == true && helperNewer == true }
    public var supportsRecovery: Bool { available && updateRequired == false }
    public static let missing = AuthorizationState(available: false, revision: nil, reason: "not_installed", helperRelease: nil)
}
