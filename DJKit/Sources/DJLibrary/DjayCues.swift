import Foundation

/// Narrow reader for the TSAF v3 user-data records observed in local djay libraries.
/// The archive writes each value before its key and interns strings in encounter order.
/// Ignore unsupported records rather than guessing positions from arbitrary binary data.
struct DjayCues {
    private enum Field {
        case string(String), integer(Int), seconds(Double), other
        case object(String, [String: Field]), array([Field])
    }

    private enum Failure: Error { case invalid }
    private let data: Data
    private var offset = 20
    private var strings: [String] = []
    private var budget = 8192

    static func parse(_ data: Data, id: String) -> [Int: Double] {
        guard data.starts(with: [84, 83, 65, 70, 3, 0, 3, 0]), data.count <= 1_048_576,
              data.range(of: Data("cuePoints".utf8)) != nil else { return [:] }
        var reader = DjayCues(data: data)
        guard case let .object("ADCMediaItemUserData", fields) = try? reader.field(depth: 0),
              case .string(id)? = fields["uuid"],
              case let .array(points)? = fields["cuePoints"] else { return [:] }
        var slots: [Int: Double] = [:]
        for case let .object("ADCCuePoint", point) in points {
            guard case let .integer(number)? = point["number"], (1...Track.hotCueSlots).contains(number),
                  case let .seconds(time)? = point["time"], time.isFinite, time >= 0 else { continue }
            if case let .seconds(end)? = point["endTime"], end >= 0 { continue }
            slots[number - 1] = time
        }
        return slots
    }

    private mutating func byte() throws -> UInt8 {
        guard offset < data.count else { throw Failure.invalid }
        defer { offset += 1 }
        return data[data.startIndex + offset]
    }

    private mutating func word() throws -> UInt32 {
        offset = (offset + 3) & ~3
        guard offset + 4 <= data.count else { throw Failure.invalid }
        defer { offset += 4 }
        return data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    private mutating func field(depth: Int) throws -> Field {
        guard depth < 12, budget > 0 else { throw Failure.invalid }
        budget -= 1
        switch try byte() {
        case 0x02: // Object reference outside the numbered cue records.
            _ = try byte()
            return .other
        case 0x05:
            let index = Int(try byte())
            guard strings.indices.contains(index) else { throw Failure.invalid }
            return .string(strings[index])
        case 0x08:
            let tail = data.dropFirst(offset)
            guard let end = tail.firstIndex(of: 0),
                  let value = String(data: tail[..<end], encoding: .utf8) else { throw Failure.invalid }
            offset = end - data.startIndex + 1
            strings.append(value)
            return .string(value)
        case 0x0A, 0x0B:
            let count = Int(try word())
            guard count <= budget else { throw Failure.invalid }
            var items: [Field] = []
            for _ in 0..<count { items.append(try field(depth: depth + 1)) }
            return .array(items)
        case 0x0F: return .integer(Int(try byte()))
        case 0x13: return .seconds(Double(Float(bitPattern: try word())))
        case 0x15:
            let length = Int(try word())
            guard length <= data.count - offset else { throw Failure.invalid }
            offset = (offset + length + 3) & ~3
            return .other
        case 0x2B:
            guard case let .string(type) = try field(depth: depth + 1) else { throw Failure.invalid }
            var fields: [String: Field] = [:]
            while offset < data.count && data[data.startIndex + offset] != 0 {
                let value = try field(depth: depth + 1)
                guard case let .string(key) = try field(depth: depth + 1) else { throw Failure.invalid }
                fields[key] = value
            }
            guard try byte() == 0 else { throw Failure.invalid }
            return .object(type, fields)
        case 0x2D: return .integer(1)
        case 0x2E: return .integer(0)
        default: throw Failure.invalid
        }
    }
}
