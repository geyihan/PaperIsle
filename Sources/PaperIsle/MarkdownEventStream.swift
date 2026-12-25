import CoreServices
import Foundation

/// The stream owns the callback until its last delivery. The callback does
/// not use event paths as authority to read or delete any file.
final class MarkdownEventStream {
    private enum Rule {
        static let latency: CFTimeInterval = 0.18
        static let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot |
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
    }

    private final class Handler {
        let signal: @Sendable () -> Void
        init(_ signal: @escaping @Sendable () -> Void) { self.signal = signal }
    }

    private var stream: FSEventStreamRef?

    init?(root: URL, signal: @escaping @Sendable () -> Void) {
        guard DraftRecord.pathDigest(root) != nil, root.baseURL == nil else { return nil }
        let handler = Handler(signal)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<Handler>.fromOpaque(pointer).retain()
                return pointer
            }, release: { pointer in
                if let pointer { Unmanaged<Handler>.fromOpaque(pointer).release() }
            }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, pointer, _, _, _, _ in
            guard let pointer else { return }
            Unmanaged<Handler>.fromOpaque(pointer).takeUnretainedValue().signal()
        }
        let ref = withExtendedLifetime(handler) {
            FSEventStreamCreate(nil, callback, &context, [root.path] as CFArray,
                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), Rule.latency, Rule.flags)
        }
        guard let ref else { return nil }
        FSEventStreamSetDispatchQueue(ref, .main)
        guard FSEventStreamStart(ref) else {
            FSEventStreamInvalidate(ref)
            FSEventStreamRelease(ref)
            return nil
        }
        stream = ref
    }

    func stop() {
        guard let ref = stream else { return }
        stream = nil
        FSEventStreamStop(ref)
        FSEventStreamInvalidate(ref)
        FSEventStreamRelease(ref)
    }

    deinit { stop() }
}
