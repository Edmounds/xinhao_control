import Foundation

// MARK: - Protocol Enums

public enum FrameMessageType: UInt8, Sendable, CaseIterable {
    // Host -> MCU Commands (0x01 ~ 0x3F)
    case cmdPing = 0x01
    case cmdStop = 0x02
    case cmdReset = 0x03
    case cmdSelfTest = 0x04
    case cmdSetStream = 0x05
    case cmdSetBoard = 0x06
    case cmdSetADCRange = 0x07

    case cmdDacSetOne = 0x10
    case cmdDacSetAll = 0x11
    case cmdDacWaveCfg = 0x12

    case cmdMotorMove = 0x20
    case cmdMotorJog = 0x21
    case cmdMotorZero = 0x22

    case cmdApproachStart = 0x30
    case cmdPidCfg = 0x31
    case cmdScanStart = 0x32
    case cmdIvStart = 0x33

    // MCU -> Host Events (0x80 ~ 0x8F)
    case evtAck = 0x80
    case evtPong = 0x81
    case evtTelemetry = 0x82
    case evtSelfTest = 0x83
    case evtScanLine = 0x84
    case evtIvChunk = 0x85

    public var displayName: String {
        switch self {
        case .cmdPing: return "CMD_PING"
        case .cmdStop: return "CMD_STOP"
        case .cmdReset: return "CMD_RESET"
        case .cmdSelfTest: return "CMD_SELF_TEST"
        case .cmdSetStream: return "CMD_SET_STREAM"
        case .cmdSetBoard: return "CMD_SET_BOARD"
        case .cmdSetADCRange: return "CMD_SET_ADC_RANGE"
        case .cmdDacSetOne: return "CMD_DAC_SET_ONE"
        case .cmdDacSetAll: return "CMD_DAC_SET_ALL"
        case .cmdDacWaveCfg: return "CMD_DAC_WAVE_CFG"
        case .cmdMotorMove: return "CMD_MOTOR_MOVE"
        case .cmdMotorJog: return "CMD_MOTOR_JOG"
        case .cmdMotorZero: return "CMD_MOTOR_ZERO"
        case .cmdApproachStart: return "CMD_APPROACH_START"
        case .cmdPidCfg: return "CMD_PID_CFG"
        case .cmdScanStart: return "CMD_SCAN_START"
        case .cmdIvStart: return "CMD_IV_START"
        case .evtAck: return "EVT_ACK"
        case .evtPong: return "EVT_PONG"
        case .evtTelemetry: return "EVT_TELEMETRY"
        case .evtSelfTest: return "EVT_SELF_TEST"
        case .evtScanLine: return "EVT_SCAN_LINE"
        case .evtIvChunk: return "EVT_IV_CHUNK"
        }
    }
}

public enum ProtocolErrorCode: UInt8, Sendable, CaseIterable {
    case ok = 0
    case badLen = 1
    case badArg = 2
    case busy = 3
    case hwFault = 4
    case crc = 5
    case unknownCmd = 6

    public var label: String {
        switch self {
        case .ok: return "ERR_OK"
        case .badLen: return "ERR_BAD_LEN"
        case .badArg: return "ERR_BAD_ARG"
        case .busy: return "ERR_BUSY"
        case .hwFault: return "ERR_HW_FAULT"
        case .crc: return "ERR_CRC"
        case .unknownCmd: return "ERR_UNKNOWN_CMD"
        }
    }
}

public enum BoardProfile: UInt8, Sendable, CaseIterable, Identifiable {
    case selfBoard = 0
    case panda = 1

    public var id: UInt8 { rawValue }
    public var shortName: String { self == .panda ? "panda" : "self" }
    public var adcChipName: String { self == .panda ? "LTC2326-16" : "ADS8685" }
    public var defaultRange: ADCRange { self == .panda ? .v10_24 : .v12_288 }
    public var displayTitle: String {
        self == .panda ? "小熊猫原版 (LTC2326-16)" : "DIY 主板 (ADS8685)"
    }
}

/// ADS8685 RANGE_SEL[3:0] with the 4.096 V reference (TI Table 7-3).
/// LTC2326-16 uses the same voltage scale as .v10_24, without a register write.
public enum ADCRange: UInt8, Sendable, CaseIterable, Identifiable {
    case v12_288 = 0, v10_24 = 1, v6_144 = 2, v5_12 = 3

