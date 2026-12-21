import Foundation

/// Minimal protobuf wire format: enough to read and rewrite the few BuildKit fields
/// socktainer touches, keeping every other field byte for byte.
enum ProtoWire {
    struct DecodeError: Error, Equatable {
        let reason: String
    }

    struct Field: Equatable {
        let number: Int
        /// The value of a length-delimited field; nil for a number.
        let bytes: Data?
        /// The field's bytes, tag included, as they appeared in the input.
        let raw: Data

        var string: String? { bytes.flatMap { String(data: $0, encoding: .utf8) } }
    }

    static func fields(_ data: Data) throws -> [Field] {
        let bytes = [UInt8](data)
        var index = 0
        var result: [Field] = []
        while index < bytes.count {
            let start = index
            let key = try readVarint(bytes, &index)
            let number = Int(key >> 3)
            guard number > 0 else { throw DecodeError(reason: "field number 0") }
            var value: Data?
            switch key & 7 {
            case 0:
                _ = try readVarint(bytes, &index)
            case 1:
                guard index + 8 <= bytes.count else { throw DecodeError(reason: "truncated fixed64") }
                index += 8
            case 2:
                let length = try readVarint(bytes, &index)
                guard length <= UInt64(bytes.count - index) else { throw DecodeError(reason: "truncated bytes") }
                value = Data(bytes[index..<index + Int(length)])
                index += Int(length)
            case 5:
                guard index + 4 <= bytes.count else { throw DecodeError(reason: "truncated fixed32") }
                index += 4
            default:
                throw DecodeError(reason: "unsupported wire type \(key & 7)")
            }
            result.append(Field(number: number, bytes: value, raw: Data(bytes[start..<index])))
        }
        return result
    }

    private static func readVarint(_ bytes: [UInt8], _ index: inout Int) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            guard shift < 64 else { throw DecodeError(reason: "varint too long") }
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        throw DecodeError(reason: "truncated varint")
    }

    static func varint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while v >= 0x80 {
            out.append(UInt8(v & 0x7f) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    static func bytesField(_ number: Int, _ value: Data) -> Data {
        varint(UInt64(number) << 3 | 2) + varint(UInt64(value.count)) + value
    }

    static func stringField(_ number: Int, _ value: String) -> Data {
        bytesField(number, Data(value.utf8))
    }

    /// A `map<string, string>` entry: key 1, value 2.
    static func mapEntry(_ number: Int, key: String, value: String) -> Data {
        bytesField(number, stringField(1, key) + stringField(2, value))
    }

    static func mapEntry(_ data: Data) throws -> (key: String, value: String) {
        var key = ""
        var value = ""
        for field in try fields(data) {
            if field.number == 1, let s = field.string { key = s }
            if field.number == 2, let s = field.string { value = s }
        }
        return (key, value)
    }
}

/// gRPC length-prefixed messages: a compression flag byte, a 4-byte big-endian length, the message.
enum GRPCFraming {
    struct FrameError: Error, Equatable {
        let reason: String
    }

    static func frame(_ message: Data) -> Data {
        var out = Data([0])
        let n = UInt32(message.count)
        out.append(contentsOf: [UInt8(n >> 24 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)])
        out.append(message)
        return out
    }

    /// Splits complete messages off the front of `buffer`; a partial one stays there.
    static func takeMessages(from buffer: inout Data) throws -> [Data] {
        var messages: [Data] = []
        while buffer.count >= 5 {
            let start = buffer.startIndex
            guard buffer[start] == 0 else { throw FrameError(reason: "compressed gRPC messages are not supported") }
            let length =
                Int(buffer[start + 1]) << 24 | Int(buffer[start + 2]) << 16 | Int(buffer[start + 3]) << 8 | Int(buffer[start + 4])
            guard buffer.count >= 5 + length else { break }
            messages.append(Data(buffer[(start + 5)..<(start + 5 + length)]))
            buffer = Data(buffer[(start + 5 + length)...])
        }
        return messages
    }
}
