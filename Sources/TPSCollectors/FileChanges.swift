import Foundation
import CoreServices
import TPSCore

/// FSEvents coalesces writes and reports dropped events and directory changes.
/// All callbacks run on the main queue alongside scan scheduling state.
public final class FileChanges {
    private var stream: FSEventStreamRef?
    private let relevant: (String) -> Bool
    private let changed: (Set<String>?) -> Void

    public init(root: URL, relevant: @escaping (String) -> Bool, changed: @escaping (Set<String>?) -> Void) throws {
        self.relevant = relevant
        self.changed = changed
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let monitor = Unmanaged<FileChanges>.fromOpaque(info).takeUnretainedValue()
            let names = Unmanaged<NSArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            var updates: Set<String> = []
            var rescan = false
            let limit = min(count, names.count)
            for i in 0..<limit {
                let recovery = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
                if flags[i] & FSEventStreamEventFlags(recovery) != 0 { rescan = true }
                let path = URL(fileURLWithPath: names[i]).resolvingSymlinksInPath().path
                if monitor.relevant(path) { updates.insert(path) }
            }
            if rescan {
                monitor.changed(nil)
            } else if !updates.isEmpty {
                monitor.changed(updates)
            }
        }
        let options = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
        guard let created = FSEventStreamCreate(
            nil,
            callback,
            &context,
            [root.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.4,
            FSEventStreamCreateFlags(options)
        ) else {
            throw MonitorError.database("无法建立文件变化监控：\(root.path)")
        }
        stream = created
        FSEventStreamSetDispatchQueue(created, .main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            stream = nil
            throw MonitorError.database("无法启动文件变化监控：\(root.path)")
        }
    }

    public func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit {
        stop()
    }
}
