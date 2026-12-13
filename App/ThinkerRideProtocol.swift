// SPDX-License-Identifier: AGPL-3.0-only
// Swift adaptation of MOTO-HUB ThinkerRideProtocol.kt (16b14b8).
// Copyright (C) 2026 Vincenzo Buonomano and the MOTO-HUB contributors.
import Foundation

enum ThinkerRideProtocol {
    static let service = "0000e0ff-3c17-d293-8e48-14fe2e4da212"
    static let keepalive = Data([2, 1, 0, 0, 0, 0])
    static func controlJSON(_ object: [String: Any]) throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        var out = Data([0xee, 0xfd]); var length = UInt32(body.count).bigEndian
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        out.append(body); out.append(255); return out
    }
    static var handshake: Data {
        var out = Data([1, 1, 0, 0, 0, 0, 1, 0x17, 0, 0, 0, 4, 0, 0, 0, 2, 1, 0x12, 0, 0, 1, 0])
        let name = Data("CarWithin".utf8); out.append(name); out.append(Data(repeating: 0, count: 256 - name.count))
        out.append(contentsOf: [1, 0x0e, 0, 0, 0, 0, 1, 0x11, 0, 0, 0, 0]); return out
    }
    static func videoHeader(width: Int, height: Int) -> Data {
        var out = [UInt8](repeating: 0, count: 69)
        out.replaceSubrange(1..<8, with: Array("android".utf8)) // Wire identifier, not application platform.
        out[65] = UInt8(width >> 8); out[66] = UInt8(width & 255)
        out[67] = UInt8(height >> 8); out[68] = UInt8(height & 255)
        return Data(out)
    }

    /// 525X 使用摩投思骑开场，不走 MOTO-HUB 的 0x12 握手。
    /// 顺序：TUC、设备类型 0x17、链路信息 0x0C、固件请求、NAVI inside_naviinfo。
    static let siqiNaviStart = siqiFrame(
        "{\"msg_id\":27,\"func\":\"NAVI\",\"CMD\":\"inside_naviinfo\"," +
        "\"start\":\"30.0,120.0\",\"waynum\":0,\"end\":\"30.1,120.1\"," +
        "\"routeId\":1,\"strategy\":0,\"dst\":\"Apple CarPlay\"," +
        "\"naviType\":1,\"carType\":1,\"isRestricted\":0,\"carNumber\":\"\",\"carCC\":450,\"themeMode\":0}")
    static let siqiOpening: Data = siqiFrame("{\"msg_id\":27,\"func\":\"TUC\",\"act\":\"GET\"}")
        + siqiDeviceType + siqiLinkInfo + siqiFirmware + siqiNaviStart
    static let siqiNaviInfo: Data = {
        var packet = Data(count: 274)
        packet[0] = 3
        packet[1] = 1
        writeInt32(268, into: &packet, at: 2)
        writeInt32(1, into: &packet, at: 6)
        writeInt32(1000, into: &packet, at: 10)
        writeInt32(10000, into: &packet, at: 14)
        writeInt32(1800, into: &packet, at: 18)
        let road = Array("Apple CarPlay".utf8)
        packet.replaceSubrange(22..<(22 + road.count), with: road)
        return packet
    }()

    private static let siqiDeviceType = Data([1, 0x17, 0, 0, 0, 4, 0, 0, 0, 2])
    private static let siqiFirmware = Data([1, 1, 0, 0, 0, 0])
    private static let siqiLinkInfo: Data = {
        var out = Data([0x01, 0x0C, 0x00, 0x00, 0x01, 0x00])
        var name = Data(count: 256)
        let bytes = Array("CarPlay-Bridge".utf8)
        name.replaceSubrange(0..<bytes.count, with: bytes)
        out.append(name)
        return out
    }()

    private static func siqiFrame(_ json: String) -> Data {
        let body = Data(json.utf8)
        var out = Data([0xee, 0xfd])
        var length = UInt32(body.count).bigEndian
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        out.append(body)
        out.append(255)
        return out
    }

    private static func writeInt32(_ value: Int32, into data: inout Data, at offset: Int) {
        let bits = UInt32(bitPattern: value)
        data[offset] = UInt8((bits >> 24) & 0xFF)
        data[offset + 1] = UInt8((bits >> 16) & 0xFF)
        data[offset + 2] = UInt8((bits >> 8) & 0xFF)
        data[offset + 3] = UInt8(bits & 0xFF)
    }
    static func byteCat(_ json: Data, sequence: inout UInt16) -> [Data] {
        let sum = json.reduce(UInt8(0), &+)
        var payload = json; payload.append(contentsOf: [(sum >> 4) | 0x80, (sum & 15) | 0x80, 0])
        return stride(from: 0, to: payload.count, by: 100).map { start in
            let part = payload.subdata(in: start..<min(payload.count, start + 100))
            var out = Data([254, UInt8(sequence >> 8), UInt8(sequence & 255)]); sequence &+= 1
            out.append(part); out.append(255); out.append(Data(repeating: 0, count: 100 - part.count)); return out
        }
    }
    /// JSON notifications may be split across ATT packets or concatenated.
    struct JSONStream {
        private var pending = Data()
        mutating func append(_ fragment: Data) -> [[String: Any]] {
            pending.append(fragment)
            let bytes = [UInt8](pending)
            var depth = 0, begin = 0, consumed = 0, quoted = false, escaped = false
            var result: [[String: Any]] = []
            for (i, b) in bytes.enumerated() {
                if escaped { escaped = false; continue }
                if b == 92 && quoted { escaped = true; continue }
                if b == 34 { quoted.toggle(); continue }
                if quoted { continue }
                if b == 123 { if depth == 0 { begin = i }; depth += 1 }
                if b == 125 && depth > 0 {
                    depth -= 1
                    if depth == 0 {
                        if let object = try? JSONSerialization.jsonObject(with: Data(bytes[begin...i])) as? [String: Any] { result.append(object) }
                        consumed = i + 1
                    }
                }
            }
            if consumed > 0 { pending.removeFirst(consumed) }
            if pending.count > 8192 { pending.removeAll() }
            return result
        }
    }
}