    public var id: UInt8 { rawValue }
    public var fullScaleVolts: Double {
        switch self {
        case .v12_288: return 12.288
        case .v10_24: return 10.24
        case .v6_144: return 6.144
        case .v5_12: return 5.12
        }
    }
    public var voltsPerCode: Double { fullScaleVolts / 32768.0 }
    public var label: String { "±\(fullScaleVolts) V" }
    public func group(for board: BoardProfile) -> String {
        board == .panda ? "A" : ["B", "C", "D", "E"][Int(rawValue)]
    }
}

public enum DACChannel: UInt8, Sendable, CaseIterable, Identifiable {
    case x = 0
    case y = 1
    case z = 2
    case bias = 3

    public var id: UInt8 { rawValue }

    public var shortName: String {
        switch self {
        case .x: return "X"
        case .y: return "Y"
        case .z: return "Z"
        case .bias: return "Bias"
        }
    }

    public var chineseLabel: String {
        switch self {
        case .x: return "X 轴压电 (AD5761 CH1)"
        case .y: return "Y 轴压电 (AD5761 CH2)"
        case .z: return "Z 轴压电 (AD5761 CH3)"
        case .bias: return "隧道偏压 Bias (AD5761 CH4)"
        }
    }
}

public enum WaveMode: UInt8, Sendable, CaseIterable, Identifiable {
    case off = 0
    case sawtooth = 1
    case triangle = 2
    case sine = 3

    public var id: UInt8 { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "关闭 (Off)"
        case .sawtooth: return "锯齿波 (Sawtooth)"
        case .triangle: return "三角波 (Triangle)"
        case .sine: return "正弦波 (Sine)"
        }
    }

    public var shortName: String {
        switch self {
        case .off: return "Off"
        case .sawtooth: return "Saw"
        case .triangle: return "Tri"
        case .sine: return "Sine"
        }
    }
}

public enum SystemState: UInt8, Sendable, CaseIterable {
    case idle = 0
    case motorRunning = 1
    case waveRunning = 2
    case approaching = 3
    case constCurrent = 4
    case scanning = 5
    case ivRunning = 6
    case fault = 7

    public var chineseName: String {
        switch self {
        case .idle: return "空闲待机 (Idle)"
        case .motorRunning: return "步进电机运行中"
        case .waveRunning: return "压电波形输出中"
        case .approaching: return "自动逼近中 (Approaching)"
        case .constCurrent: return "恒流闭环 (PID)"
        case .scanning: return "2D 扫描中 (Scanning)"
        case .ivRunning: return "I-V 光谱扫描中"
        case .fault: return "故障状态 (Fault)"
        }
    }
}

public enum ScanChannel: UInt8, Sendable {
    case z = 0
    case adc = 1
}

// MARK: - Command Payloads

public struct PIDGains: Sendable, Equatable {
    public let kp: Float
    public let ki: Float
    public let kd: Float

    public init(kp: Float, ki: Float, kd: Float) {
        self.kp = kp
        self.ki = ki
        self.kd = kd
    }

    public var isValid: Bool {
        [kp, ki, kd].allSatisfy { $0.isFinite && $0 >= 0 } && (kp > 0 || ki > 0 || kd > 0)
    }
}

public enum STMCommand: Sendable, Equatable {
    case ping
    case stop
    case reset
    case selfTest(mask: UInt8)
    case setStream(enable: Bool, rateHz: UInt16)
    case setBoard(BoardProfile)
    case setADCRange(ADCRange)
    case dacSetOne(channel: DACChannel, code: UInt16)
    case dacSetAll(x: UInt16, y: UInt16, z: UInt16, bias: UInt16)
    case dacWaveCfg(channel: DACChannel, mode: WaveMode, freqCHz: UInt16, ampMV: Int16, offsetMV: Int16)
    case motorMove(steps: Int32, stepDelayUs: UInt16)
    case motorJog(dir: Int8, stepDelayUs: UInt16)
    case motorZero
    case approachStart(targetADC: UInt16, stepInterval: UInt16, maxSteps: UInt32, gains: PIDGains? = nil)
    case pidCfg(kp: Float, ki: Float, kd: Float, targetADC: UInt16, enable: Bool)
    case scanStart(x0: UInt16, x1: UInt16, xRes: UInt16, y0: UInt16, y1: UInt16, yRes: UInt16, samplesPerPx: UInt16)
    case ivStart(biasStart: UInt16, biasEnd: UInt16, biasStep: UInt16, samplesPerPt: UInt16)

