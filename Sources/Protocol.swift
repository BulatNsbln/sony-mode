// Sony "MDR" protocol, v2 (WH-1000XM5 / WH-1000XM6 and newer).
//
// Pure Swift, no Apple frameworks: framing, checksum, escaping and the few
// payloads this app needs. Protocol facts come from two open-source
// reverse-engineering projects, both of which list Listening Mode as working
// on WH-1000XM6:
//   - SonyHeadphonesClient (mos9527, MIT): libmdr/include/mdr/Generated/ProtocolV2*.hpp
//   - BudsLink (maniacx): src/lib/devices/sony/sonySocketV2.js
//   - Open Sound Connect (rolottr, MIT): Sources/SoundConnect/Protocol/V2Driver.swift
//     (battery and noise-control layouts, cross-checked against libmdr above)
// No code was copied; only the byte layouts are reused.

import Foundation

enum MDR {
    /// RFCOMM service UUID of the v2 control protocol.
    static let serviceUUIDv2: [UInt8] = [
        0x95, 0x6C, 0x7B, 0x26, 0xD4, 0x9A, 0x4B, 0xA8,
        0xB0, 0x3F, 0xB1, 0x7D, 0x39, 0x3C, 0xB6, 0xE2,
    ]

    static let frameStart: UInt8 = 0x3E
    static let frameEnd: UInt8 = 0x3C
    static let escape: UInt8 = 0x3D
    static let escapeMask: UInt8 = 0xEF

    enum DataType: UInt8 {
        case ack = 0x01
        case command1 = 0x0C   // "T1" messages: audio, NC, battery...
        case command2 = 0x0E   // "T2" messages: multipoint, volume...
    }

    // T1 commands used here.
    enum Cmd: UInt8 {
        case connectGetProtocolInfo = 0x00
        case connectRetProtocolInfo = 0x01
        case connectGetSupportFunction = 0x06
        case connectRetSupportFunction = 0x07
        case audioGetStatus = 0xE2
        case audioRetStatus = 0xE3
        case audioNtfyStatus = 0xE5
        case audioGetParam = 0xE6
        case audioRetParam = 0xE7
        case audioSetParam = 0xE8
        case audioNtfyParam = 0xE9
    }

    /// AudioInquiredType values.
    static let typeBGM: UInt8 = 0x03              // Background Music
    static let typeCinema: UInt8 = 0x04           // "Upmix Cinema"
    static let typeBGMWithErrorCode: UInt8 = 0x09 // newer BGM variant

    /// FunctionType values from the support-function list.
    static let funcBGM: UInt8 = 0xE4
    static let funcCinema: UInt8 = 0xE5
    static let funcBGMWithErrorCode: UInt8 = 0xEB

    /// On/off values in the audio params: 0x00 means ON, 0x01 means OFF.
    static let on: UInt8 = 0x00
    static let off: UInt8 = 0x01

    // MARK: Framing

    struct Message: Equatable {
        var type: UInt8
        var sequence: UInt8
        var payload: [UInt8]
    }

    static func checksum<S: Sequence>(_ bytes: S) -> UInt8 where S.Element == UInt8 {
        bytes.reduce(UInt8(0)) { $0 &+ $1 }
    }

    /// Builds one frame: 3E | escaped(type, seq, len32 BE, payload, checksum) | 3C
    static func encode(type: DataType, sequence: UInt8, payload: [UInt8]) -> [UInt8] {
        let len = UInt32(payload.count)
        var body: [UInt8] = [
            type.rawValue, sequence,
            UInt8(truncatingIfNeeded: len >> 24), UInt8(truncatingIfNeeded: len >> 16),
            UInt8(truncatingIfNeeded: len >> 8), UInt8(truncatingIfNeeded: len),
        ]
        body += payload
        body.append(checksum(body))

        var out: [UInt8] = [frameStart]
        for b in body {
            if b == frameStart || b == frameEnd || b == escape {
                out.append(escape)
                out.append(b & escapeMask)
            } else {
                out.append(b)
            }
        }
        out.append(frameEnd)
        return out
    }

