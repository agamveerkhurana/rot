import Foundation
import os
import Synchronization

/// Real-time-safe SPSC Float32 ring buffer.
/// - On macOS 15+ uses lock-free `Synchronization.Atomic<Int>` (`.acquiring` / `.releasing`).
/// - On macOS 14.2 falls back to a pre-allocated `os_unfair_lock` (zero heap allocation).
public final class LockFreeAudioRingBuffer: @unchecked Sendable {
    public let capacity: Int
    private let buffer: UnsafeMutablePointer<Float>
    private let sync: CursorSync

    private final class CursorSync: @unchecked Sendable {
        var readIndex: Int = 0
        var writeIndex: Int = 0
        var droppedCount: Int = 0
        private var lock = os_unfair_lock_s()
        private let modern: AnyObject?

        init() {
            if #available(macOS 15.0, *) {
                self.modern = AtomicCursors()
            } else {
                self.modern = nil
            }
        }

        @available(macOS 15.0, *)
        private final class AtomicCursors: @unchecked Sendable {
            let read = Atomic<Int>(0)
            let write = Atomic<Int>(0)
            let dropped = Atomic<Int>(0)
        }

        @inline(__always)
        func loadRead() -> Int {
            if #available(macOS 15.0, *), let m = modern as? AtomicCursors {
                return m.read.load(ordering: .acquiring)
            }
            os_unfair_lock_lock(&lock)
            let v = readIndex
            os_unfair_lock_unlock(&lock)
            return v
        }

        @inline(__always)
        func loadWrite() -> Int {
            if #available(macOS 15.0, *), let m = modern as? AtomicCursors {
                return m.write.load(ordering: .acquiring)
            }
            os_unfair_lock_lock(&lock)
            let v = writeIndex
            os_unfair_lock_unlock(&lock)
            return v
        }

        @inline(__always)
        func storeRead(_ value: Int) {
            if #available(macOS 15.0, *), let m = modern as? AtomicCursors {
                m.read.store(value, ordering: .releasing)
                return
            }
            os_unfair_lock_lock(&lock)
            readIndex = value
            os_unfair_lock_unlock(&lock)
        }

        @inline(__always)
        func storeWrite(_ value: Int) {
            if #available(macOS 15.0, *), let m = modern as? AtomicCursors {
                m.write.store(value, ordering: .releasing)
                return
            }
            os_unfair_lock_lock(&lock)
            writeIndex = value
            os_unfair_lock_unlock(&lock)
        }

        @inline(__always)
        func addDropped(_ delta: Int) {
            if #available(macOS 15.0, *), let m = modern as? AtomicCursors {
                m.dropped.wrappingAdd(delta, ordering: .relaxed)
                return
            }
            os_unfair_lock_lock(&lock)
            droppedCount &+= delta
            os_unfair_lock_unlock(&lock)
        }

        @inline(__always)
        func loadDropped() -> Int {
            if #available(macOS 15.0, *), let m = modern as? AtomicCursors {
                return m.dropped.load(ordering: .relaxed)
            }
            os_unfair_lock_lock(&lock)
            let v = droppedCount
            os_unfair_lock_unlock(&lock)
            return v
        }

        @inline(__always)
        func reset() {
            if #available(macOS 15.0, *), let m = modern as? AtomicCursors {
                m.read.store(0, ordering: .releasing)
                m.write.store(0, ordering: .releasing)
                m.dropped.store(0, ordering: .relaxed)
                return
            }
            os_unfair_lock_lock(&lock)
            readIndex = 0
            writeIndex = 0
            droppedCount = 0
            os_unfair_lock_unlock(&lock)
        }
    }

    public init(capacity: Int = 192_000) {
        let clamped = max(256, capacity)
        self.capacity = clamped
        self.buffer = .allocate(capacity: clamped)
        self.buffer.initialize(repeating: 0, count: clamped)
        self.sync = CursorSync()
    }

    deinit {
        buffer.deinitialize(count: capacity)
        buffer.deallocate()
    }

    public var droppedSamples: Int {
        sync.loadDropped()
    }

    public var availableToRead: Int {
        let w = sync.loadWrite()
        let r = sync.loadRead()
        return max(0, w - r)
    }

    public func reset() {
        sync.reset()
    }

    /// Producer (Core Audio render thread): zero heap allocation, zero blocking.
    /// Returns number of samples written; surplus samples are counted as dropped.
    @discardableResult
    public func write(from source: UnsafePointer<Float>, count: Int, stride: Int = 1) -> Int {
        guard count > 0, stride > 0 else { return 0 }
        let w = sync.loadWrite()
        let r = sync.loadRead()
        let free = capacity - (w - r)
        let toWrite = min(count, max(0, free))
        if toWrite < count {
            sync.addDropped(count - toWrite)
        }
        guard toWrite > 0 else { return 0 }

        if stride == 1 {
            let start = w % capacity
            let first = min(toWrite, capacity - start)
            buffer.advanced(by: start).update(from: source, count: first)
            let second = toWrite - first
            if second > 0 {
                buffer.update(from: source.advanced(by: first), count: second)
            }
        } else {
            for i in 0..<toWrite {
                buffer[(w + i) % capacity] = source[i * stride]
            }
        }
        sync.storeWrite(w + toWrite)
        return toWrite
    }

    /// Consumer (off-audio-thread task): zero heap allocation when writing into caller storage.
    @discardableResult
    public func read(into destination: UnsafeMutablePointer<Float>, maxCount: Int) -> Int {
        guard maxCount > 0 else { return 0 }
        let r = sync.loadRead()
        let w = sync.loadWrite()
        let available = max(0, w - r)
        let toRead = min(maxCount, available)
        guard toRead > 0 else { return 0 }

        let start = r % capacity
        let first = min(toRead, capacity - start)
        destination.update(from: buffer.advanced(by: start), count: first)
        let second = toRead - first
        if second > 0 {
            destination.advanced(by: first).update(from: buffer, count: second)
        }
        sync.storeRead(r + toRead)
        return toRead
    }

    public static func computeRMS(_ pointer: UnsafePointer<Float>, count: Int, stride: Int = 1) -> Float {
        guard count > 0, stride > 0 else { return 0 }
        var sum: Double = 0
        for i in 0..<count {
            let sample = Double(pointer[i * stride])
            if sample.isFinite {
                sum += sample * sample
            }
        }
        return Float(sqrt(sum / Double(count)))
    }
}
