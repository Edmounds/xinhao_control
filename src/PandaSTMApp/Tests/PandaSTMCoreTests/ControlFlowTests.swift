import Foundation
import Testing
@testable import PandaSTMCore
@testable import PandaSTMApp

private func sample(_ flags: UInt8, _ raw: UInt16 = 32769, time: UInt32 = 100,
                    state: UInt8 = 0, bias: UInt16 = 0x8000) -> TelemetryEvent {
    TelemetryEvent(tsMs: time, dacX: 32768, dacY: 32768, dacZ: 32768, dacBias: bias,
                   adcRaw: raw, adcFlags: flags, motorPos: 0, sysStateRaw: state, waveChRaw: 0, waveModeRaw: 0)
}

@Suite("Hardware scales and wire format")
struct BoardTests {
    @Test func groupsAndFlags() throws {
        let cases: [(UInt8, String, Double)] = [(0x81, "A", 312.5), (1, "B", 375.0),
                                                (9, "C", 312.5), (17, "D", 187.5), (25, "E", 156.25)]
        for (flags, group, microvolts) in cases {
            let t = sample(flags)
            #expect(t.adcValid)
            #expect(t.adcRange.group(for: t.boardProfile) == group)
            #expect(abs(t.adcVolts * 1e6 - microvolts) < 1e-8)
            #expect(abs(t.currentNA * 1e5 + microvolts) < 1e-8)
            for code: UInt16 in [0, 1, 31936, 32767, 32768, 32769, 33600, 65535] {
                let current = sample(flags, code).currentNA
                #expect(STMConversions.currentNAToAdcRaw(current, range: t.adcRange) == code)
            }
        }
        let date = Date(timeIntervalSince1970: 1234)
        let record = TelemetrySample(hostTime: date, relativeSeconds: 0.02, event: sample(25))
        #expect(record.csvRow == "0.0200,100,32769,0.000156250,-0.00156250,32768,32768,32768,32768,0,0,self,E,5.12,25,1,1234.000000")
        for event in [sample(0), sample(3), sample(5), sample(33), sample(65), sample(1, 0),
                      sample(1, 65535), sample(1, state: 7), sample(1, state: 255)] {
            let row = TelemetrySample(relativeSeconds: 0, event: event).csvRow.components(separatedBy: ",")
            #expect(!event.adcValid)
            #expect(row.count == 17 && row[3].isEmpty && row[4].isEmpty && row[15] == "0")
            if event.rangeError { #expect(row[12].isEmpty && row[13].isEmpty) }
        }
    }

    @Test func rangeAndGains() throws {
        for range in ADCRange.allCases {
            let packet = try ProtocolCodec.encodeCommand(.setADCRange(range), seq: 22)
            #expect(Array(packet[2...5]) == [3, 7, 22, range.rawValue])
            let frame = try #require(StreamFrameParser().feed(packet).first)
            #expect(try ProtocolCodec.decodeCommand(from: frame) == .setADCRange(range))
        }
        for (type, bytes) in [(7, []), (7, [4]), (7, [0,1]), (48, Array(repeating: 0, count: 19))] {
            let packet = try ProtocolCodec.encodeFrame(type: UInt8(type), seq: 1, payload: Data(bytes.map(UInt8.init)))
            let frame = try #require(StreamFrameParser().feed(packet).first)
            #expect(throws: CodecError.self) { try ProtocolCodec.decodeCommand(from: frame) }
        }
        let gains = PIDGains(kp: 0.1, ki: 0.004, kd: 0)
        for config in [nil, gains] {
            let cmd = STMCommand.approachStart(targetADC: 33600, stepInterval: 1, maxSteps: 3, gains: config)
            let data = try ProtocolCodec.encodeCommand(cmd, seq: 42)
            let frame = try #require(StreamFrameParser().feed(data).first)
            #expect(frame.payload.count == (config == nil ? 8 : 20))
            #expect(try ProtocolCodec.decodeCommand(from: frame) == cmd)
        }
    }
}

private actor Instrument: STMTransport {
    nonisolated let portName = "offline"
    private let pipe = AsyncThrowingStream<Data, Error>.makeStream()
    private(set) var tx: [DecodedFrame] = []
    func connect() async throws -> AsyncThrowingStream<Data, Error> { pipe.stream }
    func disconnect() async { pipe.continuation.finish() }
    func send(_ data: Data) async throws { tx += StreamFrameParser().feed(data) }
    func post(_ event: STMEvent, seq: UInt8 = 9) throws {
        pipe.continuation.yield(try ProtocolCodec.encodeEvent(event, seq: seq))
    }
    func ack(_ frame: DecodedFrame, error: UInt8 = 0) throws {
        try post(.ack(.init(origTypeRaw: frame.typeRaw, errCodeRaw: error)), seq: frame.seq)
    }
    func command(_ type: FrameMessageType, index: Int = 0) async throws -> DecodedFrame {
        for _ in 0..<250 {
            let found = tx.filter { $0.messageType == type }
            if found.count > index { return found[index] }
            try await Task.sleep(for: .milliseconds(4))
        }
        throw Timeout()
    }
}

private struct Timeout: Error {}
@MainActor private func until(_ condition: () -> Bool) async throws {
    for _ in 0..<250 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(4))
    }
    throw Timeout()
}

