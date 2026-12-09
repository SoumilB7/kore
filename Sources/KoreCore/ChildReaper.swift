import Foundation

// claude -p reading EOF finishes its turn and waits on agents before exiting, so orphans keep acting.
package final class ChildReaper: @unchecked Sendable {
    package static let shared = ChildReaper(grace: graceAfterTerm)
    static let graceAfterTerm: Duration = .seconds(5)

    private let grace: Duration
    private let lock = NSLock()
    private var input: FileHandle?
    private var reaper: Process?
    private var failed = false

    package init(grace: Duration) {
        self.grace = grace
    }

    func watch(_ pid: pid_t) { send("+ \(pid)") }
    func forget(_ pid: pid_t) { send("- \(pid)") }

    var pid: pid_t? { lock.withLock { reaper?.processIdentifier } }

    func end() {
        lock.withLock {
            try? input?.close()
            input = nil
            failed = true
        }
    }

    private func send(_ line: String) {
        lock.withLock {
            if input == nil, !failed { start() }
            try? input?.write(contentsOf: Data((line + "\n").utf8))
        }
    }

    private func start() {
        let process = Process()
        let pipe = Pipe()
        let started = Disclaim.wrap("/bin/sh", ["-c", Self.script(milliseconds: Int(grace / .milliseconds(1)))])
        process.executableURL = URL(fileURLWithPath: started.executable)
        process.arguments = started.arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            reaper = process
            input = pipe.fileHandleForWriting.noSigPipe()
        } catch {
            failed = true
        }
    }

    static let opening = #"started() { ps -o lstart= -p "$1""#

    static func script(milliseconds: Int) -> String {
        #"""
        started() { ps -o lstart= -p "$1" 2>/dev/null | tr -d ' '; }
        ours() { [ -n "${1#*:}" ] && [ "$(started "${1%%:*}")" = "${1#*:}" ]; }
        tree() { for c in $(pgrep -P "$1"); do tree "$c"; done; echo "$1"; }
        live=
        while read -r op pid; do
          case $op in
            +) s=$(started "$pid"); [ -n "$s" ] && live="$live $pid:$s" ;;
            -) kept=; for e in $live; do [ "${e%%:*}" = "$pid" ] || kept="$kept $e"; done; live=$kept ;;
          esac
        done
        # The grace by the clock: each pass asks ps about every child, so passes take longer
        # the more there are.
        now() { perl -MTime::HiRes=time -e 'printf "%d", time * 1000'; }
        end=$(( $(now) + \#(milliseconds) ))
        n=0
        while :; do
          left=; for e in $live; do ours "$e" && left="$left $e"; done
          live=$left
          [ -z "$live" ] && exit 0
          [ $n -gt 0 ] && [ "$(now)" -ge "$end" ] && break
          if [ $n -eq 0 ]; then
            for e in $live; do kill -TERM -- "-${e%%:*}" 2>/dev/null; kill -TERM "${e%%:*}" 2>/dev/null; done
          fi
          sleep 0.1; n=$((n + 1))
        done
        for e in $live; do
          p=${e%%:*}; all=$(tree "$p")
          kill -KILL -- "-$p" 2>/dev/null; kill -KILL $all 2>/dev/null
        done
        """#
    }
}
