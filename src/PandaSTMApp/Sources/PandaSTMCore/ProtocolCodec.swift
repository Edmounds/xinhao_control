import Foundation

// MARK: - Decoded Frame

public struct DecodedFrame: Sendable, Equatable {
    public let typeRaw: UInt8
    public let seq: UInt8
    public let payload: Data
    public let rawFrame: Data

    public var messageType: FrameMessageType? {
        FrameMessageType(rawValue: typeRaw)
    }

    public init(typeRaw: UInt8, seq: UInt8, payload: Data, rawFrame: Data) {
        self.typeRaw = typeRaw
        self.seq = seq
        self.payload = payload
        self.rawFrame = rawFrame
    }
}

public enum CodecError: Error, Sendable, Equatable {
    case payloadTooLarge(Int)
    case invalidFrameLength(UInt8)
    case crcMismatch(expected: UInt16, actual: UInt16)
    case invalidPayloadSize(type: UInt8, expected: String, actual: Int)
    case invalidCount(UInt8)
    case invalidBoardProfile(UInt8)
    case invalidADCRange(UInt8)
}

// MARK: - Protocol Codec

public enum ProtocolCodec {
    public static let sof0: UInt8 = 0xAA
    public static let sof1: UInt8 = 0x55
    public static let minLength: UInt8 = 2
    public static let maxLength: UInt8 = 240
    public static let maxPayloadSize: Int = Int(maxLength) - 2 // 238 bytes