    /// Decodes one complete frame (including 3E ... 3C). Returns nil if malformed.
    static func decode(frame: [UInt8]) -> Message? {
        guard frame.count >= 2, frame.first == frameStart, frame.last == frameEnd else { return nil }
        var body: [UInt8] = []
        var i = 1
        while i < frame.count - 1 {
            let b = frame[i]
            if b == escape {
                i += 1
                guard i < frame.count - 1 else { return nil }
                body.append(frame[i] | ~escapeMask)
            } else {
                body.append(b)
            }
            i += 1
        }
        // type, seq, len(4), payload, checksum
        guard body.count >= 7 else { return nil }
        let sum = body[body.count - 1]
        guard checksum(body[0..<(body.count - 1)]) == sum else { return nil }
        let len = Int(body[2]) << 24 | Int(body[3]) << 16 | Int(body[4]) << 8 | Int(body[5])
        guard 6 + len == body.count - 1 else { return nil }
        return Message(type: body[0], sequence: body[1], payload: Array(body[6..<(6 + len)]))
    }

    /// Splits a byte stream into frames; keeps any incomplete tail in `buffer`.
    static func extractFrames(from buffer: inout [UInt8]) -> [[UInt8]] {
        var frames: [[UInt8]] = []
        var start: Int? = nil
        var consumed = 0
        for (i, b) in buffer.enumerated() {
            if start == nil {
                if b == frameStart { start = i }
                consumed = i + 1
            } else if b == frameEnd {
                frames.append(Array(buffer[start!...i]))
                start = nil
                consumed = i + 1
            }
        }
        if let s = start {
            buffer = Array(buffer[s...])
        } else {
            buffer.removeFirst(min(consumed, buffer.count))
        }
        return frames
    }

    // MARK: Payloads

    static func getProtocolInfo() -> [UInt8] { [Cmd.connectGetProtocolInfo.rawValue, 0x00] }
    static func getSupportFunction() -> [UInt8] { [Cmd.connectGetSupportFunction.rawValue, 0x00] }
    static func getParam(_ type: UInt8) -> [UInt8] { [Cmd.audioGetParam.rawValue, type] }
    static func getStatus(_ type: UInt8) -> [UInt8] { [Cmd.audioGetStatus.rawValue, type] }

    static func setCinema(_ enabled: Bool) -> [UInt8] {
        [Cmd.audioSetParam.rawValue, typeCinema, enabled ? on : off]
    }

    static func setBGM(type: UInt8, enabled: Bool, roomSize: UInt8) -> [UInt8] {
        [Cmd.audioSetParam.rawValue, type, enabled ? on : off, roomSize]
    }

    // MARK: Parsing

    /// Function types from a CONNECT_RET_SUPPORT_FUNCTION payload:
    /// 07, inquiredType, count, (functionType, priority) * count
    static func parseSupportFunctions(_ p: [UInt8]) -> Set<UInt8>? {
        guard p.count >= 3, p[0] == Cmd.connectRetSupportFunction.rawValue else { return nil }
        let count = Int(p[2])
        guard p.count >= 3 + count * 2 else { return nil }
        var result = Set<UInt8>()
        for k in 0..<count { result.insert(p[3 + k * 2]) }
        return result
    }

    static func isParamReply(_ p: [UInt8], type: UInt8) -> Bool {
        p.count >= 3 && (p[0] == Cmd.audioRetParam.rawValue || p[0] == Cmd.audioNtfyParam.rawValue) && p[1] == type
    }

    static func isStatusReply(_ p: [UInt8], type: UInt8) -> Bool {
        p.count >= 3 && (p[0] == Cmd.audioRetStatus.rawValue || p[0] == Cmd.audioNtfyStatus.rawValue) && p[1] == type
    }

    /// Reads "on" from an audio param reply (E7/E9, type, onOff, ...).
    static func paramIsOn(_ p: [UInt8]) -> Bool? {
        guard p.count >= 3 else { return nil }
        switch p[2] {
        case on: return true
        case off: return false
        default: return nil
        }
    }

    /// Reads "available" from an audio status reply (E3/E5, type, enable/disable, ...).
    static func statusIsAvailable(_ p: [UInt8]) -> Bool? {
        guard p.count >= 3 else { return nil }
        switch p[2] {
        case 0x00: return true
        case 0x01: return false
        default: return nil
        }
    }

    // MARK: Battery and noise control

