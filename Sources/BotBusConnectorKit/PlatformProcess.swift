import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WinSDK)
import WinSDK
#endif

/// 进程相关的平台差异：本进程 / 父进程的 PID、某个 PID 还在不在、让子进程停下（中断）。
///
/// macOS / Linux 上就是原来的 `getpid()`、`getppid()`、`kill(pid, 0)`、`kill(pid, SIGINT)`。
/// Windows 没有信号：「中断」只能结束整棵进程树（npm 装的命令是 cmd → node 两层，只结束外层会留下里层继续跑），
/// 连接器照常从进程退出收尾。
public enum PlatformProcess {
    public static var currentPID: Int32 {
        #if os(Windows)
        return Int32(bitPattern: GetCurrentProcessId())
        #else
        return getpid()
        #endif
    }

    public static var parentPID: Int32 {
        #if os(Windows)
        let me = GetCurrentProcessId()
        let snapshot = CreateToolhelp32Snapshot(DWORD(TH32CS_SNAPPROCESS), 0)
        guard let snapshot, snapshot != INVALID_HANDLE_VALUE else { return 0 }
        defer { CloseHandle(snapshot) }
        var entry = PROCESSENTRY32W()
        entry.dwSize = DWORD(MemoryLayout<PROCESSENTRY32W>.size)
        guard Process32FirstW(snapshot, &entry) else { return 0 }
        repeat {
            if entry.th32ProcessID == me { return Int32(bitPattern: entry.th32ParentProcessID) }
        } while Process32NextW(snapshot, &entry)
        return 0
        #else
        return getppid()
        #endif
    }

    /// 本用户的这个进程还在（POSIX 就是 `kill(pid, 0) == 0`）。
    public static func exists(_ pid: Int32) -> Bool {
        #if os(Windows)
        guard pid > 0 else { return false }
        return Win32.processExists(DWORD(bitPattern: pid))
        #else
        return kill(pid, 0) == 0
        #endif
    }

    /// 启动子进程，并让它带着空的信号屏蔽字起来。
    ///
    /// Linux 上 Foundation 的 `Process.run()` 用 `posix_spawn` 起进程却不设 `POSIX_SPAWN_SETSIGMASK`，
    /// 子进程照搬发起线程的屏蔽字；而 GCD / Swift 并发的工作线程屏蔽了 SIGINT、SIGTERM 等异步信号，
    /// 从这些线程起的子进程（sh、Rust 写的 agent）就再也收不到 `interrupt` / `terminate`，取消后一直残留。
    /// 所以在 `run()` 前后临时清空本线程的屏蔽字（macOS 的工作线程不屏蔽这些信号，照样清一遍无妨）；Windows 没有信号，直接 `run()`。
    public static func run(_ process: Process) throws {
        #if !os(Windows)
        var empty = sigset_t()
        sigemptyset(&empty)
        var previous = sigset_t()
        pthread_sigmask(SIG_SETMASK, &empty, &previous)
        defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
        #endif
        try process.run()
    }

    /// 让子进程停下：POSIX 发 SIGINT（agent 自己收尾、写完 transcript 再退），Windows 结束它和它的子孙。
    public static func interrupt(_ pid: Int32) {
        guard pid > 0 else { return }
        #if os(Windows)
        Win32.terminateProcessTree(DWORD(bitPattern: pid), exitCode: 0xC000_013A) // STATUS_CONTROL_C_EXIT
        #else
        kill(pid, SIGINT)
        #endif
    }

    /// 隔了一次重启还认得出同一个进程。
    public struct Identity: Codable, Hashable, Sendable {
        public var pid: Int32
        /// 内核记的启动时间，只用来比是不是同一个：macOS 是秒.微秒，Linux 是这次开机的标识加开机后的 tick 数。
        public var startedAt: String
        public var executable: String
    }

