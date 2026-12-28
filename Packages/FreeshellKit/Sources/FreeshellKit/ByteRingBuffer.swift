import Foundation

/// 定容字节环形缓冲（终端回滚保存）：追加 O(1) 摊还，超容丢弃最旧数据，
/// 避免 `[UInt8].removeFirst` 在高吞吐输出时反复搬移整段内存。
public struct ByteRingBuffer: Equatable {
    public let capacity: Int
    private var storage: [UInt8]
    private var head: Int = 0   // 最旧字节下标
    public private(set) var count: Int = 0

    public init(capacity: Int) {
        self.capacity = max(capacity, 1)
        self.storage = [UInt8](repeating: 0, count: self.capacity)
    }

    public var isEmpty: Bool { count == 0 }

    public mutating func append(_ bytes: [UInt8]) {
        if bytes.count >= capacity {
            // 只保留尾部 capacity 字节
            let tail = Array(bytes.suffix(capacity))
            storage.replaceSubrange(0..<capacity, with: tail)
            head = 0
            count = capacity
            return
        }
        // 分段拷贝：先填尾部空位，绕回头部继续；超容部分推进 head。
        var offset = 0
        while offset < bytes.count {
            let writePos = (head + count) % capacity
            let chunk = min(capacity - writePos, bytes.count - offset)
            storage.replaceSubrange(writePos..<(writePos + chunk),
                                    with: bytes[offset..<(offset + chunk)])
            offset += chunk
            let overflow = count + chunk - capacity
            if overflow > 0 {
                head = (head + overflow) % capacity
                count = capacity
            } else {
                count += chunk
            }
        }
    }

    public mutating func removeAll() {
        head = 0
        count = 0
    }

    /// 按时间顺序快照全部字节。
    public func snapshot() -> [UInt8] {
        guard count > 0 else { return [] }
        if head + count <= capacity {
            return Array(storage[head..<(head + count)])
        }
        return Array(storage[head..<capacity]) + Array(storage[0..<((head + count) % capacity)])
    }
}
