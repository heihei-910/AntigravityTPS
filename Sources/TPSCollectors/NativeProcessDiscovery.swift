import Foundation
import Darwin

/// Zero-subprocess macOS process & listening TCP port discovery using native `libproc` and `sysctl`.
/// Replaces spawning `/bin/ps` (~28.5ms) and `/usr/sbin/lsof` (~30ms/process) with < 2ms in-process calls,
/// and adds kernel process start-time verification to defeat PID-reuse token leakage.
public enum NativeProcessDiscovery {

    /// Returns the kernel process start timestamp (epoch seconds) for PID-reuse verification.
    public static func processStartTime(pid: Int) -> Double? {
        guard pid > 0 else { return nil }
        var mib: [CInt] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, CInt(pid)]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        let tv = info.kp_proc.p_starttime
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000.0
    }

    /// Reads argv for a PID directly via `sysctl(KERN_PROCARGS2)` without spawning `/bin/ps`.
    public static func processArguments(pid: Int) -> [String]? {
        guard pid > 0 else { return nil }
        var mib: [CInt] = [CTL_KERN, KERN_PROCARGS2, CInt(pid)]
        var length: size_t = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length >= MemoryLayout<CInt>.size else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: length)
        let res = buffer.withUnsafeMutableBytes { raw in
            sysctl(&mib, UInt32(mib.count), raw.baseAddress, &length, nil, 0)
        }
        guard res == 0, length >= MemoryLayout<CInt>.size else { return nil }

        return buffer.withUnsafeBufferPointer { bp -> [String]? in
            guard let base = bp.baseAddress else { return nil }
            var pos = 0
            var argc: CInt = 0
            memcpy(&argc, base, MemoryLayout<CInt>.size)
            pos += MemoryLayout<CInt>.size
            guard argc > 0 else { return nil }

            // Skip exec_path C string and alignment padding nulls
            while pos < length && bp[pos] != 0 { pos += 1 }
            while pos < length && bp[pos] == 0 { pos += 1 }

            var args: [String] = []
            args.reserveCapacity(Int(min(argc, 64)))
            for _ in 0..<argc {
                if pos >= length { break }
                let str = String(cString: base.advanced(by: pos))
                args.append(str)
                pos += str.utf8.count + 1
            }
            return args
        }
    }

    /// Lists all active PIDs belonging to the current user (no subprocess).
    public static func allPIDs() -> [Int] {
        let estimated = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard estimated > 0 else { return [] }
        let capacity = Int(estimated) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(capacity * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        let count = Int(bytes) / MemoryLayout<pid_t>.size
        var result: [Int] = []
        result.reserveCapacity(count)
        for i in 0..<count where pids[i] > 0 {
            result.append(Int(pids[i]))
        }
        return result
    }

    /// Discovers TCP LISTEN ports owned by a specific PID via `libproc` (no `lsof` subprocess).
    public static func listeningTCPPorts(for pid: Int) -> [Int] {
        guard pid > 0 else { return [] }
        let fdSize = proc_pidinfo(Int32(pid), PROC_PIDLISTFDS, 0, nil, 0)
        guard fdSize > 0 else { return [] }
        let fdCount = Int(fdSize) / MemoryLayout<proc_fdinfo>.size
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: fdCount)
        let actualBytes = proc_pidinfo(Int32(pid), PROC_PIDLISTFDS, 0, &fds, fdSize)
        guard actualBytes > 0 else { return [] }
        let actualCount = Int(actualBytes) / MemoryLayout<proc_fdinfo>.size

        var ports: [Int] = []
        let sockSize = Int32(MemoryLayout<socket_fdinfo>.size)
        for i in 0..<actualCount {
            let fd = fds[i]
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { continue }
            var si = socket_fdinfo()
            let ret = proc_pidfdinfo(Int32(pid), fd.proc_fd, PROC_PIDFDSOCKETINFO, &si, sockSize)
            guard ret > 0 else { continue }
            guard si.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            guard si.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let rawPort = UInt16(bitPattern: Int16(truncatingIfNeeded: si.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport))
            let port = Int(UInt16(bigEndian: rawPort))
            if port > 0 && port <= 65535 && !ports.contains(port) {
                ports.append(port)
            }
        }
        return ports
    }

    /// Discovers Antigravity language server processes directly in-process using `libproc` + `sysctl`.
    public static func discoverLanguageServers() -> [ServerProcess] {
        let executableNames = ["language_server", "language_server_macos_arm", "language_server_macos_x64"]
        var found: [ServerProcess] = []
        for pid in allPIDs() {
            // Fast name filter via proc_name avoids calling sysctl on unrelated processes!
            var nameBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let nameLen = proc_name(Int32(pid), &nameBuf, UInt32(nameBuf.count))
            guard nameLen > 0 else { continue }
            let pName = String(cString: nameBuf)
            guard pName.hasPrefix("language_server") else { continue }

            guard let args = processArguments(pid: pid), !args.isEmpty else { continue }
            let executable = args[0]
            let baseName = URL(fileURLWithPath: executable).lastPathComponent
            guard executable.hasPrefix("/"),
                  !executable.contains("/bin/sh"),
                  executableNames.contains(baseName) else { continue }

            let joined = args.dropFirst().joined(separator: " ")
            guard let csrf = LanguageServerProbe.flag("--csrf_token", in: joined),
                  let store = LanguageServerProbe.flag("--app_data_dir", in: joined) ?? LanguageServerProbe.flag("--app-data-dir", in: joined),
                  store.hasPrefix("antigravity") else { continue }

            let startTime = processStartTime(pid: pid)
            found.append(ServerProcess(pid: pid, csrf: csrf, executable: executable, store: store, startTime: startTime))
        }
        return found.sorted { $0.pid > $1.pid }
    }
}

/// Kernel `kqueue` watcher firing immediately when a monitored PID exits (zero polling).
public final class ProcessExitMonitor {
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private let lock = NSLock()

    public init() {}

    deinit { stop() }

    public func watch(pid: Int, onExit: @escaping () -> Void) {
        stop()
        guard pid > 0 else { return }
        let kq = kqueue()
        guard kq >= 0 else { return }

        var event = kevent(
            ident: UInt(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        let reg = kevent(kq, &event, 1, nil, 0, nil)
        guard reg == 0 else {
            close(kq)
            return
        }

        let src = DispatchSource.makeReadSource(fileDescriptor: kq, queue: DispatchQueue.global(qos: .utility))
        src.setEventHandler { [weak self] in
            var ev = kevent()
            var ts = timespec(tv_sec: 0, tv_nsec: 0)
            let n = kevent(kq, nil, 0, &ev, 1, &ts)
            if n > 0 {
                self?.stop()
                onExit()
            }
        }
        src.setCancelHandler {
            close(kq)
        }
        lock.lock()
        self.fd = kq
        self.source = src
        lock.unlock()
        src.resume()
    }

    public func stop() {
        lock.lock()
        let src = self.source
        self.source = nil
        self.fd = -1
        lock.unlock()
        src?.cancel()
    }
}