@MainActor
@Suite("Offline controller sessions")
struct SessionTests {
    private func open(minor: UInt8 = 1, pinout: UInt8 = 2, reusing existing: STMStore? = nil) async throws -> (STMStore, Instrument) {
        let store = existing ?? STMStore()
        let device = Instrument()
        await store.connect(using: device)
        let ping = try await device.command(.cmdPing)
        #expect(await device.tx.count == 1)
        try await device.post(.telemetry(sample(1, .max, time: 11, state: 7)))
        try await device.post(.pong(.init(fwMajor: 1, fwMinor: minor, hwRev: pinout, uptimeMs: 0)), seq: ping.seq)
        let stream = try await device.command(.cmdSetStream)
        try await device.ack(stream)
        try await device.post(.telemetry(sample(pinout == 3 && minor >= 1 ? 0x81 : 1)))
        try await until { store.hasLiveTelemetry }
        #expect(store.telemetryHistory.count == 1)
        #expect(store.latestTelemetry.tsMs == 100)
        return (store, device)
    }

    private func unlock(_ store: STMStore, _ device: Instrument) async throws {
        store.startSystem()
        let test = try await device.command(.cmdSelfTest)
        #expect(test.payload == Data([3])) // DAC reset and ADC, never unsolicited motor motion.
        try await device.ack(test)
        try await device.post(.selfTest(.init(passMask: 7, adcRvsLow: 0, adcRvsHigh: 1, adcIdRb: 10,
                                              adcAlarmReg: 0, adcSampleRaw: 32768, dacInitOk: 1, motorTestOk: 0)))
        try await until { store.isSystemReady }
    }

    @Test func dedicatedPinout() async throws {
        let (store, device) = try await open()
        #expect(store.selfOnlyFirmware)
        store.selectBoardProfile(.panda)
        #expect(store.boardProfile == .selfBoard && store.lastErrorMessage != nil)
        #expect(await device.tx.count == 2)
        await store.disconnect()
    }