    public var messageType: FrameMessageType {
        switch self {
        case .ping: return .cmdPing
        case .stop: return .cmdStop
        case .reset: return .cmdReset
        case .selfTest: return .cmdSelfTest
        case .setStream: return .cmdSetStream
        case .setBoard: return .cmdSetBoard
        case .setADCRange: return .cmdSetADCRange
        case .dacSetOne: return .cmdDacSetOne
        case .dacSetAll: return .cmdDacSetAll
        case .dacWaveCfg: return .cmdDacWaveCfg
        case .motorMove: return .cmdMotorMove
        case .motorJog: return .cmdMotorJog
        case .motorZero: return .cmdMotorZero
        case .approachStart: return .cmdApproachStart
        case .pidCfg: return .cmdPidCfg
        case .scanStart: return .cmdScanStart
        case .ivStart: return .cmdIvStart
        }
    }

    public var summaryDescription: String {
        switch self {
        case .ping:
            return "PING"
        case .stop:
            return "STOP (Emergency)"
        case .reset:
            return "RESET"
        case .selfTest(let mask):
            return String(format: "SELF_TEST mask=0x%02X", mask)
        case .setStream(let enable, let rateHz):
            return "SET_STREAM en=\(enable ? 1 : 0) rate=\(rateHz)Hz"
        case .setBoard(let profile):
            return "SET_BOARD \(profile.shortName)"
        case .setADCRange(let range):
            return "SET_ADC_RANGE \(range.label)"
        case .dacSetOne(let ch, let code):
            return String(format: "DAC_%@ code=0x%04X (%.3fV)", ch.shortName, code, STMConversions.dacCodeToVolts(code))
        case .dacSetAll(let x, let y, let z, let bias):
            return String(format: "DAC_ALL X=0x%04X Y=0x%04X Z=0x%04X B=0x%04X", x, y, z, bias)
        case .dacWaveCfg(let ch, let mode, let freqCHz, let ampMV, let offsetMV):
            return String(format: "WAVE %@ %@ %.2fHz amp=%dmV off=%dmV", ch.shortName, mode.shortName, Double(freqCHz) / 100.0, ampMV, offsetMV)
        case .motorMove(let steps, let delayUs):
            return "MOTOR_MOVE steps=\(steps) delay=\(delayUs)us"
        case .motorJog(let dir, let delayUs):
            return "MOTOR_JOG dir=\(dir) delay=\(delayUs)us"
        case .motorZero:
            return "MOTOR_ZERO"
        case .approachStart(let target, let interval, let maxSteps, let gains):
            let feedback = gains.map { " kp=\($0.kp) ki=\($0.ki) kd=\($0.kd)" } ?? " legacy"
            return "APPROACH target=\(target) interval=\(interval) max=\(maxSteps)" + feedback
        case .pidCfg(let kp, let ki, let kd, let target, let enable):
            return String(format: "PID en=%d kp=%.5f ki=%.5f kd=%.5f target=%u", enable ? 1 : 0, kp, ki, kd, target)
        case .scanStart(let x0, let x1, let xRes, let y0, let y1, let yRes, let spp):
            return "SCAN X[\(x0)..\(x1)@\(xRes)] Y[\(y0)..\(y1)@\(yRes)] spp=\(spp)"
        case .ivStart(let start, let end, let step, let spp):
            return "IV [\(start)..\(end) step=\(step)] spp=\(spp)"
        }
    }
}

// MARK: - Event Payloads

public struct AckEvent: Sendable, Equatable {
    public let origTypeRaw: UInt8
    public let errCodeRaw: UInt8

    public var origType: FrameMessageType? { FrameMessageType(rawValue: origTypeRaw) }
    public var errCode: ProtocolErrorCode? { ProtocolErrorCode(rawValue: errCodeRaw) }

    public init(origTypeRaw: UInt8, errCodeRaw: UInt8) {
        self.origTypeRaw = origTypeRaw
        self.errCodeRaw = errCodeRaw
    }
}

public struct PongEvent: Sendable, Equatable {
    public let fwMajor: UInt8
    public let fwMinor: UInt8
    public let hwRev: UInt8
    public let uptimeMs: UInt32

    public var supportsV11: Bool { fwMajor == 1 && fwMinor >= 1 }

