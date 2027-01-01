import Carbon.HIToolbox
import Combine
import Foundation
import OSLog

/// The command belongs to the app, not to any individual document window.
/// A disabled preference never installs a listener or registers a key.
@MainActor
final class GlobalCaptureShortcut: ObservableObject {
    typealias Callback = @MainActor @Sendable () -> Void
    typealias Install = @MainActor (_ invoke: @escaping Callback) throws -> Callback

    enum Failure: Error, Equatable { case occupied, unavailable }
    private enum Copy {
        static let occupied = "全局快捷键已被占用。可从菜单栏快速捕获。"
        static let unavailable = "无法启用全局快捷键。可从菜单栏快速捕获。"
    }

    nonisolated static let label = CaptureKey.label
    @Published private(set) var issue: String?
    @Published private(set) var isRegistered = false
    private let install: Install
    private var unregister: Callback?
    private var action: (@MainActor () -> Void)?
    private var generation: UUID?

    convenience init() { self.init(install: CaptureHotKey.install) }
    init(install: @escaping Install) { self.install = install }

    @discardableResult
    func start(_ action: @escaping @MainActor () -> Void) -> Bool {
        self.action = action
        guard unregister == nil else { return true }
        let version = UUID()
        do {
            unregister = try install { [weak self] in
                guard let self, self.generation == version else { return }
                self.action?()
            }
            generation = version
            issue = nil
            isRegistered = true
            Desktop.log.debug("Global capture shortcut enabled")
            return true
        } catch {
            self.action = nil
            issue = error as? Failure == .occupied ? Copy.occupied : Copy.unavailable
            return false
        }
    }

    func stop() {
        generation = nil
        action = nil
        issue = nil
        guard let unregister else { return }
        self.unregister = nil
        unregister()
        isRegistered = false
        Desktop.log.debug("Global capture shortcut disabled")
    }

    deinit {
        guard let unregister else { return }
        if Thread.isMainThread { MainActor.assumeIsolated { unregister() } }
        else { Task { @MainActor in unregister() } }
    }
}

private enum CaptureKey {
    static let label = "⌃⌥⌘N"
    static let signature: OSType = 0x5049736C // PIsl
    static let code = UInt32(kVK_ANSI_N)
    static let modifiers = UInt32(controlKey | optionKey | cmdKey)
    static let options = OptionBits(kEventHotKeyExclusive)
    static let count = 1
    static let eventClass = OSType(kEventClassKeyboard)
    static let pressed = UInt32(kEventHotKeyPressed)
    static let ignored = OSStatus(eventNotHandledErr)
}

/// Register only the named combination. No key stream, event tap, or text
/// from another application is requested. Carbon dispatches on the app loop.
private func handleCaptureKey(_ call: EventHandlerCallRef?, _ event: EventRef?,
                              _ context: UnsafeMutableRawPointer?) -> OSStatus {
    guard Thread.isMainThread, let event, GetEventClass(event) == CaptureKey.eventClass,
          GetEventKind(event) == CaptureKey.pressed else { return CaptureKey.ignored }
    var token = EventHotKeyID(signature: .zero, id: .zero)
    let size = MemoryLayout<EventHotKeyID>.size
    var received = Int.zero
    guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                            nil, size, &received, &token) == noErr, received == size,
          token.signature == CaptureKey.signature else { return CaptureKey.ignored }
    let id = token.id
    return MainActor.assumeIsolated { CaptureHotKey.dispatch(id) }
}

/// Do not put an unretained Swift object in the C callback context. A queued
/// event from a previous registration must never activate its replacement.
@MainActor
private enum CaptureHotKey {
    typealias Callback = GlobalCaptureShortcut.Callback
    typealias Failure = GlobalCaptureShortcut.Failure

    private struct Registration {
        let id: UInt32
        let hotKey: EventHotKeyRef
        let handler: EventHandlerRef
        let invoke: Callback
    }

    private static var current: Registration?
    private static var sequence = UInt32.zero

    static func dispatch(_ id: UInt32) -> OSStatus {
        guard let current, current.id == id else { return CaptureKey.ignored }
        current.invoke()
        return noErr
    }

    static func install(_ invoke: @escaping Callback) throws -> Callback {
        guard current == nil else { throw Failure.occupied }
        guard let target = GetApplicationEventTarget(), sequence < UInt32.max else { throw Failure.unavailable }
        sequence += 1
        let id = sequence
        var spec = EventTypeSpec(eventClass: CaptureKey.eventClass, eventKind: CaptureKey.pressed)
        var reference: EventHandlerRef?
        let status = InstallEventHandler(target, handleCaptureKey, CaptureKey.count, &spec, nil, &reference)
        guard status == noErr, let reference else {
            Desktop.log.error("Capture shortcut handler unavailable, status=\(status)")
            throw Failure.unavailable
        }
        var hotKey: EventHotKeyRef?
        let token = EventHotKeyID(signature: CaptureKey.signature, id: id)
        let result = RegisterEventHotKey(CaptureKey.code, CaptureKey.modifiers, token,
                                         target, CaptureKey.options, &hotKey)
        guard result == noErr, let hotKey else {
            RemoveEventHandler(reference)
            Desktop.log.error("Capture shortcut registration failed, status=\(result)")
            throw result == OSStatus(eventHotKeyExistsErr) ? Failure.occupied : Failure.unavailable
        }
        current = Registration(id: id, hotKey: hotKey, handler: reference, invoke: invoke)
        return { remove(id) }
    }

    private static func remove(_ id: UInt32) {
        guard let active = current, active.id == id else { return }
        current = nil
        let key = UnregisterEventHotKey(active.hotKey)
        let handler = RemoveEventHandler(active.handler)
        if key != noErr || handler != noErr {
            Desktop.log.error("Capture shortcut removal failed, key=\(key), handler=\(handler)")
        }
    }
}