    /// CRC16-CCITT (poly 0x1021, init 0xFFFF): crc16("123456789") == 0x29B1
    public static func crc16CCITT(_ data: UnsafeBufferPointer<UInt8>) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc = crc << 1
                }
            }
        }
        return crc
    }

    public static func crc16CCITT(_ data: Data) -> UInt16 {
        data.withUnsafeBytes { rawBuffer in
            let typed = rawBuffer.bindMemory(to: UInt8.self)
            return crc16CCITT(typed)
        }
    }

    public static func crc16CCITT(_ bytes: [UInt8]) -> UInt16 {
        bytes.withUnsafeBufferPointer { crc16CCITT($0) }
    }

    // MARK: - Frame Encoding

    public static func encodeFrame(type: UInt8, seq: UInt8, payload: Data = Data()) throws -> Data {
        guard payload.count <= maxPayloadSize else {
            throw CodecError.payloadTooLarge(payload.count)
        }
        let lenByte = UInt8(2 + payload.count)
        var frame = Data(capacity: 5 + payload.count + 2)
        frame.append(sof0)
        frame.append(sof1)
        frame.append(lenByte)
        frame.append(type)
        frame.append(seq)
        frame.append(payload)

        // CRC covers bytes[2 .. 5+N-1] = [LEN, TYPE, SEQ, PAYLOAD...]
        let crcRange = frame[2..<frame.count]
        let crc = crc16CCITT(Data(crcRange))
        appendUInt16LE(crc, to: &frame)
        return frame
    }

    public static func encodeCommand(_ command: STMCommand, seq: UInt8) throws -> Data {
        let payload = encodeCommandPayload(command)
        return try encodeFrame(type: command.messageType.rawValue, seq: seq, payload: payload)
    }

    public static func encodeCommandPayload(_ command: STMCommand) -> Data {
        var data = Data()
        switch command {
        case .ping, .stop, .reset, .motorZero:
            break
        case .selfTest(let mask):
            data.append(mask)
        case .setStream(let enable, let rateHz):
            data.append(enable ? 1 : 0)
            appendUInt16LE(rateHz, to: &data)
        case .setBoard(let profile):
            data.append(profile.rawValue)
        case .setADCRange(let range):
            data.append(range.rawValue)
        case .dacSetOne(let ch, let code):
            data.append(ch.rawValue)
            appendUInt16LE(code, to: &data)
        case .dacSetAll(let x, let y, let z, let bias):
            appendUInt16LE(x, to: &data)
            appendUInt16LE(y, to: &data)
            appendUInt16LE(z, to: &data)
            appendUInt16LE(bias, to: &data)
        case .dacWaveCfg(let ch, let mode, let freqCHz, let ampMV, let offsetMV):
            data.append(ch.rawValue)
            data.append(mode.rawValue)
            appendUInt16LE(freqCHz, to: &data)
            appendInt16LE(ampMV, to: &data)
            appendInt16LE(offsetMV, to: &data)
        case .motorMove(let steps, let stepDelayUs):
            appendInt32LE(steps, to: &data)
            appendUInt16LE(stepDelayUs, to: &data)
        case .motorJog(let dir, let stepDelayUs):
            data.append(UInt8(bitPattern: dir))
            appendUInt16LE(stepDelayUs, to: &data)
        case .approachStart(let targetADC, let stepInterval, let maxSteps, let gains):
            appendUInt16LE(targetADC, to: &data)
            appendUInt16LE(stepInterval, to: &data)
            appendUInt32LE(maxSteps, to: &data)
            if let gains {
                appendFloat32LE(gains.kp, to: &data)
                appendFloat32LE(gains.ki, to: &data)
                appendFloat32LE(gains.kd, to: &data)
            }
        case .pidCfg(let kp, let ki, let kd, let targetADC, let enable):
            appendFloat32LE(kp, to: &data)
            appendFloat32LE(ki, to: &data)
            appendFloat32LE(kd, to: &data)
            appendUInt16LE(targetADC, to: &data)
            data.append(enable ? 1 : 0)
        case .scanStart(let x0, let x1, let xRes, let y0, let y1, let yRes, let samplesPerPx):
            appendUInt16LE(x0, to: &data)
            appendUInt16LE(x1, to: &data)
            appendUInt16LE(xRes, to: &data)
            appendUInt16LE(y0, to: &data)
            appendUInt16LE(y1, to: &data)
            appendUInt16LE(yRes, to: &data)
            appendUInt16LE(samplesPerPx, to: &data)
        case .ivStart(let biasStart, let biasEnd, let biasStep, let samplesPerPt):
            appendUInt16LE(biasStart, to: &data)
            appendUInt16LE(biasEnd, to: &data)
            appendUInt16LE(biasStep, to: &data)
            appendUInt16LE(samplesPerPt, to: &data)
        }
        return data
    }

    public static func encodeEvent(_ event: STMEvent, seq: UInt8) throws -> Data {
        switch event {
        case .ack(let ack):
            var p = Data(capacity: 2)
            p.append(ack.origTypeRaw)
            p.append(ack.errCodeRaw)
            return try encodeFrame(type: FrameMessageType.evtAck.rawValue, seq: seq, payload: p)

        case .pong(let pong):
            var p = Data(capacity: 7)
            p.append(pong.fwMajor)
            p.append(pong.fwMinor)
            p.append(pong.hwRev)
            appendUInt32LE(pong.uptimeMs, to: &p)
            return try encodeFrame(type: FrameMessageType.evtPong.rawValue, seq: seq, payload: p)

        case .telemetry(let t):
            var p = Data(capacity: 22)
            appendUInt32LE(t.tsMs, to: &p)
            appendUInt16LE(t.dacX, to: &p)
            appendUInt16LE(t.dacY, to: &p)
            appendUInt16LE(t.dacZ, to: &p)
            appendUInt16LE(t.dacBias, to: &p)
            appendUInt16LE(t.adcRaw, to: &p)
            p.append(t.adcFlags)
            appendInt32LE(t.motorPos, to: &p)
            p.append(t.sysStateRaw)
            p.append(t.waveChRaw)
            p.append(t.waveModeRaw)
            return try encodeFrame(type: FrameMessageType.evtTelemetry.rawValue, seq: seq, payload: p)

        case .selfTest(let st):
            var p = Data(capacity: 11)
            p.append(st.passMask)
            p.append(st.adcRvsLow)
            p.append(st.adcRvsHigh)
            appendUInt16LE(st.adcIdRb, to: &p)
            appendUInt16LE(st.adcAlarmReg, to: &p)
            appendUInt16LE(st.adcSampleRaw, to: &p)
            p.append(st.dacInitOk)
            p.append(st.motorTestOk)
            return try encodeFrame(type: FrameMessageType.evtSelfTest.rawValue, seq: seq, payload: p)

        case .scanLine(let sl):
            guard sl.values.count <= 64 else {
                throw CodecError.invalidCount(UInt8(clamping: sl.values.count))
            }
            var p = Data(capacity: 6 + 2 * sl.values.count)
            appendUInt16LE(sl.rowIdx, to: &p)
            appendUInt16LE(sl.colOffset, to: &p)
            p.append(UInt8(sl.values.count))
            p.append(sl.channelRaw)
            for v in sl.values {
                appendUInt16LE(v, to: &p)
            }
            return try encodeFrame(type: FrameMessageType.evtScanLine.rawValue, seq: seq, payload: p)

        case .ivChunk(let iv):
            guard iv.points.count <= 32 else {
                throw CodecError.invalidCount(UInt8(clamping: iv.points.count))
            }
            var p = Data(capacity: 3 + 4 * iv.points.count)
            appendUInt16LE(iv.offset, to: &p)
            p.append(UInt8(iv.points.count))
            for pt in iv.points {
                appendUInt16LE(pt.biasCode, to: &p)
                appendUInt16LE(pt.adcRaw, to: &p)
            }
            return try encodeFrame(type: FrameMessageType.evtIvChunk.rawValue, seq: seq, payload: p)

        case .unknown(let typeRaw, let payload):
            return try encodeFrame(type: typeRaw, seq: seq, payload: payload)
        }
    }

    // MARK: - Event Decoding

    public static func decodeEvent(from frame: DecodedFrame) throws -> STMEvent {
        let p = frame.payload
        guard let msgType = frame.messageType else {
            return .unknown(typeRaw: frame.typeRaw, payload: p)
        }

        switch msgType {
        case .evtAck:
            guard p.count == 2 else {
                throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "2", actual: p.count)
            }
            return .ack(AckEvent(origTypeRaw: p[0], errCodeRaw: p[1]))

        case .evtPong:
            guard p.count == 7 else {
                throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "7", actual: p.count)
            }
            return .pong(PongEvent(
                fwMajor: p[0],
                fwMinor: p[1],
                hwRev: p[2],
                uptimeMs: readUInt32LE(p, offset: 3)
            ))

        case .evtTelemetry:
            guard p.count == 22 else {
                throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "22", actual: p.count)
            }
            return .telemetry(TelemetryEvent(
                tsMs: readUInt32LE(p, offset: 0),
                dacX: readUInt16LE(p, offset: 4),
                dacY: readUInt16LE(p, offset: 6),
                dacZ: readUInt16LE(p, offset: 8),
                dacBias: readUInt16LE(p, offset: 10),
                adcRaw: readUInt16LE(p, offset: 12),
                adcFlags: p[14],
                motorPos: readInt32LE(p, offset: 15),
                sysStateRaw: p[19],
                waveChRaw: p[20],
                waveModeRaw: p[21]
            ))

        case .evtSelfTest:
            guard p.count == 11 else {
                throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "11", actual: p.count)
            }
            return .selfTest(SelfTestEvent(
                passMask: p[0],
                adcRvsLow: p[1],
                adcRvsHigh: p[2],
                adcIdRb: readUInt16LE(p, offset: 3),
                adcAlarmReg: readUInt16LE(p, offset: 5),
                adcSampleRaw: readUInt16LE(p, offset: 7),
                dacInitOk: p[9],
                motorTestOk: p[10]
            ))

        case .evtScanLine:
            guard p.count >= 6 else {
                throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: ">=6", actual: p.count)
            }
            let rowIdx = readUInt16LE(p, offset: 0)
            let colOffset = readUInt16LE(p, offset: 2)
            let count = p[4]
            let channelRaw = p[5]
            guard count <= 64 else {
                throw CodecError.invalidCount(count)
            }
            let expectedLen = 6 + 2 * Int(count)
            guard p.count == expectedLen else {
                throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "\(expectedLen)", actual: p.count)
            }
            var values: [UInt16] = []
            values.reserveCapacity(Int(count))
            for i in 0..<Int(count) {
                values.append(readUInt16LE(p, offset: 6 + 2 * i))
            }
            return .scanLine(ScanLineEvent(
                rowIdx: rowIdx,
                colOffset: colOffset,
                channelRaw: channelRaw,
                values: values
            ))

        case .evtIvChunk:
            guard p.count >= 3 else {
                throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: ">=3", actual: p.count)
            }
            let offset = readUInt16LE(p, offset: 0)
            let count = p[2]
            guard count <= 32 else {
                throw CodecError.invalidCount(count)
            }
            let expectedLen = 3 + 4 * Int(count)
            guard p.count == expectedLen else {
                throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "\(expectedLen)", actual: p.count)
            }
            var points: [IVPointRaw] = []
            points.reserveCapacity(Int(count))
            for i in 0..<Int(count) {
                let base = 3 + 4 * i
                points.append(IVPointRaw(
                    biasCode: readUInt16LE(p, offset: base),
                    adcRaw: readUInt16LE(p, offset: base + 2)
                ))
            }
            return .ivChunk(IVChunkEvent(offset: offset, points: points))

        default:
            return .unknown(typeRaw: frame.typeRaw, payload: p)
        }
    }

    // MARK: - Command Decoding (used by SimulatorTransport & roundtrip tests)

    public static func decodeCommand(from frame: DecodedFrame) throws -> STMCommand {
        let p = frame.payload
        guard let msgType = frame.messageType else {
            throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "known command", actual: p.count)
        }

        switch msgType {
        case .cmdPing:
            guard p.isEmpty else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "0", actual: p.count) }
            return .ping
        case .cmdStop:
            guard p.isEmpty else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "0", actual: p.count) }
            return .stop
        case .cmdReset:
            guard p.isEmpty else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "0", actual: p.count) }
            return .reset
        case .cmdSelfTest:
            guard p.count == 1 else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "1", actual: p.count) }
            return .selfTest(mask: p[0])
        case .cmdSetStream:
            guard p.count == 3 else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "3", actual: p.count) }
            return .setStream(enable: p[0] != 0, rateHz: readUInt16LE(p, offset: 1))
        case .cmdSetBoard:
            guard p.count == 1 else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "1", actual: p.count) }
            guard let profile = BoardProfile(rawValue: p[0]) else { throw CodecError.invalidBoardProfile(p[0]) }
            return .setBoard(profile)
        case .cmdSetADCRange:
            guard p.count == 1 else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "1", actual: p.count) }
            guard let range = ADCRange(rawValue: p[0]) else { throw CodecError.invalidADCRange(p[0]) }
            return .setADCRange(range)
        case .cmdDacSetOne:
            guard p.count == 3, let ch = DACChannel(rawValue: p[0]) else {
                throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "3", actual: p.count)
            }
            return .dacSetOne(channel: ch, code: readUInt16LE(p, offset: 1))
        case .cmdDacSetAll:
            guard p.count == 8 else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "8", actual: p.count) }
            return .dacSetAll(
                x: readUInt16LE(p, offset: 0),
                y: readUInt16LE(p, offset: 2),
                z: readUInt16LE(p, offset: 4),
                bias: readUInt16LE(p, offset: 6)
            )
        case .cmdDacWaveCfg:
            guard p.count == 8,
                  let ch = DACChannel(rawValue: p[0]),
                  let mode = WaveMode(rawValue: p[1]) else {
                throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "8", actual: p.count)
            }
            return .dacWaveCfg(
                channel: ch,
                mode: mode,
                freqCHz: readUInt16LE(p, offset: 2),
                ampMV: readInt16LE(p, offset: 4),
                offsetMV: readInt16LE(p, offset: 6)
            )
        case .cmdMotorMove:
            guard p.count == 6 else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "6", actual: p.count) }
            return .motorMove(steps: readInt32LE(p, offset: 0), stepDelayUs: readUInt16LE(p, offset: 4))
        case .cmdMotorJog:
            guard p.count == 3 else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "3", actual: p.count) }
            return .motorJog(dir: Int8(bitPattern: p[0]), stepDelayUs: readUInt16LE(p, offset: 1))
        case .cmdMotorZero:
            guard p.isEmpty else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "0", actual: p.count) }
            return .motorZero
        case .cmdApproachStart:
            guard p.count == 8 || p.count == 20 else {
                throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "8 or 20", actual: p.count)
            }
            return .approachStart(
                targetADC: readUInt16LE(p, offset: 0),
                stepInterval: readUInt16LE(p, offset: 2),
                maxSteps: readUInt32LE(p, offset: 4),
                gains: p.count == 20 ? PIDGains(kp: readFloat32LE(p, offset: 8),
                                                ki: readFloat32LE(p, offset: 12),
                                                kd: readFloat32LE(p, offset: 16)) : nil
            )
        case .cmdPidCfg:
            guard p.count == 15 else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "15", actual: p.count) }
            return .pidCfg(
                kp: readFloat32LE(p, offset: 0),
                ki: readFloat32LE(p, offset: 4),
                kd: readFloat32LE(p, offset: 8),
                targetADC: readUInt16LE(p, offset: 12),
                enable: p[14] != 0
            )
        case .cmdScanStart:
            guard p.count == 14 else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "14", actual: p.count) }
            return .scanStart(
                x0: readUInt16LE(p, offset: 0),
                x1: readUInt16LE(p, offset: 2),
                xRes: readUInt16LE(p, offset: 4),
                y0: readUInt16LE(p, offset: 6),
                y1: readUInt16LE(p, offset: 8),
                yRes: readUInt16LE(p, offset: 10),
                samplesPerPx: readUInt16LE(p, offset: 12)
            )
        case .cmdIvStart:
            guard p.count == 8 else { throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "8", actual: p.count) }
            return .ivStart(
                biasStart: readUInt16LE(p, offset: 0),
                biasEnd: readUInt16LE(p, offset: 2),
                biasStep: readUInt16LE(p, offset: 4),
                samplesPerPt: readUInt16LE(p, offset: 6)
            )
        default:
            throw CodecError.invalidPayloadSize(type: frame.typeRaw, expected: "command type", actual: p.count)
        }
    }

    // MARK: - Little-Endian Helpers

    public static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public static func appendInt16LE(_ value: Int16, to data: inout Data) {
        appendUInt16LE(UInt16(bitPattern: value), to: &data)
    }

    public static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public static func appendInt32LE(_ value: Int32, to data: inout Data) {
        appendUInt32LE(UInt32(bitPattern: value), to: &data)
    }

    public static func appendFloat32LE(_ value: Float, to data: inout Data) {
        appendUInt32LE(value.bitPattern, to: &data)
    }

    public static func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    public static func readInt16LE(_ data: Data, offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16LE(data, offset: offset))
    }

    public static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    public static func readInt32LE(_ data: Data, offset: Int) -> Int32 {
        Int32(bitPattern: readUInt32LE(data, offset: offset))
    }

    public static func readFloat32LE(_ data: Data, offset: Int) -> Float {
        Float(bitPattern: readUInt32LE(data, offset: offset))
    }

    public static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