    /// hw_rev identifies the compiled wiring only on protocol v1.1 and later.
    public var fixedBoard: BoardProfile? {
        guard supportsV11 else { return nil }
        switch hwRev {
        case 2: return .selfBoard
        case 3: return .panda
        default: return nil
        }
    }

    public func matchesPinout(_ event: TelemetryEvent) -> Bool {
        guard let fixedBoard else { return true }
        // The H1-only driver never encodes ADS8685 range bits. Keep BUSY and
        // self-test failures available for diagnostics on the fixed scale.
        return event.boardProfile == fixedBoard && (fixedBoard != .panda || event.adcFlags & 0x18 == 0)
    }

    public var firmwareVersionString: String {
        let version = "v\(fwMajor).\(fwMinor)"
        if fixedBoard == .panda { return version + " · 小熊猫 H1" }
        if fixedBoard == .selfBoard { return version + " · 自制 H2" }
        if supportsV11 && hwRev == 1 { return version + " · 通用" }
        return version + " (HW rev \(hwRev))"
    }

    public init(fwMajor: UInt8, fwMinor: UInt8, hwRev: UInt8, uptimeMs: UInt32) {
        self.fwMajor = fwMajor
        self.fwMinor = fwMinor
        self.hwRev = hwRev
        self.uptimeMs = uptimeMs
    }
}

public struct TelemetryEvent: Sendable, Equatable {
    public let tsMs: UInt32
    public let dacX: UInt16
    public let dacY: UInt16
    public let dacZ: UInt16
    public let dacBias: UInt16
    public let adcRaw: UInt16
    public let adcFlags: UInt8
    public let motorPos: Int32
    public let sysStateRaw: UInt8
    public let waveChRaw: UInt8
    public let waveModeRaw: UInt8

    public var boardProfile: BoardProfile { (adcFlags & 0x80) != 0 ? .panda : .selfBoard }
    public var adcRange: ADCRange {
        boardProfile == .panda ? .v10_24 : ADCRange(rawValue: (adcFlags >> 3) & 3)!
    }
    public var rangeError: Bool { (adcFlags & 0x20) != 0 }
    public var adcTestFailed: Bool { (adcFlags & 0x40) != 0 }
    public var atRail: Bool { adcRaw == 0 || adcRaw == UInt16.max }
    public var adcValid: Bool {
        rvsOk && !avddLow && !avddHigh && !rangeError && !adcTestFailed && !atRail && sysState != .fault
    }
    public var rvsOk: Bool { (adcFlags & 0x01) != 0 }
    public var avddLow: Bool { (adcFlags & 0x02) != 0 }
    public var avddHigh: Bool { (adcFlags & 0x04) != 0 }

    public var sysState: SystemState { SystemState(rawValue: sysStateRaw) ?? .fault }
    public var waveChannel: DACChannel { DACChannel(rawValue: waveChRaw) ?? .z }
    public var waveMode: WaveMode { WaveMode(rawValue: waveModeRaw) ?? .off }

    public var adcVolts: Double { STMConversions.adcRawToVolts(adcRaw, range: adcRange) }
    public var currentNA: Double { STMConversions.adcVoltsToCurrentNA(adcVolts) }

    public init(
        tsMs: UInt32,
        dacX: UInt16,
        dacY: UInt16,
        dacZ: UInt16,
        dacBias: UInt16,
        adcRaw: UInt16,
        adcFlags: UInt8,
        motorPos: Int32,
        sysStateRaw: UInt8,
        waveChRaw: UInt8,
        waveModeRaw: UInt8
    ) {
        self.tsMs = tsMs
        self.dacX = dacX
        self.dacY = dacY
        self.dacZ = dacZ
        self.dacBias = dacBias
        self.adcRaw = adcRaw
        self.adcFlags = adcFlags
        self.motorPos = motorPos
        self.sysStateRaw = sysStateRaw
        self.waveChRaw = waveChRaw
        self.waveModeRaw = waveModeRaw
    }

    public static let zero = zero(for: .selfBoard)

    public static func zero(for board: BoardProfile) -> TelemetryEvent {
        TelemetryEvent(
            tsMs: 0,
            dacX: 0x8000,
            dacY: 0x8000,
            dacZ: 0x8000,
            dacBias: 0x8000,
            adcRaw: 0x8000,
            adcFlags: board == .panda ? 0x81 : 0x01,
            motorPos: 0,
            sysStateRaw: SystemState.idle.rawValue,
            waveChRaw: DACChannel.z.rawValue,
            waveModeRaw: WaveMode.off.rawValue
        )
    }
}