    /// 此刻占着这个 pid 的进程。没有、已经退出（僵尸）、查不到都是 nil；Windows 没做，一直是 nil。
    public static func identity(of pid: Int32) -> Identity? {
        guard pid > 0 else { return nil }
        #if canImport(Darwin)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, Int32(info.pbi_status) != SZOMB else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return Identity(pid: pid, startedAt: "\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)", executable: String(cString: path))
        #elseif os(Linux)
        // 第 22 项是启动时间；名字里可能有空格和括号，从最后一个 `)` 往后数，那里起头的是第 3 项（状态）。
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8), let end = stat.lastIndex(of: ")"),
              let boot = try? String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8),
              let executable = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe") else { return nil }
        let fields = stat[stat.index(after: end)...].split(separator: " ")
        guard fields.count > 19, fields[0] != "Z" else { return nil }
        // agent 自己升级会把正在跑的那份删掉，内核在后面加这一截。
        let deleted = " (deleted)"
        return Identity(pid: pid, startedAt: boot.trimmingCharacters(in: .whitespacesAndNewlines) + ":" + fields[19],
                        executable: executable.hasSuffix(deleted) ? String(executable.dropLast(deleted.count)) : executable)
        #else
        return nil
        #endif
    }

    /// 停一个子进程时每一步最多等多久。
    public struct StopTiming: Sendable {
        /// 中断（SIGINT）之后：agent 要收尾、写完记录。
        public var interrupt: Duration
        /// SIGTERM 之后。
        public var terminate: Duration
        /// SIGKILL 之后，只是等系统收尸。
        public var kill: Duration

        public init(interrupt: Duration = .seconds(5), terminate: Duration = .seconds(3), kill: Duration = .seconds(2)) {
            self.interrupt = interrupt
            self.terminate = terminate
            self.kill = kill
        }
    }

    /// 停下自己起的子进程，**等它真的退出**才返回：先中断，不退再 SIGTERM，还不退就连它的子孙一起 SIGKILL。
    /// `interrupting: false` 从 SIGTERM 开始。返回 false = 都试过了还在（卡在内核里之类）。
    ///
    /// 只收 `Process` 而不收 pid：它没被回收之前 pid 不会被别的进程占用，信号发不到别人身上。
    /// 不受调用方取消的影响：停到一半不管，正是要避免的事。
    @discardableResult
    public static func stop(_ process: Process, interrupting: Bool = true, timing: StopTiming = StopTiming()) async -> Bool {
        await stop(process.processIdentifier, interrupting: interrupting, timing: timing) { process.isRunning }
    }

    /// 上次运行留下的进程：只有 pid 还在、启动时间与可执行文件都对得上才动它，任何一项对不上或查不到就当没有这回事。
    /// 返回 false = 是它，但没能停下。每次发信号之前都再核对一遍启动时间，免得停到一半 pid 换了人。
    public static func stop(leftover identity: Identity, timing: StopTiming = StopTiming()) async -> Bool {
        guard identity.pid > 1, identity.pid != currentPID, Self.identity(of: identity.pid) == identity else { return true }
        return await stop(identity.pid, interrupting: true, timing: timing) {
            Self.identity(of: identity.pid)?.startedAt == identity.startedAt
        }
    }

    private static func stop(_ pid: Int32, interrupting: Bool, timing: StopTiming,
                             isRunning: @escaping @Sendable () -> Bool) async -> Bool {
        await Task.detached {
            if interrupting, isRunning() {
                interrupt(pid)
                if await exited(isRunning, within: timing.interrupt) { return true }
            }
            if isRunning() {
                #if os(Windows)
                interrupt(pid)
                #else
                kill(pid, SIGTERM)
                #endif
                if await exited(isRunning, within: timing.terminate) { return true }
            }
            if isRunning() { killTree(pid) }
            return await exited(isRunning, within: timing.kill)
        }.value
    }

    private static func exited(_ isRunning: @Sendable () -> Bool, within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while isRunning() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// 直接杀掉 `pid` 和它的子孙。agent 跑命令用的 shell 多半各在各的进程组里，只杀 agent 会留下它们接着干活。
    private static func killTree(_ pid: Int32) {
        #if os(Windows)
        Win32.terminateProcessTree(DWORD(bitPattern: pid))
        #else
        // 先冻住再数子孙，免得边杀边生。
        kill(pid, SIGSTOP)
        for child in descendants(of: pid) { kill(child, SIGKILL) }
        // Foundation 起的子进程自成一组；核对过组长就是它才整组杀，绝不能打到自己这一组。
        if getpgid(pid) == pid { kill(-pid, SIGKILL) }
        kill(pid, SIGKILL)
        #endif
    }

    #if !os(Windows)
    static func descendants(of pid: Int32) -> [Int32] {
        var found: [Int32] = []
        var pending = [pid]
        while let parent = pending.popLast() {
            let children = children(of: parent).filter { $0 > 1 && $0 != pid && !found.contains($0) }
            found += children
            pending += children
        }
        return found
    }

    private static func children(of pid: Int32) -> [Int32] {
        #if canImport(Darwin)
        var buffer = [pid_t](repeating: 0, count: 1024)
        let count = proc_listchildpids(pid, &buffer, Int32(buffer.count * MemoryLayout<pid_t>.stride))
        return count > 0 ? Array(buffer.prefix(Int(count))) : []
        #else
        // `/proc/<pid>/stat`：`pid (名字) 状态 父 pid …`，名字里可能有空格和括号，从最后一个 `)` 往后数。
        return ((try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []).compactMap(Int32.init).filter { candidate in
            guard let stat = try? String(contentsOfFile: "/proc/\(candidate)/stat", encoding: .utf8),
                  let end = stat.lastIndex(of: ")") else { return false }
            let fields = stat[stat.index(after: end)...].split(separator: " ")
            return fields.count > 1 && Int32(fields[1]) == pid
        }
        #endif
    }
    #endif
}
