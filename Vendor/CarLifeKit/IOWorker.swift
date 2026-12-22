import Foundation
import CoreFoundation

/// Owns EASession streams independently of SwiftUI/main-run-loop rendering. One lifetime per
/// link. All stream scheduling, reads, writes and protocol ticks stay on this one run loop.
final class CarLifeIOWorker {
    private let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var loop: CFRunLoop?
    private var closed = false
    private var thread: Thread?

    init(name: String = "xingge.usb.io") {
        let thread = Thread { [weak self] in self?.run() }
        thread.name = name; thread.qualityOfService = .userInitiated
        self.thread = thread; thread.start(); ready.wait()
    }
    var isCurrent: Bool { Thread.current === thread }
    @discardableResult
    func perform(_ body: @escaping () -> Void) -> Bool {
        lock.lock(); let target = closed ? nil : loop; lock.unlock()
        guard let target else { return false }
        CFRunLoopPerformBlock(target, CFRunLoopMode.commonModes.rawValue, body)
        CFRunLoopWakeUp(target)
        return true
    }
    func value<T>(_ body: @escaping () -> T) -> T? {
        if isCurrent { return body() }
        let done = DispatchSemaphore(value: 0)
        var result: T?
        guard perform({ result = body(); done.signal() }) else { return nil }
        guard done.wait(timeout: .now() + 1) == .success else { return nil }
        return result
    }
    func shutdown() {
        lock.lock(); let target = loop; closed = true; lock.unlock()
        if let target {
            CFRunLoopPerformBlock(target, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(target) }
            CFRunLoopWakeUp(target)
        }
    }
    private func run() {
        let current = CFRunLoopGetCurrent()!
        var context = CFRunLoopSourceContext(version: 0, info: nil, retain: nil, release: nil,
            copyDescription: nil, equal: nil, hash: nil, schedule: nil, cancel: nil, perform: { _ in })
        let source = CFRunLoopSourceCreate(nil, 0, &context)!
        CFRunLoopAddSource(current, source, .commonModes)
        lock.lock(); loop = current; lock.unlock(); ready.signal()
        CFRunLoopRun()
        CFRunLoopRemoveSource(current, source, .commonModes)
        lock.lock(); loop = nil; closed = true; lock.unlock()
    }
}
