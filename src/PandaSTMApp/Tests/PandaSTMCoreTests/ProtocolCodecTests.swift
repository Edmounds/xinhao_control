import Foundation
import Testing
@testable import PandaSTMCore

@Suite("PandaSTM Protocol Tests")
struct ProtocolCodecTests {

    // MARK: - CRC16-CCITT

    @Test("CRC16-CCITT standard test vector 123456789 == 0x29B1")
    func crc16StandardVector() {
        let input = Data("123456789".utf8)
        let crc = ProtocolCodec.crc16CCITT(input)
        #expect(crc == 0x29B1)
    }

    // MARK: - Electrical Conversions

    @Test("ADS8685, AD5761, and DB9 differential electrical conversions")
    func electricalConversions() {
        // ADC midpoint 0x8000 -> 0.0 V -> 0.0 nA
        #expect(abs(STMConversions.adcRawToVolts(0x8000) - 0.0) < 1e-9)
        #expect(abs(STMConversions.adcVoltsToCurrentNA(0.0) - 0.0) < 1e-9)

        // Inverting 100 mV/nA preamp: -1.0 V -> +10.0 nA
        #expect(abs(STMConversions.adcVoltsToCurrentNA(-1.0) - 10.0) < 1e-9)

        // ADS8685 ±12.288 V full-scale check
        #expect(abs(STMConversions.adcRawToVolts(0xFFFF) - 12.287625) < 1e-6)
        #expect(abs(STMConversions.adcRawToVolts(0x0000) - (-12.288)) < 1e-6)

        // DAC 0x8000 == 0.000 V
        #expect(STMConversions.dacVoltsToCode(0.0) == 0x8000)
        #expect(abs(STMConversions.dacCodeToVolts(0x8000) - 0.0) < 1e-9)
        #expect(STMConversions.dacVoltsToCode(-10.0) == 0)
        #expect(STMConversions.dacVoltsToCode(10.0) == 65535)

        // DB9 differential op-amp formulas
        let db9 = STMConversions.db9DifferentialVoltages(xVolts: 2.0, yVolts: -1.5, zVolts: 0.5, biasVolts: 1.25)
        #expect(abs(db9.xMinusZ - 1.5) < 1e-9)
        #expect(abs(db9.negZPlusX - (-2.5)) < 1e-9)
        #expect(abs(db9.yMinusZ - (-2.0)) < 1e-9)
        #expect(abs(db9.negZPlusY - 1.0) < 1e-9)
        #expect(abs(db9.negBias - (-1.25)) < 1e-9)
    }

    @Test("Board flags and ADC conversions use the selected full scale")
    func boardConversions() {
        for (board, fullScale, positiveEnd) in [
            (BoardProfile.selfBoard, 12.288, 12.287625),
            (.panda, 10.24, 10.2396875)
        ] {
            #expect(STMConversions.adcRawToVolts(0x8000, board: board) == 0)
            #expect(abs(STMConversions.adcRawToVolts(0, board: board) + fullScale) < 1e-9)
            #expect(abs(STMConversions.adcRawToVolts(0xFFFF, board: board) - positiveEnd) < 1e-9)
            let point = IVPointRaw(biasCode: 0x8000, adcRaw: 0x4000)
            #expect(abs(point.currentNA(for: board) - fullScale * 5) < 1e-9)
            #expect(STMConversions.currentNAToAdcRaw(point.currentNA(for: board), board: board) == point.adcRaw)
            #expect(TelemetryEvent.zero(for: board).boardProfile == board)
        }
        #expect(STMConversions.currentNAToAdcRaw(51.2) != STMConversions.currentNAToAdcRaw(51.2, board: .panda))
    }