public struct SelfTestEvent: Sendable, Equatable {
    public let passMask: UInt8
    public let adcRvsLow: UInt8
    public let adcRvsHigh: UInt8
    public let adcIdRb: UInt16
    public let adcAlarmReg: UInt16
    public let adcSampleRaw: UInt16
    public let dacInitOk: UInt8
    public let motorTestOk: UInt8

    public var adcSpiOk: Bool { (passMask & 0x01) != 0 }
    public var adcAvddOk: Bool { (passMask & 0x02) != 0 }
    public var dacOk: Bool { (passMask & 0x04) != 0 }
    public var motorOk: Bool { (passMask & 0x08) != 0 }
    public var allPassed: Bool { adcSpiOk && adcAvddOk && dacOk && motorOk }

    public init(
        passMask: UInt8,
        adcRvsLow: UInt8,
        adcRvsHigh: UInt8,
        adcIdRb: UInt16,
        adcAlarmReg: UInt16,
        adcSampleRaw: UInt16,
        dacInitOk: UInt8,
        motorTestOk: UInt8
    ) {
        self.passMask = passMask
        self.adcRvsLow = adcRvsLow
        self.adcRvsHigh = adcRvsHigh
        self.adcIdRb = adcIdRb
        self.adcAlarmReg = adcAlarmReg
        self.adcSampleRaw = adcSampleRaw
        self.dacInitOk = dacInitOk
        self.motorTestOk = motorTestOk
    }
}

public struct ScanLineEvent: Sendable, Equatable {
    public let rowIdx: UInt16
    public let colOffset: UInt16
    public let channelRaw: UInt8
    public let values: [UInt16]

    public var isEndMarker: Bool {
        rowIdx == 0xFFFF && colOffset == 0 && channelRaw == 0 && values.isEmpty
    }

    public var channel: ScanChannel? { ScanChannel(rawValue: channelRaw) }

    public init(rowIdx: UInt16, colOffset: UInt16, channelRaw: UInt8, values: [UInt16]) {
        self.rowIdx = rowIdx
        self.colOffset = colOffset
        self.channelRaw = channelRaw
        self.values = values
    }
}

public struct IVPointRaw: Sendable, Equatable {
    public let biasCode: UInt16
    public let adcRaw: UInt16

    public var biasVolts: Double { STMConversions.dacCodeToVolts(biasCode) }
    // I-V chunks have no range field. Use the scale confirmed before the sweep.
    public func adcVolts(range: ADCRange) -> Double {
        STMConversions.adcRawToVolts(adcRaw, range: range)
    }

    public func currentNA(range: ADCRange) -> Double {
        STMConversions.adcVoltsToCurrentNA(adcVolts(range: range))
    }

    public func currentNA(for board: BoardProfile) -> Double {
        currentNA(range: board.defaultRange)
    }

    public init(biasCode: UInt16, adcRaw: UInt16) {
        self.biasCode = biasCode
        self.adcRaw = adcRaw
    }
}

public struct IVChunkEvent: Sendable, Equatable {
    public let offset: UInt16
    public let points: [IVPointRaw]

    public var isEndMarker: Bool { points.isEmpty }

    public init(offset: UInt16, points: [IVPointRaw]) {
        self.offset = offset
        self.points = points
    }
}

public enum STMEvent: Sendable, Equatable {
    case ack(AckEvent)
    case pong(PongEvent)
    case telemetry(TelemetryEvent)
    case selfTest(SelfTestEvent)
    case scanLine(ScanLineEvent)
    case ivChunk(IVChunkEvent)
    case unknown(typeRaw: UInt8, payload: Data)

