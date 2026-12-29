import Foundation

nonisolated enum PixivDirectDNSMessage {
    static func makeQuery(for host: String, type: UInt16 = 1) -> (id: UInt16, message: Data)? {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return nil }

        let id = UInt16.random(in: UInt16.min...UInt16.max)
        var message = Data([UInt8(id >> 8), UInt8(id & 0xff)])
        message.append(contentsOf: [0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])

        for label in labels {
            let bytes = Data(label.utf8)
            guard !bytes.isEmpty, bytes.count <= 63 else { return nil }
            message.append(UInt8(bytes.count))
            message.append(bytes)
        }
        message.append(0)
        message.append(contentsOf: [UInt8(type >> 8), UInt8(type & 0xff), 0x00, 0x01])
        return (id, message)
    }

    static func answers(_ data: Data, for host: String, queryID: UInt16, type: UInt16) -> (offset: Int, count: UInt16)? {
        guard data.count >= 12,
              readUInt16(data, at: 0) == queryID,
              let flags = readUInt16(data, at: 2),
              let questionCount = readUInt16(data, at: 4),
              let answerCount = readUInt16(data, at: 6),
              flags & 0x8000 != 0,
              flags & 0x7800 == 0,
              flags & 0x0200 == 0,
              flags & 0x000F == 0,
              questionCount == 1,
              answerCount > 0,
              answerCount <= 64,
              let question = readName(data, at: 12),
              question.name == normalizedName(host),
              let questionType = readUInt16(data, at: question.nextOffset),
              let questionClass = readUInt16(data, at: question.nextOffset + 2),
              questionType == type,
              questionClass == 1 else {
            return nil
        }

        return (question.nextOffset + 4, answerCount)
    }

    static func readName(_ data: Data, at offset: Int) -> (name: String, nextOffset: Int)? {
        var cursor = offset
        var nextOffset: Int?
        var labels: [String] = []
        var visitedPointers = Set<Int>()
        var steps = 0
        var nameLength = 1

        while cursor < data.count, steps < 128 {
            steps += 1
            let length = Int(data[cursor])
            if length == 0 {
                if nextOffset == nil { nextOffset = cursor + 1 }
                guard let nextOffset else { return nil }
                return (labels.joined(separator: ".").lowercased(), nextOffset)
            }

            if length & 0xC0 == 0xC0 {
                guard cursor + 1 < data.count else { return nil }
                let pointer = ((length & 0x3F) << 8) | Int(data[cursor + 1])
                guard pointer < data.count, visitedPointers.insert(pointer).inserted else { return nil }
                if nextOffset == nil { nextOffset = cursor + 2 }
                cursor = pointer
                continue
            }

            guard length & 0xC0 == 0,
                  length <= 63,
                  cursor + 1 + length <= data.count else {
                return nil
            }
            nameLength += length + 1
            guard nameLength <= 255 else { return nil }
            let labelData = data[(cursor + 1)..<(cursor + 1 + length)]
            guard let label = String(data: labelData, encoding: .utf8), !label.contains(".") else {
                return nil
            }
            labels.append(label)
            cursor += length + 1
        }
        return nil
    }

    static func readUInt16(_ data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        return UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    static func readUInt32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        return UInt32(data[offset]) << 24
            | UInt32(data[offset + 1]) << 16
            | UInt32(data[offset + 2]) << 8
            | UInt32(data[offset + 3])
    }

    static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
    }
}