    @Test func rangeHandshake() async throws {
        let (store, device) = try await open()
        try await unlock(store, device)
        store.selectADCRange(.v6_144)
        #expect(!store.isSystemReady)
        let request = try await device.command(.cmdSetADCRange)
        try await device.post(.telemetry(sample(1, time: 120)))
        try await device.ack(request)
        try await device.post(.telemetry(sample(17, time: 140)))
        try await until { store.pendingADCRange == nil }
        #expect(store.adcRange == .v6_144 && store.telemetryHistory.count == 1)
        #expect(store.lastErrorMessage == nil)
        store.selectADCRange(.v5_12)
        let rejected = try await device.command(.cmdSetADCRange, index: 1)
        try await device.ack(rejected, error: 4)
        try await until { store.pendingADCRange == nil }
        #expect(store.adcRange == .v6_144 && store.lastErrorMessage != nil)
        await store.disconnect()
        _ = try await device.command(.cmdStop)
        #expect(!store.hasLiveTelemetry)
    }

    @Test func noLegacyGuess() async throws {
        let (store, device) = try await open(minor: 0)
        #expect(!store.canSetADCRange && !store.scaleConfirmed)
        #expect(!store.telemetryHistory[0].valid)
        store.startSystem()
        #expect(!store.isSystemReady && store.lastErrorMessage != nil)
        await store.disconnect()
        #expect(await device.tx.count == 3)
    }

    @Test func approachAndFault() async throws {
        let (store, device) = try await open()
        try await unlock(store, device)
        store.startApproach()
        #expect(store.lastErrorMessage?.contains("偏压") == true)
        try await device.post(.telemetry(sample(1, time: 120, bias: 33001)))
        try await until { store.latestTelemetry.dacBias == 33001 }
        store.approachTargetADC = 33268
        store.pidKp = 0.0123
        store.startApproach()
        let command = try await device.command(.cmdApproachStart)
        let expected = STMCommand.approachStart(targetADC: 33268, stepInterval: 1, maxSteps: 5000,
                                                  gains: .init(kp: 0.0123, ki: 0.02, kd: 0.001))
        #expect(try ProtocolCodec.decodeCommand(from: command) == expected)
        try await device.ack(command)
        try await device.post(.telemetry(sample(1, time: 140, state: 4, bias: 33001)))
        try await until { store.pidEnabled }
        #expect(store.pidTargetADC == 33268)
        try await device.post(.telemetry(sample(65, time: 160, state: 7)))
        try await until { !store.isSystemReady }
        #expect(!store.pidEnabled && !store.canControlHardware)
        await store.disconnect()
    }

    @Test func rasterAndMissingData() async throws {
        let (store, device) = try await open()
        try await unlock(store, device)
        store.scanXRes = 2
        store.scanYRes = 3
        store.startScan()
        let scan = try await device.command(.cmdScanStart)
        try await device.ack(scan)
        for row: UInt16 in 0...1 {
            for channel: UInt8 in 0...1 {
                try await device.post(.scanLine(.init(rowIdx: row, colOffset: 0, channelRaw: channel,
                                                     values: [10 + row, 20 + row, 30 + row])))
            }
        }
        let end = STMEvent.scanLine(.init(rowIdx: 65535, colOffset: 0, channelRaw: 0, values: []))
        try await device.post(end)
        try await until { store.scanComplete }
        #expect(store.scanGridWidth == 3 && store.scanGridHeight == 2)
        #expect(store.scanADCGrid == [10, 20, 30, 11, 21, 31])
        store.startScan()
        _ = try await device.command(.cmdScanStart, index: 1)
        try await device.post(end)
        try await until { !store.isScanning }
        #expect(!store.scanComplete && !store.isSystemReady)
        _ = try await device.command(.cmdStop)
        await store.disconnect()
    }