    public var summaryDescription: String {
        switch self {
        case .ack(let ack):
            let orig = ack.origType?.displayName ?? String(format: "0x%02X", ack.origTypeRaw)
            let err = ack.errCode?.label ?? String(format: "0x%02X", ack.errCodeRaw)
            return "ACK(\(orig), \(err))"
        case .pong(let pong):
            return "PONG(\(pong.firmwareVersionString), up=\(pong.uptimeMs)ms)"
        case .telemetry(let t):
            let reading = t.adcValid ? String(format: "%.5f nA", t.currentNA) : "无效"
            return String(format: "TELEM(adc=0x%04X flags=0x%02X %@ %@ z=0x%04X pos=%d %@)", t.adcRaw, t.adcFlags, t.adcRange.label, reading, t.dacZ, t.motorPos, t.sysState.chineseName)
        case .selfTest(let st):
            return String(format: "SELF_TEST(mask=0x%02X id=0x%04X alarm=0x%04X)", st.passMask, st.adcIdRb, st.adcAlarmReg)
        case .scanLine(let sl):
            if sl.isEndMarker { return "SCAN_END" }
            let ch = sl.channel == .z ? "Z" : "ADC"
            return "SCAN_LINE(row=\(sl.rowIdx) off=\(sl.colOffset) ch=\(ch) n=\(sl.values.count))"
        case .ivChunk(let iv):
            if iv.isEndMarker { return "IV_END" }
            return "IV_CHUNK(off=\(iv.offset) n=\(iv.points.count))"
        case .unknown(let typeRaw, let payload):
            return String(format: "UNKNOWN(0x%02X, %dB)", typeRaw, payload.count)
        }
    }
}

// MARK: - DB9 Differential Output Struct & Electrical Conversions

public struct DB9DifferentialVoltages: Sendable, Equatable {
    /// U12.3 = X - Z
    public let xMinusZ: Double
    /// U12.4 = -(Z + X)
    public let negZPlusX: Double
    /// U12.2 = Y - Z
    public let yMinusZ: Double
    /// U12.1 = -(Z + Y)
    public let negZPlusY: Double
    /// U13.1 = -Bias
    public let negBias: Double

    public init(xMinusZ: Double, negZPlusX: Double, yMinusZ: Double, negZPlusY: Double, negBias: Double) {
        self.xMinusZ = xMinusZ
        self.negZPlusX = negZPlusX
        self.yMinusZ = yMinusZ
        self.negZPlusY = negZPlusY
        self.negBias = negBias
    }
}

public enum STMConversions {
    public static func adcRawToVolts(_ rawU16: UInt16) -> Double {
        adcRawToVolts(rawU16, board: .selfBoard)
    }

    public static func adcRawToVolts(_ rawU16: UInt16, board: BoardProfile) -> Double {
        adcRawToVolts(rawU16, range: board.defaultRange)
    }

    public static func adcRawToVolts(_ rawU16: UInt16, range: ADCRange) -> Double {
        (Double(rawU16) - 32768.0) * range.voltsPerCode
    }

    /// OPA627AU preamp (R3 = 100 MOhm, inverting 100 mV/nA):
    /// I_nA = -V_adc * 10.0
    public static func adcVoltsToCurrentNA(_ volts: Double) -> Double {
        -volts * 10.0
    }

    /// Convenience helper from ADC raw code directly to tunneling current (nA)
    public static func adcRawToCurrentNA(_ rawU16: UInt16) -> Double {
        adcVoltsToCurrentNA(adcRawToVolts(rawU16))
    }

    /// Inverse conversion from desired tunneling current (nA) to the nearest ADC raw code
    public static func currentNAToAdcRaw(_ currentNA: Double) -> UInt16 {
        currentNAToAdcRaw(currentNA, board: .selfBoard)
    }

    public static func currentNAToAdcRaw(_ currentNA: Double, board: BoardProfile) -> UInt16 {
        currentNAToAdcRaw(currentNA, range: board.defaultRange)
    }

    public static func currentNAToAdcRaw(_ currentNA: Double, range: ADCRange) -> UInt16 {
        let volts = -currentNA / 10.0
        let raw = (volts / range.voltsPerCode + 32768.0).rounded()
        let clamped = min(max(raw, 0.0), 65535.0)
        return UInt16(clamped)
    }

    /// AD5761RBRUZ (±10 V, Direct Binary):
    /// code_u16 = clamp(round((V + 10.0) / 20.0 * 65536.0), 0, 65535), 0x8000 = 0.000 V
    public static func dacVoltsToCode(_ volts: Double) -> UInt16 {
        let scaled = ((volts + 10.0) / 20.0 * 65536.0).rounded()
        let clamped = min(max(scaled, 0.0), 65535.0)
        return UInt16(clamped)
    }

