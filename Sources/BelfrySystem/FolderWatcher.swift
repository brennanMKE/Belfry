// FolderWatcher.swift

import Foundation
#if canImport(CoreServices)
import CoreServices
#endif

/// Watches folder trees and reports the paths that changed, in batches. Internal to `git/1` in
/// version 1; FSEvents on macOS, inotify on Linux later.
public protocol FolderWatcher: AnyObject, Sendable {
    /// No callback follows once this returns.
    func stop()
}

/// Starts watching `paths` (recursively) and calls `onChange` with changed paths; nil when the
/// watch can't start.
public typealias FolderWatcherFactory = @Sendable (_ paths: [String], _ onChange: @escaping @Sendable ([String]) -> Void) -> (any FolderWatcher)?

public enum FolderWatchers {
    /// FSEvents on macOS; none elsewhere yet.
    public static let system: FolderWatcherFactory = { paths, onChange in
        #if canImport(CoreServices)
        FSEventsFolderWatcher(paths: paths, onChange: onChange)
        #else
        nil
        #endif
    }
}

#if canImport(CoreServices)
/// An FSEvents stream with file-level events, delivered on a private queue. When FSEvents drops
/// events or the root changes, the watched roots themselves are reported, so a caller rescans.
public final class FSEventsFolderWatcher: FolderWatcher, @unchecked Sendable {
    private let queue = DispatchQueue(label: "belfry.folder-watcher")
    private let roots: [String]
    private let onChange: @Sendable ([String]) -> Void
    private var stream: FSEventStreamRef?

    public init?(paths: [String], latency: TimeInterval = 0.1, onChange: @escaping @Sendable ([String]) -> Void) {
        roots = paths
        self.onChange = onChange
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
                                             | kFSEventStreamCreateFlagWatchRoot)
        guard let created = FSEventStreamCreate(kCFAllocatorDefault, { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FSEventsFolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let array = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray
            var changed = array.compactMap { $0 as? String }
            let rescan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                                                 | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
            if (0..<count).contains(where: { flags[$0] & rescan != 0 }) { changed += watcher.roots }
            watcher.onChange(changed)
        }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags) else {
            return nil
        }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return nil
        }
        stream = created
    }

    public func stop() {
        queue.sync {
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    deinit {
        stop()
    }
}
#endif