    @Test func singleSweepAndStepQuantization() async throws {
        let (store, device) = try await open()
        try await unlock(store, device)
        store.ivBiasStartV = 0
        store.ivBiasEndV = 0.00031
        store.ivBiasStepMV = 0.31
        store.startIVScan()
        let iv = try await device.command(.cmdIvStart)
        #expect(try ProtocolCodec.decodeCommand(from: iv) == .ivStart(biasStart: 32768, biasEnd: 32769, biasStep: 1, samplesPerPt: 8))
        try await device.ack(iv)
        try await device.post(.ivChunk(.init(offset: 0, points: [.init(biasCode: 32768, adcRaw: 33000),
                                                                .init(biasCode: 32769, adcRaw: 33001)])))
        try await device.post(.ivChunk(.init(offset: 2, points: [])))
        try await until { !store.isIVRunning }
        #expect(store.ivPoints.count == 2 && store.isSystemReady)
        store.startIVScan()
        _ = try await device.command(.cmdIvStart, index: 1)
        try await device.post(.ivChunk(.init(offset: 1, points: [])))
        try await until { !store.isSystemReady }
        #expect(store.ivPoints.count == 2)
        await store.disconnect()
    }
}

extension SessionTests {
    @Test func recordingIsPassiveAndPreservesFaults() async throws {
        let (store, device) = try await open()
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        store.startADCRecording(in: path)
        #expect(store.isRecording && !store.canSetADCRange && !store.canRunSelfTest)
        store.waveformPaused = true
        store.startSystem()
        store.resetController()
        store.selectADCRange(.v10_24)
        try await device.post(.telemetry(sample(1, time: 120)))
        try await device.post(.telemetry(sample(1, .max, time: 140, state: 7)))
        try await until { !store.isRecording }
        #expect(await device.tx.count == 2)
        let text = try String(contentsOf: path.appendingPathComponent("B_01_partial.csv"), encoding: .utf8)
        #expect(text.contains("65535,,,") && text.contains("采样无效"))
        #expect(store.telemetryHistory.count == 1)
        await store.disconnect()
    }
}

@Suite("Timed recordings")
struct RecordingTests {
    @Test func fiveFilesAcrossWrap() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let session = try ADCRecording(directory: path, initial: sample(9),
                                        firmware: .init(fwMajor: 1, fwMinor: 1, hwRev: 2, uptimeMs: 1), hz: 50)
        let start = UInt32.max - 12_345
        for tick in 0...15000 {
            let done = try session.receive(sample(9, time: start &+ UInt32(tick * 20)), host: Date())
            if done != (tick == 15000) { Issue.record("Incorrect 60 second boundary"); break }
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: path.path).sorted()
        #expect(files == (1...5).map { "C_0\($0).csv" })
        for name in files {
            let rows = try String(contentsOf: path.appendingPathComponent(name), encoding: .utf8).split(separator: "\n")
            #expect(rows.count == 3001)
            #expect(rows[1].hasPrefix("0.0000,"))
            #expect(rows.last?.hasPrefix("59.9800,") == true)
        }
    }

    @Test func rejectGapAndRangeChange() throws {
        for bad in [sample(1, time: 140), sample(17, time: 120), sample(1, time: 100), sample(1, time: 110, state: 1)] {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: path) }
            let session = try ADCRecording(directory: path, initial: sample(1),
                                           firmware: .init(fwMajor: 1, fwMinor: 1, hwRev: 2, uptimeMs: 1), hz: 50)
            _ = try session.receive(sample(1), host: Date())
            #expect(throws: (any Error).self) { try session.receive(bad, host: Date()) }
            try session.close()
            #expect(try FileManager.default.contentsOfDirectory(atPath: path.path) == ["B_01_partial.csv"])
        }
    }
}

extension SessionTests {
    @Test func missingEndDoesNotReportSuccess() async throws {
        let (store, device) = try await open()
        try await unlock(store, device)
        store.startScan()
        let request = try await device.command(.cmdScanStart)
        try await device.ack(request)
        try await device.post(.telemetry(sample(1, time: 120, state: 5)))
        try await device.post(.telemetry(sample(1, time: 140, state: 0)))
        try await until { !store.isScanning }
        #expect(!store.isSystemReady && !store.scanComplete)
        #expect(store.lastErrorMessage?.contains("结束帧") == true)
        _ = try await device.command(.cmdStop)
        await store.disconnect()
    }
}
