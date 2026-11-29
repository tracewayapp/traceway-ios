import Foundation

/// A JSON reader for documents nested deeper than `JSONDecoder` reads (it
/// refuses more than 512 levels) and than a recursive reader can on a small
/// stack: MetricKit's crash payload nests one object and one array per stack
/// frame, and it is read on a queue thread with 512 KiB of stack. Nothing
/// here recurses: the containers being read are kept in an array, and
/// whatever lies deeper than `maxDepth` is skipped and read as null.
enum DeepJSON {
    struct Malformed: Error {}

    /// The most bytes read; a larger document is refused.
    static let maxBytes = 16 * 1024 * 1024

    private enum Open {
        case array([JSON])
        case object([String: JSON], key: String?)
    }

    static func parse(_ data: Data, maxDepth: Int) throws -> JSON {
        guard data.count <= maxBytes else { throw Malformed() }
        return try Array(data).withUnsafeBufferPointer { try parse($0, maxDepth: max(1, maxDepth)) }
    }

    private static func parse(_ bytes: UnsafeBufferPointer<UInt8>, maxDepth: Int) throws -> JSON {
        var at = 0
        var stack: [Open] = []
        var root: JSON?

        /// Hands a finished value to the container being read, or makes it
        /// the document.
        func place(_ value: JSON) throws {
            guard let top = stack.popLast() else {
                guard root == nil else { throw Malformed() }
                root = value
                return
            }
            switch top {
            case .array(var items):
                items.append(value)
                stack.append(.array(items))
            case .object(var members, let key):
                guard let key = key else { throw Malformed() }
                members[key] = value
                stack.append(.object(members, key: nil))
            }
        }

        func skipSpace() {
            while at < bytes.count, bytes[at] == 0x20 || bytes[at] == 0x0A || bytes[at] == 0x0D || bytes[at] == 0x09 {
                at += 1
            }
        }

        while true {
            skipSpace()
            guard at < bytes.count else { break }
            let byte = bytes[at]
            // Inside an object a key comes first.
            if case .object(let members, nil)? = stack.last, byte != 0x7D {
                if byte == 0x2C {
                    guard !members.isEmpty else { throw Malformed() }
                    at += 1
                    skipSpace()
                }
                let key = try string(bytes, &at)
                skipSpace()
                guard at < bytes.count, bytes[at] == 0x3A else { throw Malformed() }
                at += 1
                stack[stack.count - 1] = .object(members, key: key)
                continue
            }
            if case .array(let items)? = stack.last, byte == 0x2C {
                guard !items.isEmpty else { throw Malformed() }
                at += 1
                continue
            }
            switch byte {
            case 0x7B, 0x5B: // { [
                if stack.count >= maxDepth {
                    try skipContainer(bytes, &at)
                    try place(.null)
                } else {
                    at += 1
                    stack.append(byte == 0x7B ? .object([:], key: nil) : .array([]))
                }
            case 0x7D: // }
                guard case .object(let members, nil)? = stack.popLast() else { throw Malformed() }
                at += 1
                try place(.object(members))
            case 0x5D: // ]
                guard case .array(let items)? = stack.popLast() else { throw Malformed() }
                at += 1
                try place(.array(items))
            case 0x22: // "
                try place(.string(try string(bytes, &at)))
            case 0x74: // true
                try literal("true", bytes, &at)
                try place(.bool(true))
            case 0x66: // false
                try literal("false", bytes, &at)
                try place(.bool(false))
            case 0x6E: // null
                try literal("null", bytes, &at)
                try place(.null)
            default:
                try place(.number(try number(bytes, &at)))
            }
        }
        guard stack.isEmpty, let value = root else { throw Malformed() }
        return value
    }

    /// Moves past the container that starts at `at`, strings and all.
    private static func skipContainer(_ bytes: UnsafeBufferPointer<UInt8>, _ at: inout Int) throws {
        var depth = 0
        while at < bytes.count {
            switch bytes[at] {
            case 0x7B, 0x5B:
                depth += 1
                at += 1
            case 0x7D, 0x5D:
                depth -= 1
                at += 1
                if depth == 0 { return }
            case 0x22:
                try skipString(bytes, &at)
            default:
                at += 1
            }
        }
        throw Malformed()
    }