    /// FunctionType values for battery and noise control.
    static let funcBattery: UInt8 = 0x20
    static let funcBatteryWithThreshold: UInt8 = 0x28
    static let funcAmbientLevelOnly: UInt8 = 0x67
    static let funcNcAsmDual: UInt8 = 0x6B
    static let funcNcAsmAdaptive: UInt8 = 0x6D     // WH-1000XM6: NC/ambient with noise adaptation

    static let powerGetStatus: UInt8 = 0x22
    static let powerRetStatus: UInt8 = 0x23
    static let powerNtfyStatus: UInt8 = 0x25
    static let ncAsmGetParam: UInt8 = 0x66
    static let ncAsmRetParam: UInt8 = 0x67
    static let ncAsmSetParam: UInt8 = 0x68
    static let ncAsmNtfyParam: UInt8 = 0x69

    /// PowerInquiredType: 0x00 battery, 0x08 battery with threshold.
    static func getBattery(_ type: UInt8) -> [UInt8] { [powerGetStatus, type] }

    static func isBatteryReply(_ p: [UInt8], type: UInt8) -> Bool {
        p.count >= 4 && (p[0] == powerRetStatus || p[0] == powerNtfyStatus) && p[1] == type
    }

    /// NcAsmInquiredType: 0x19 (dual NC + ambient + noise adaptation),
    /// 0x17 (dual NC + ambient), 0x22 (ambient level only).
    static func getNoise(_ type: UInt8) -> [UInt8] { [ncAsmGetParam, type] }

    static func isNoiseReply(_ p: [UInt8], type: UInt8) -> Bool {
        (p.first == ncAsmRetParam || p.first == ncAsmNtfyParam) && p.count >= 2 && p[1] == type
    }

    /// Parses 67/69 replies. Layouts:
    ///   0x17: type, changeStatus, totalOnOff, mode(0 NC / 1 ambient), voice, level
    ///   0x19: same, then autoAmbient, adaptiveSensitivity
    ///   0x22: type, changeStatus, totalOnOff, voice, level
    /// Here on/off values are 0x00 OFF, 0x01 ON (unlike the audio params).
    static func parseNoise(_ p: [UInt8], type: UInt8) -> NoiseState? {
        guard isNoiseReply(p, type: type) else { return nil }
        switch type {
        case 0x17, 0x19:
            guard p.count >= (type == 0x19 ? 9 : 7) else { return nil }
            var n = NoiseState(enabled: p[3] == 0x01, ambient: p[4] == 0x01,
                               focusOnVoice: p[5] == 0x01, level: p[6])
            if type == 0x19 { n.autoAmbient = p[7]; n.sensitivity = p[8] }
            return n
        case 0x22:
            guard p.count >= 6 else { return nil }
            return NoiseState(enabled: p[3] == 0x01, ambient: true, focusOnVoice: p[4] == 0x01, level: p[5])
        default:
            return nil
        }
    }

    /// NCASM_SET_PARAM with valueChangeStatus = CHANGED (0x01).
    static func setNoise(_ type: UInt8, _ n: NoiseState) -> [UInt8]? {
        let total: UInt8 = n.enabled ? 0x01 : 0x00
        let mode: UInt8 = n.ambient ? 0x01 : 0x00
        let voice: UInt8 = n.focusOnVoice ? 0x01 : 0x00
        let level = min(n.level, 20)
        switch type {
        case 0x19: return [ncAsmSetParam, 0x19, 0x01, total, mode, voice, level, n.autoAmbient, n.sensitivity]
        case 0x17: return [ncAsmSetParam, 0x17, 0x01, total, mode, voice, level]
        case 0x22: return [ncAsmSetParam, 0x22, 0x01, total, voice, level]
        default: return nil
        }
    }
}

/// Noise cancelling / ambient sound state as the headphones report it.
struct NoiseState: Equatable {
    var enabled: Bool        // false: both NC and ambient are off
    var ambient: Bool        // true: ambient sound, false: noise cancelling
    var focusOnVoice: Bool
    var level: UInt8         // ambient sound level, 0...20
    var autoAmbient: UInt8 = 0x00   // kept as read, never changed here
    var sensitivity: UInt8 = 0x00   // kept as read, never changed here
}