// MARK: - Streaming Resync Frame Parser

public final class StreamFrameParser {
    private var buffer = [UInt8]()
    public private(set) var crcErrorCount: Int = 0
    public private(set) var invalidLengthCount: Int = 0

    public init() {}

    public func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    public func resetCounters() {
        crcErrorCount = 0
        invalidLengthCount = 0
    }

    /// Feeds raw bytes from USB CDC or simulator and returns all valid decoded frames in order.
    /// Corrupted bytes, invalid lengths, or CRC mismatches are resynchronized cleanly at the next 0xAA 0x55.
    public func feed(_ chunk: Data) -> [DecodedFrame] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(contentsOf: chunk)

        var frames: [DecodedFrame] = []

        while true {
            // 1. Find SOF0 (0xAA)
            guard let sofIndex = buffer.firstIndex(of: ProtocolCodec.sof0) else {
                buffer.removeAll(keepingCapacity: true)
                break
            }
            if sofIndex > 0 {
                buffer.removeFirst(sofIndex)
            }

            // Need at least [SOF0, SOF1, LEN]
            guard buffer.count >= 3 else { break }

            // Check SOF1 (0x55)
            if buffer[1] != ProtocolCodec.sof1 {
                buffer.removeFirst(1)
                continue
            }

            let lenByte = buffer[2]
            guard lenByte >= ProtocolCodec.minLength && lenByte <= ProtocolCodec.maxLength else {
                invalidLengthCount += 1
                // Resync past SOF0 so if buffer[1..2] held 0xAA 0x55 we don't miss it
                buffer.removeFirst(1)
                continue
            }

            // Total frame bytes = 2 (SOF) + 1 (LEN) + Int(LEN) + 2 (CRC16)
            let totalFrameLength = 5 + Int(lenByte)
            guard buffer.count >= totalFrameLength else {
                // Wait for more bytes
                break
            }

            // Verify CRC16 over bytes[2 .. 2 + lenByte]
            let crcInputEnd = 3 + Int(lenByte)
            let computedCRC = buffer[2..<crcInputEnd].withUnsafeBufferPointer {
                ProtocolCodec.crc16CCITT($0)
            }
            let expectedCRC = UInt16(buffer[crcInputEnd]) | (UInt16(buffer[crcInputEnd + 1]) << 8)

            if computedCRC != expectedCRC {
                crcErrorCount += 1
                // Advance past SOF0 and keep searching
                buffer.removeFirst(1)
                continue
            }

            let typeRaw = buffer[3]
            let seq = buffer[4]
            let payloadData = Data(buffer[5..<crcInputEnd])
            let rawFrameData = Data(buffer[0..<totalFrameLength])

            frames.append(DecodedFrame(
                typeRaw: typeRaw,
                seq: seq,
                payload: payloadData,
                rawFrame: rawFrameData
            ))

            buffer.removeFirst(totalFrameLength)
        }

        return frames
    }
}