    @Test("SET_BOARD decodes only one-byte, known board profiles")
    func invalidBoardCommands() {
        let wrongLength = DecodedFrame(typeRaw: 0x06, seq: 0, payload: Data(), rawFrame: Data())
        let unknownMode = DecodedFrame(typeRaw: 0x06, seq: 0, payload: Data([2]), rawFrame: Data())
        #expect(throws: CodecError.invalidPayloadSize(type: 0x06, expected: "1", actual: 0)) {
            try ProtocolCodec.decodeCommand(from: wrongLength)
        }
        #expect(throws: CodecError.invalidBoardProfile(2)) {
            try ProtocolCodec.decodeCommand(from: unknownMode)
        }
    }

    // MARK: - Command Roundtrips & Exact Payload Sizes

    @Test("All Host -> MCU commands encode/decode roundtrip with exact byte lengths")
    func allCommandsRoundtrip() throws {
        let cases: [(STMCommand, Int)] = [
            (.ping, 0),
            (.stop, 0),
            (.reset, 0),
            (.selfTest(mask: 0xFF), 1),
            (.setStream(enable: true, rateHz: 50), 3),
            (.setBoard(.selfBoard), 1),
            (.setBoard(.panda), 1),
            (.dacSetOne(channel: .z, code: 0x9234), 3),
            (.dacSetAll(x: 0x1000, y: 0x2000, z: 0x8000, bias: 0xA5A5), 8),
            (.dacWaveCfg(channel: .x, mode: .triangle, freqCHz: 525, ampMV: 3500, offsetMV: -1200), 8),
            (.motorMove(steps: -250, stepDelayUs: 1800), 6),
            (.motorJog(dir: -1, stepDelayUs: 2500), 3),
            (.motorZero, 0),
            (.approachStart(targetADC: 34000, stepInterval: 5, maxSteps: 10000), 8),
            (.pidCfg(kp: 0.0015, ki: 0.0004, kd: -0.0001, targetADC: 33500, enable: true), 15),
            (.scanStart(x0: 31768, x1: 33768, xRes: 64, y0: 31768, y1: 33768, yRes: 64, samplesPerPx: 10), 14),
            (.ivStart(biasStart: 26214, biasEnd: 39321, biasStep: 164, samplesPerPt: 8), 8)
        ]

        let parser = StreamFrameParser()
        for (idx, item) in cases.enumerated() {
            let (cmd, expectedPayloadLen) = item
            let seq = UInt8(idx * 17 & 0xFF)
            let encoded = try ProtocolCodec.encodeCommand(cmd, seq: seq)
            #expect(encoded.count == 7 + expectedPayloadLen)
            #expect(encoded[0] == 0xAA)
            #expect(encoded[1] == 0x55)
            #expect(encoded[2] == UInt8(2 + expectedPayloadLen))
            #expect(encoded[3] == cmd.messageType.rawValue)
            #expect(encoded[4] == seq)

            let decodedFrames = parser.feed(encoded)
            #expect(decodedFrames.count == 1)
            let decodedCmd = try ProtocolCodec.decodeCommand(from: decodedFrames[0])
            #expect(decodedCmd == cmd)
        }
        #expect(parser.crcErrorCount == 0)
    }

    // MARK: - Event Roundtrips & Exact Payload Sizes

    @Test("All MCU -> Host events encode/decode roundtrip with exact byte lengths")
    func allEventsRoundtrip() throws {
        let events: [(STMEvent, Int)] = [
            (.ack(AckEvent(origTypeRaw: FrameMessageType.cmdPing.rawValue, errCodeRaw: ProtocolErrorCode.ok.rawValue)), 2),
            (.pong(PongEvent(fwMajor: 1, fwMinor: 2, hwRev: 3, uptimeMs: 987654)), 7),
            (.telemetry(TelemetryEvent(
                tsMs: 123456,
                dacX: 0x7000,
                dacY: 0x8100,
                dacZ: 0x9000,
                dacBias: 0x8200,
                adcRaw: 0x7E20,
                adcFlags: 0x01,
                motorPos: -420,
                sysStateRaw: SystemState.constCurrent.rawValue,
                waveChRaw: DACChannel.z.rawValue,
                waveModeRaw: WaveMode.sine.rawValue
            )), 22),
            (.selfTest(SelfTestEvent(
                passMask: 0x0F,
                adcRvsLow: 1,
                adcRvsHigh: 1,
                adcIdRb: 0x000A,
                adcAlarmReg: 0x0000,
                adcSampleRaw: 0x8002,
                dacInitOk: 0x0F,
                motorTestOk: 1
            )), 11),
            (.scanLine(ScanLineEvent(rowIdx: 12, colOffset: 64, channelRaw: 0, values: [0x8000, 0x8010, 0x7FF0])), 12),
            (.scanLine(ScanLineEvent(rowIdx: 0xFFFF, colOffset: 0, channelRaw: 0, values: [])), 6),
            (.ivChunk(IVChunkEvent(offset: 10, points: [
                IVPointRaw(biasCode: 30000, adcRaw: 33000),
                IVPointRaw(biasCode: 31000, adcRaw: 32900)
            ])), 11),
            (.ivChunk(IVChunkEvent(offset: 20, points: [])), 3)
        ]

        let parser = StreamFrameParser()
        for (idx, item) in events.enumerated() {
            let (ev, expectedPayloadLen) = item
            let seq = UInt8(idx)
            let encoded = try ProtocolCodec.encodeEvent(ev, seq: seq)
            #expect(encoded.count == 7 + expectedPayloadLen)
            let frames = parser.feed(encoded)
            #expect(frames.count == 1)
            let decoded = try ProtocolCodec.decodeEvent(from: frames[0])
            #expect(decoded == ev)
        }
        #expect(parser.crcErrorCount == 0)
    }

    // MARK: - Fragmented, Concatenated, and Corrupted Stream Resync

    @Test("Stream parser resynchronizes across garbage, bad lengths, CRC failures, and byte fragmentation")
    func streamResyncFragmentationAndConcatenation() throws {
        let f1 = try ProtocolCodec.encodeEvent(.pong(PongEvent(fwMajor: 1, fwMinor: 0, hwRev: 1, uptimeMs: 42)), seq: 1)
        let f2 = try ProtocolCodec.encodeEvent(.ack(AckEvent(origTypeRaw: 0x04, errCodeRaw: 0x00)), seq: 2)

        var corrupted = f1
        corrupted[corrupted.count - 1] ^= 0xFF

        var wire = Data([0x11, 0x22, 0xAA, 0x00, 0xAA, 0x55, 0x01, 0x99])
        wire.append(corrupted)
        wire.append(f1)
        wire.append(f2)

        let parser = StreamFrameParser()
        var recovered: [STMEvent] = []

        for byte in wire {
            for frame in parser.feed(Data([byte])) {
                recovered.append(try ProtocolCodec.decodeEvent(from: frame))
            }
        }

        #expect(parser.crcErrorCount >= 1)
        #expect(parser.invalidLengthCount >= 1)
        #expect(recovered.count == 2)
        #expect(recovered[0] == .pong(PongEvent(fwMajor: 1, fwMinor: 0, hwRev: 1, uptimeMs: 42)))
        #expect(recovered[1] == .ack(AckEvent(origTypeRaw: 0x04, errCodeRaw: 0x00)))
    }
}