    /// AD5761RBRUZ (±10 V, Direct Binary):
    /// V_dac = (double(code_u16) / 65536.0) * 20.0 - 10.0
    public static func dacCodeToVolts(_ codeU16: UInt16) -> Double {
        (Double(codeU16) / 65536.0) * 20.0 - 10.0
    }

    /// DB9 op-amp output stage reference voltages from DAC voltages:
    /// U12.3 = X - Z, U12.4 = -(Z + X), U12.2 = Y - Z, U12.1 = -(Z + Y), U13.1 = -Bias
    public static func db9DifferentialVoltages(
        xVolts: Double,
        yVolts: Double,
        zVolts: Double,
        biasVolts: Double
    ) -> DB9DifferentialVoltages {
        DB9DifferentialVoltages(
            xMinusZ: xVolts - zVolts,
            negZPlusX: -(zVolts + xVolts),
            yMinusZ: yVolts - zVolts,
            negZPlusY: -(zVolts + yVolts),
            negBias: -biasVolts
        )
    }

    /// Convenience helper from DAC 16-bit codes to DB9 differential voltages
    public static func db9DifferentialVoltages(
        xCode: UInt16,
        yCode: UInt16,
        zCode: UInt16,
        biasCode: UInt16
    ) -> DB9DifferentialVoltages {
        db9DifferentialVoltages(
            xVolts: dacCodeToVolts(xCode),
            yVolts: dacCodeToVolts(yCode),
            zVolts: dacCodeToVolts(zCode),
            biasVolts: dacCodeToVolts(biasCode)
        )
    }
}

// MARK: - Protocol Log & Telemetry History Types

public enum FrameDirection: String, Sendable {
    case tx = "TX"
    case rx = "RX"
}

public struct ProtocolLogEntry: Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let direction: FrameDirection
    public let typeRaw: UInt8
    public let seq: UInt8
    public let payloadLength: Int
    public let summary: String
    public let rawHex: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        direction: FrameDirection,
        typeRaw: UInt8,
        seq: UInt8,
        payloadLength: Int,
        summary: String,
        rawHex: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.direction = direction
        self.typeRaw = typeRaw
        self.seq = seq
        self.payloadLength = payloadLength
        self.summary = summary
        self.rawHex = rawHex
    }
}

public struct TelemetrySample: Identifiable, Sendable {
    public let id: UUID
    public let hostTime: Date
    public let relativeSeconds: Double
    public let event: TelemetryEvent

    public let scaleConfirmed: Bool
    public var valid: Bool { scaleConfirmed && event.adcValid }

    public static let csvHeader = "rel_sec,ts_ms,adc_raw,adc_volts,current_nA,dac_x,dac_y,dac_z,dac_bias,motor_pos,sys_state,board,group,adc_range_v,adc_flags,adc_valid,host_unix_s"

    public var csvRow: String {
        let e = event
        let scale = !scaleConfirmed || e.rangeError ? "" : String(e.adcRange.fullScaleVolts)
        let group = !scaleConfirmed || e.rangeError ? "" : e.adcRange.group(for: e.boardProfile)
        let values = valid ? String(format: "%.9f,%.8f", adcVolts, currentNA) : ","
        return String(format: "%.4f,%u,%u,%@,%u,%u,%u,%u,%d,%u,%@,%@,%@,%u,%d,%.6f",
                      relativeSeconds, e.tsMs, e.adcRaw, values, e.dacX, e.dacY, e.dacZ, e.dacBias,
                      e.motorPos, e.sysStateRaw, e.boardProfile.shortName, group, scale, e.adcFlags,
                      valid ? 1 : 0, hostTime.timeIntervalSince1970)
    }

    public var adcVolts: Double { event.adcVolts }
    public var currentNA: Double { event.currentNA }
    public var zVolts: Double { STMConversions.dacCodeToVolts(event.dacZ) }
    public var xVolts: Double { STMConversions.dacCodeToVolts(event.dacX) }
    public var yVolts: Double { STMConversions.dacCodeToVolts(event.dacY) }
    public var biasVolts: Double { STMConversions.dacCodeToVolts(event.dacBias) }

    public init(id: UUID = UUID(), hostTime: Date = Date(), relativeSeconds: Double, event: TelemetryEvent, scaleConfirmed: Bool = true) {
        self.scaleConfirmed = scaleConfirmed
        self.id = id
        self.hostTime = hostTime
        self.relativeSeconds = relativeSeconds
        self.event = event
    }
}
