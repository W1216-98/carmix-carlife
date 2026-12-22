// One CarLife transport channel: a blocking TCP socket plus its framing.

import Foundation
import Network

/// Blocking byte sink used by the framing layer.
protocol CarLifeChannel: AnyObject {
    var channel: Int { get }
    /// True when this transport is the single USB accessory stream that carries every channel.
    var isUsb: Bool { get }
    func write(_ message: CarLifeMessage) -> Bool
    func close()
}

/// A TCP channel for one CarLife port. Reads and writes are blocking on the session queue.
final class CarLifeTCPChannel: CarLifeChannel {
    let channel: Int
    var isUsb: Bool { false }
    private let handle: Int32
    private var closed = false
    private let stateLock = NSLock()
    private let writerLock = NSLock()

    var isOpen: Bool { stateLock.lock(); defer { stateLock.unlock() }; return !closed }

    init(channel: Int, handle: Int32) {
        self.channel = channel
        self.handle = handle
        var yes: Int32 = 1
        setsockopt(handle, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(handle, SOL_SOCKET, SO_KEEPALIVE, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(handle, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        // SO_KEEPALIVE alone only probes after the kernel default of two hours, so a head unit
        // that vanished mid-drive kept a half-dead session until something else failed. These
        // three options make an idle link fail within about a minute.
        var idle: Int32 = 15
        setsockopt(handle, IPPROTO_TCP, TCP_KEEPALIVE, &idle, socklen_t(MemoryLayout<Int32>.size))
        var interval: Int32 = 10
        setsockopt(handle, IPPROTO_TCP, TCP_KEEPINTVL, &interval, socklen_t(MemoryLayout<Int32>.size))
        var probes: Int32 = 4
        setsockopt(handle, IPPROTO_TCP, TCP_KEEPCNT, &probes, socklen_t(MemoryLayout<Int32>.size))
        // A stalled head unit must not block the session queue for long: `stop()` runs
        // `queue.sync`, so an unbounded blocking write would deadlock Stop.
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(handle, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    func write(_ message: CarLifeMessage) -> Bool {
        writerLock.lock(); defer { writerLock.unlock() }
        guard isOpen else { return false }
        guard let bytes = try? CarLifeFraming.encode(message) else { return false }
        return bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            var offset = 0
            while offset < bytes.count {
                let written = send(handle, base + offset, bytes.count - offset, 0)
                if written < 0, errno == EINTR { continue }
                // A refused write cannot be retried on a framed stream: `send` may already have
                // put part of this message on the wire, and the head unit has no way to
                // resynchronise. Closing is the only safe answer, and the server then returns
                // to listening so the head unit reconnects on its own.
                if written <= 0 { close(); return false }
                offset += written
            }
            return true
        }
    }

    func close() {
        stateLock.lock(); defer { stateLock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(handle, SHUT_RDWR)
    }

    // The reader retains this channel. Keep its fd allocated until that reader exits so an
    // old recv() cannot accidentally read a newly opened connection that reused the fd.
    deinit { close(); Darwin.close(handle) }
}

/// Blocking reader over a socket handle.
final class CarLifeSocketReader: CarLifeInputStream {
    private let handle: Int32

    init(handle: Int32) { self.handle = handle }

    func read(_ buffer: inout [UInt8], offset: Int, count: Int) throws -> Int {
        guard count > 0 else { return 0 }
        let result = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return recv(handle, base + offset, count, 0)
        }
        return result
    }
}