    private static func skipString(_ bytes: UnsafeBufferPointer<UInt8>, _ at: inout Int) throws {
        at += 1
        while at < bytes.count {
            if bytes[at] == 0x5C {
                at += 2
            } else if bytes[at] == 0x22 {
                at += 1
                return
            } else {
                at += 1
            }
        }
        throw Malformed()
    }

    private static func literal(_ text: StaticString, _ bytes: UnsafeBufferPointer<UInt8>, _ at: inout Int) throws {
        let count = text.utf8CodeUnitCount
        guard at + count <= bytes.count else { throw Malformed() }
        for i in 0..<count where bytes[at + i] != text.utf8Start[i] { throw Malformed() }
        at += count
    }

    private static func number(_ bytes: UnsafeBufferPointer<UInt8>, _ at: inout Int) throws -> Double {
        let start = at
        while at < bytes.count {
            let b = bytes[at]
            guard (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x2B || b == 0x2E || b == 0x65 || b == 0x45 else { break }
            at += 1
        }
        guard at > start, at - start <= 64,
              let value = Double(String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<at]), as: UTF8.self))
        else { throw Malformed() }
        return value
    }

    private static func string(_ bytes: UnsafeBufferPointer<UInt8>, _ at: inout Int) throws -> String {
        guard at < bytes.count, bytes[at] == 0x22 else { throw Malformed() }
        at += 1
        let start = at
        // Most strings have no escape: they are their bytes.
        while at < bytes.count, bytes[at] != 0x22, bytes[at] != 0x5C { at += 1 }
        guard at < bytes.count else { throw Malformed() }
        if bytes[at] == 0x22 {
            defer { at += 1 }
            return String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<at]), as: UTF8.self)
        }
        var out = Array(bytes[start..<at])
        while at < bytes.count {
            let byte = bytes[at]
            at += 1
            if byte == 0x22 { return String(decoding: out, as: UTF8.self) }
            guard byte == 0x5C else {
                out.append(byte)
                continue
            }
            guard at < bytes.count else { throw Malformed() }
            let escaped = bytes[at]
            at += 1
            switch escaped {
            case 0x22, 0x5C, 0x2F: out.append(escaped)
            case 0x62: out.append(0x08)
            case 0x66: out.append(0x0C)
            case 0x6E: out.append(0x0A)
            case 0x72: out.append(0x0D)
            case 0x74: out.append(0x09)
            case 0x75:
                var scalar = try hex4(bytes, &at)
                // A surrogate pair is one character; half of one is replaced.
                if scalar >= 0xD800, scalar < 0xDC00, at + 1 < bytes.count, bytes[at] == 0x5C, bytes[at + 1] == 0x75 {
                    var next = at + 2
                    let low = try hex4(bytes, &next)
                    if low >= 0xDC00, low < 0xE000 {
                        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                        at = next
                    }
                }
                out.append(contentsOf: String(Unicode.Scalar(scalar) ?? "\u{FFFD}").utf8)
            default: throw Malformed()
            }
        }
        throw Malformed()
    }

    private static func hex4(_ bytes: UnsafeBufferPointer<UInt8>, _ at: inout Int) throws -> UInt32 {
        guard at + 4 <= bytes.count else { throw Malformed() }
        var value: UInt32 = 0
        for i in 0..<4 {
            let b = bytes[at + i]
            let digit: UInt32
            switch b {
            case 0x30...0x39: digit = UInt32(b) - 0x30
            case 0x41...0x46: digit = UInt32(b) - 0x41 + 10
            case 0x61...0x66: digit = UInt32(b) - 0x61 + 10
            default: throw Malformed()
            }
            value = value << 4 | digit
        }
        at += 4
        return value
    }
}
