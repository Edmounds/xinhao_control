import AppKit
import Foundation
import Observation
import PandaSTMCore
import UniformTypeIdentifiers

public enum SidebarTab: String, CaseIterable, Identifiable {
    case scanDashboard = "扫描"
    case selfTest = "自检"
    case unitTest = "单元测试"
    case ivSpectroscopy = "I-V 曲线"
    case logs = "日志"

    public var id: String { rawValue }
}

public enum UnitTestSubtab: String, CaseIterable, Identifiable {
    case stepper = "步进电机"
    case piezo = "压电与偏压"
    case adcMonitor = "ADC 监控"

    public var id: String { rawValue }
}

public enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case error(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var label: String {
        switch self {
        case .disconnected: return "未连接"
        case .connecting: return "连接中..."
        case .connected: return "已连接"
        case .error(let msg): return "异常: \(msg)"
        }
    }
}

public enum SystemReadiness: Equatable {
    case locked
    case testing
    case ready
    case failed(String)
}

@MainActor
@Observable
public final class STMStore {
    // MARK: - Navigation & Connection
    public var selectedTab: SidebarTab = .scanDashboard
    public var selectedUnitSubtab: UnitTestSubtab = .stepper

    public var availablePorts: [SerialPortDescriptor] = []
    public var selectedPortID: String = ""
    public var connectionState: ConnectionState = .disconnected

    public var firmwareInfo: PongEvent?
    public var lastRttMs: Double?
    public var telemetryRateHz: UInt16 = 50
    public var actualTelemetryHz: Double = 0
    public var lastAckSummary: String = "—"
    public var lastErrorMessage: String?

    // MARK: - Live Telemetry & Ring Buffer
    public private(set) var boardProfile: BoardProfile = .selfBoard
    public private(set) var isSwitchingBoard = false
    public var latestTelemetry: TelemetryEvent = .zero
    public var adcRange: ADCRange { latestTelemetry.adcRange }
    private(set) var pendingADCRange: ADCRange?
    private var pendingRangeSequence: UInt8?
    private var rangeAcknowledged = false
    private var telemetryWatchdog: Task<Void, Never>?
    private var pendingApproach: (sequence: UInt8, target: UInt16)?
    var scaleConfirmed: Bool { boardProfile == .panda || supportsRangeSelection }
    private var rangeTimeout: Task<Void, Never>?
    private var streamSequence: UInt8?
    private var streamConfirmed = false
    var hasLiveTelemetry: Bool {
        connectionState.isConnected && streamConfirmed && !isSwitchingBoard && lastTelemetryArrival != nil
    }
    var selfOnlyFirmware: Bool { firmwareInfo?.fixedBoard == .selfBoard }
    var pandaOnlyFirmware: Bool { firmwareInfo?.fixedBoard == .panda }
    var supportsRangeSelection: Bool { firmwareInfo?.supportsV11 == true && !pandaOnlyFirmware }
    var canSetADCRange: Bool {
        boardProfile == .selfBoard && supportsRangeSelection && canRunUnitTest &&
        !isScanning && !isIVRunning && !pidEnabled && !isJogging && !awaitingApproachLock &&
        pendingPID == nil && (latestTelemetry.sysState == .idle || latestTelemetry.sysState == .fault)
    }
    private var recording: ADCRecording?
    private(set) var recordingProgress: String?
    var isRecording: Bool { recording != nil }
    var canRecordADC: Bool {
        canRunUnitTest && firmwareInfo?.supportsV11 == true && latestTelemetry.adcValid && latestTelemetry.sysState == .idle &&
        latestTelemetry.waveMode == .off && !isScanning && !isIVRunning && !isJogging && !pidEnabled &&
        pendingPID == nil && pendingApproach == nil && !awaitingApproachLock
    }
    public var telemetryHistory: [TelemetrySample] = []
    public var waveformPaused: Bool = false
    public var monitorWindowSeconds: Double = 15.0

    // MARK: - Self-Test
    public private(set) var selfTestReport: SelfTestEvent?
    private(set) var reportedSelfTestMask: UInt8 = 0
    private(set) var selfTestPassed = false
    private(set) var adcSelfTestPassed = false
    public var isRunningSelfTest: Bool = false
    public var selfTestMaskADC: Bool = true
    public var selfTestMaskDAC: Bool = true
    public var selfTestMaskMotor: Bool = false

    public private(set) var readiness: SystemReadiness = .locked
    public var isSystemReady: Bool { readiness == .ready }
    var canRunUnitTest: Bool { hasLiveTelemetry && !isRecording && pendingADCRange == nil && !isRunningSelfTest }
    var canControlHardware: Bool { canRunUnitTest && isSystemReady && scaleConfirmed && latestTelemetry.adcValid }
    var canStartMeasurement: Bool {
        canControlHardware && !isScanning && !isIVRunning && !isJogging && !awaitingApproachLock &&
        pendingApproach == nil && pendingPID == nil &&
        (latestTelemetry.sysState == .idle || latestTelemetry.sysState == .constCurrent)
    }
    var canRunSelfTest: Bool { canRunUnitTest }

    public private(set) var systemLogs: [SystemLogEntry] = []

    // MARK: - Protocol Monitor
    public var protocolLog: [ProtocolLogEntry] = []
    public var logTelemetryFrames: Bool = false
    public var crcErrorCount: Int = 0
    public var invalidLengthCount: Int = 0

    // MARK: - Piezo & Bias Controls
    public var softVoltageLimit: Double = 10.0
    public var dacInputVolts: [DACChannel: Double] = [
        .x: 0.0,
        .y: 0.0,
        .z: 0.0,
        .bias: 0.0
    ]
    public var waveChannel: DACChannel = .z
    public var waveMode: WaveMode = .sine
    public var waveFrequencyHz: Double = 5.0
    public var waveAmplitudeV: Double = 2.0
    public var waveOffsetV: Double = 0.0

    // MARK: - Stepper Controls
    public var motorStepDelayUs: Double = 2000.0
    public var isJogging: Bool = false
    public var jogDirection: Int8 = 0

    // MARK: - Approach / PID / 2D Scan Controls
    public var approachTargetADC: Int = 33600
    public var approachStepInterval: Int = 1
    public var approachMaxSteps: Int = 5000

    public var pidKp: Float = 0.05
    public var pidKi: Float = 0.02
    public var pidKd: Float = 0.001
    public var pidTargetADC: Int = 33600
    public var pidEnabled: Bool = false

    public var scanX0: Int = 31768
    public var scanX1: Int = 33768
    public var scanXRes: Int = 64
    public var scanY0: Int = 31768
    public var scanY1: Int = 33768
    public var scanYRes: Int = 64
    public var scanSamplesPerPx: Int = 8

    public var scanZGrid: [UInt16] = Array(repeating: 0x8000, count: 64 * 64)
    public var scanADCGrid: [UInt16] = Array(repeating: 0x8000, count: 64 * 64)
    public var scanGridWidth: Int = 64
    public var scanGridHeight: Int = 64
    public var scanReceivedRows: Int = 0
    public var isScanning: Bool = false
    public var scanHasData: Bool = false
    public var scanRenderRevision: Int = 0
    public var selectedColormap: HeatmapColormap = .slateBlue

    // MARK: - I-V Spectroscopy
    public var ivBiasStartV: Double = -2.0
    public var ivBiasEndV: Double = 2.0
    public var ivBiasStepMV: Double = 50.0
    public var ivSamplesPerPt: Int = 8
    public var ivPoints: [IVPointRaw] = []
    public var isIVRunning: Bool = false
    var continuousIV = false

    // MARK: - Private Transport Plumbing
    private var transport: STMTransport?
    private var receiveTask: Task<Void, Never>?
    private var jogTimerTask: Task<Void, Never>?
    private let parser = StreamFrameParser()
    private var txSeq: UInt8 = 0
    private var pendingBoardSequence: UInt8?
    private var boardSwitchTimeout: Task<Void, Never>?
    private var deviceBoardProfile: BoardProfile?
    private var pendingPingSentAt: [UInt8: Date] = [:]
    private var lastTelemetryArrival: Date?
    private var telemetryWaitStart = Date()
    private var pendingSelfTest: (sequence: UInt8, mask: UInt8, acknowledged: Bool)?
    private var selfTestSendTask: Task<Void, Never>?
    private var selfTestTimeout: Task<Void, Never>?
    private var pendingPID: (sequence: UInt8, enabled: Bool)?
    private var awaitingApproachLock = false
    private var scanNextColumn = 0
    private var pendingZCount = 0
    private(set) var scanComplete = false
    private var ivExpectedCount = 0
    private var sawScanActivity = false
    private var sawIVActivity = false

    public init() {
        log(.info, category: "APP", "PandaSTM 启动")
        refreshPorts()
        for arg in CommandLine.arguments {
            if arg == "--tab=scan" { selectedTab = .scanDashboard }
            else if arg == "--tab=selftest" { selectedTab = .selfTest }
            else if arg == "--tab=stepper" { selectedTab = .unitTest; selectedUnitSubtab = .stepper }
            else if arg == "--tab=piezo" { selectedTab = .unitTest; selectedUnitSubtab = .piezo }
            else if arg == "--tab=adc" { selectedTab = .unitTest; selectedUnitSubtab = .adcMonitor }
            else if arg == "--tab=logs" { selectedTab = .logs }
            else if arg == "--tab=iv" { selectedTab = .ivSpectroscopy }
            else if arg == "--board=panda" { selectBoardProfile(.panda) }
            else if arg == "--board=self" { selectBoardProfile(.selfBoard) }
        }
    }

    public func selectBoardProfile(_ profile: BoardProfile) {
        guard profile != boardProfile, !isRecording, !isSwitchingBoard, pendingADCRange == nil else { return }
        if let fixed = firmwareInfo?.fixedBoard, profile != fixed {
            reportError(pandaOnlyFirmware ? "当前为小熊猫 H1 专用固件，不能切到自制板 H2。" :
                        "当前为自制板 H2 专用固件，不能切到小熊猫 H1 线束。")
            return
        }
        if connectionState.isConnected && (isRunningSelfTest || isJogging || isScanning || isIVRunning ||
            pidEnabled || awaitingApproachLock || (latestTelemetry.sysState != .idle && latestTelemetry.sysState != .fault)) {
            reportError("请先停止当前任务再切换板型。")
            return
        }
        updateBoardProfile(profile)
        log(.info, category: "BOARD", "切换主板 → \(profile.shortName)")
        if connectionState.isConnected {
            isSwitchingBoard = true
            Task { await sendCommand(.setBoard(profile)) }
        }
    }

    private func updateBoardProfile(_ profile: BoardProfile) {
        boardProfile = profile
        latestTelemetry = .zero(for: profile)
        telemetryHistory.removeAll()
        lastTelemetryArrival = nil
        telemetryWaitStart = Date()
        actualTelemetryHz = 0
        selfTestReport = nil
        reportedSelfTestMask = 0
        selfTestPassed = false
        adcSelfTestPassed = false
        lockSystem()
        stopJog(sendStopCommand: false)
        pidEnabled = false
        isScanning = false
        scanHasData = false
        scanReceivedRows = 0
        scanComplete = false
        scanRenderRevision &+= 1
        ivPendingPoints.removeAll()
        ivPoints.removeAll()
        isIVRunning = false
    }

    func selectADCRange(_ range: ADCRange) {
        guard canSetADCRange, range != adcRange || latestTelemetry.rangeError || latestTelemetry.adcTestFailed else { return }
        pendingADCRange = range
        lockSystem()
        Task {
            guard pendingADCRange == range else { return }
            await sendCommand(.setADCRange(range))
        }
    }

    private func finishRangeSwitch(error: String? = nil) {
        rangeTimeout?.cancel()
        rangeTimeout = nil
        pendingRangeSequence = nil
        rangeAcknowledged = false
        pendingADCRange = nil
        if let error { reportError(error) }
    }

    private func reportError(_ message: String) {
        lastErrorMessage = message
        log(.error, category: "APP", message)
    }

    private func finishBoardSwitch() {
        boardSwitchTimeout?.cancel()
        boardSwitchTimeout = nil
        pendingBoardSequence = nil
        isSwitchingBoard = false
    }

    // MARK: - Port Discovery & Connection

    public func refreshPorts() {
        let ports = SerialPortDiscovery.availablePorts()
        availablePorts = ports
        if !ports.contains(where: { $0.id == selectedPortID }) {
            selectedPortID = ports.first(where: { $0.isUSBModem })?.id ?? ports.first?.id ?? ""
        }
    }

    public func toggleConnection() {
        if connectionState.isConnected || connectionState == .connecting {
            Task { await disconnect() }
        } else {
            Task { await connect() }
        }
    }

    public func connect(using injected: STMTransport? = nil) async {
        await disconnect()
        let newTransport: STMTransport
        if let injected {
            newTransport = injected
        } else if let descriptor = availablePorts.first(where: { $0.id == selectedPortID }) {
            newTransport = SerialTransport(portPath: descriptor.path)
        } else {
            connectionState = .error("未检测到串口设备")
            lastErrorMessage = "未检测到串口设备"
            log(.error, category: "USB", "未检测到串口设备")
            return
        }

        connectionState = .connecting
        lastErrorMessage = nil
        parser.reset()
        parser.resetCounters()
        crcErrorCount = 0
        invalidLengthCount = 0

        transport = newTransport

        do {
            let byteStream = try await newTransport.connect()
            guard transport === newTransport else { return }
            updateBoardProfile(boardProfile)
            // Resolve the pinout before sending any board-specific commands.
            isSwitchingBoard = true
            connectionState = .connected
            telemetryWaitStart = Date()
            telemetryWatchdog = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled, let self else { return }
                    if Date().timeIntervalSince(self.lastTelemetryArrival ?? self.telemetryWaitStart) > 3 {
                        self.reportError("超过 3 秒未收到遥测，已请求停止并断开。请核实硬件状态。")
                        await self.disconnect()
                        return
                    }
                }
            }
            log(.info, category: "USB", "串口已连接 \(newTransport.portName)")
            receiveTask = Task { [weak self] in
                do {
                    for try await chunk in byteStream {
                        guard !Task.isCancelled else { return }
                        self?.handleIncomingBytes(chunk)
                    }
                    if !Task.isCancelled {
                        self?.handleStreamEnded()
                    }
                } catch {
                    if !Task.isCancelled {
                        self?.handleStreamEnded(error: error.localizedDescription)
                    }
                }
            }

            await sendCommand(.ping)
        } catch {
            guard transport === newTransport else { return }
            connectionState = .error(error.localizedDescription)
            lastErrorMessage = error.localizedDescription
            log(.error, category: "USB", error.localizedDescription)
            transport = nil
        }
    }

    private func startSession(_ pong: PongEvent) {
        guard let active = transport else { return }
        if let fixed = pong.fixedBoard, fixed != boardProfile {
            updateBoardProfile(fixed)
        }
        let needsBoardSync = pong.fixedBoard == nil && boardProfile == .panda
        if !needsBoardSync { finishBoardSwitch() }
        Task {
            guard transport === active else { return }
            if needsBoardSync { await sendCommand(.setBoard(.panda)) }
            guard transport === active else { return }
            await sendCommand(.setStream(enable: true, rateHz: telemetryRateHz))
        }
    }

    public func disconnect() async {
        let active = transport
        if connectionState.isConnected {
            isIVRunning = false
            stopJog(sendStopCommand: false)
            lockSystem()
            await sendCommand(.stop)
            guard transport === active else { return }
        }
        endSession()
        if let active {
            log(.debug, category: "USB", "遥测已停止")
            log(.info, category: "USB", "串口已断开 \(active.portName)")
            await active.disconnect()
        }
    }

    private func endSession() {
        stopADCRecording()
        telemetryWatchdog?.cancel()
        telemetryWatchdog = nil
        finishBoardSwitch()
        finishRangeSwitch()
        streamSequence = nil
        streamConfirmed = false
        firmwareInfo = nil
        lastRttMs = nil
        deviceBoardProfile = nil
        stopJog(sendStopCommand: false)
        receiveTask?.cancel()
        receiveTask = nil
        transport = nil
        connectionState = .disconnected
        pendingPingSentAt.removeAll()
        lastTelemetryArrival = nil
        isScanning = false
        isIVRunning = false
        pidEnabled = false
        lockSystem()
        actualTelemetryHz = 0
    }

    // MARK: - High-Level Commands

    public func emergencyStop() {
        stopADCRecording()
        log(.info, category: "ENGINE", "请求停止 (STOP)，控制已锁定")
        awaitingApproachLock = false
        pendingPID = nil
        lockSystem()
        stopJog()
        isScanning = false
        isIVRunning = false
        pidEnabled = false
        if connectionState.isConnected {
            Task {
                await sendCommand(.stop)
            }
        }
    }

    public func resetController() {
        guard connectionState.isConnected, !isRecording else { return }
        log(.info, category: "ENGINE", "RESET")
        lockSystem()
        stopJog()
        isScanning = false
        isIVRunning = false
        pidEnabled = false
        dacInputVolts = [.x: 0.0, .y: 0.0, .z: 0.0, .bias: 0.0]
        Task {
            await sendCommand(.reset)
            await sendCommand(.setStream(enable: true, rateHz: telemetryRateHz))
        }
    }

    public func pingDevice() {
        Task { await sendCommand(.ping) }
    }

    public func setStreamRate(_ hz: UInt16) {
        guard !isRecording else { return }
        let clamped = min(max(hz, 1), 100)
        telemetryRateHz = clamped
        if connectionState.isConnected {
            Task { await sendCommand(.setStream(enable: true, rateHz: clamped)) }
        }
    }

    private var selectedSelfTestMask: UInt8 {
        var mask: UInt8 = 0
        if selfTestMaskADC { mask |= 0x01 }
        if selfTestMaskDAC { mask |= 0x02 }
        if selfTestMaskMotor { mask |= 0x04 }
        return mask == 0x07 ? 0xFF : mask
    }

    public func startSystem() {
        guard canRunSelfTest, !isSystemReady else { return }
        log(.info, category: "SELF-TEST", "开始启动自检流程...")
        guard scaleConfirmed else {
            reportError("当前固件无法确认 ADC 量程，正式控制需要 v1.1 或更新固件。")
            return
        }
        guard selfTestMaskADC else {
            reportError("启动控制需要 ADC 自检。请在自检页勾选 ADC。")
            return
        }
        readiness = .testing
        runSelfTest()
    }

    public func runSelfTest() {
        guard canRunSelfTest else { return }
        let mask = selectedSelfTestMask
        guard mask != 0 else {
            if readiness == .testing { failSelfTest("请至少选择一个自检项目") }
            return
        }
        isRunningSelfTest = true
        selfTestReport = nil
        selfTestSendTask = Task {
            guard !Task.isCancelled else { return }
            if latestTelemetry.waveMode != .off || latestTelemetry.sysState == .waveRunning {
                await sendCommand(.stop)
            }
            guard !Task.isCancelled else { return }
            await sendCommand(.selfTest(mask: mask))
        }
    }

    private func finishSelfTest() {
        selfTestSendTask?.cancel()
        selfTestSendTask = nil
        selfTestTimeout?.cancel()
        selfTestTimeout = nil
        pendingSelfTest = nil
        isRunningSelfTest = false
    }

    private func lockSystem() {
        finishSelfTest()
        readiness = .locked
        pendingApproach = nil
        awaitingApproachLock = false
        pendingPID = nil
    }

    private func failSelfTest(_ reason: String) {
        finishSelfTest()
        if readiness == .testing || isSystemReady {
            readiness = .failed(reason)
            log(.error, category: "SELF-TEST", "启动自检未通过: \(reason)，请检查接线或硬件")
        } else {
            log(.error, category: "SELF-TEST", reason)
        }
    }

    private func recordSelfTest(_ report: SelfTestEvent, mask: UInt8) {
        var failures: [String] = []
        if mask & 0x01 != 0 {
            if boardProfile == .panda {
                // The firmware mirrors BUSY success in both ADC pass bits.
                if !report.adcSpiOk || !report.adcAvddOk { failures.append("ADC BUSY") }
                if pandaOnlyFirmware && (report.adcIdRb != 0x2326 || report.adcRvsLow != 1 || report.adcRvsHigh != 1) {
                    failures.append("小熊猫 H1 转换时序或驱动标识异常")
                }
            } else {
                if !report.adcSpiOk { failures.append("ADC SPI") }
                if report.adcSpiOk && !report.adcAvddOk { failures.append("ADC AVDD") }
            }
            if report.adcSampleRaw == 0 || report.adcSampleRaw == .max { failures.append("ADC 端点码") }
        }
        adcSelfTestPassed = mask & 0x01 != 0 && failures.isEmpty
        if mask & 0x02 != 0, !report.dacOk || report.dacInitOk == 0 { failures.append("DAC") }
        if mask & 0x04 != 0, !report.motorOk || report.motorTestOk == 0 { failures.append("Motor") }

        reportedSelfTestMask = mask
        selfTestPassed = failures.isEmpty
        if !selfTestPassed {
            failSelfTest(failures.joined(separator: "、"))
        } else {
            finishSelfTest()
            if readiness == .testing {
                readiness = .ready
                log(.info, category: "SELF-TEST", "已选自检项目通过，正式控制已解锁。请另行核实模拟输出和运动方向。")
            } else {
                log(.info, category: "SELF-TEST", "所选项目自检通过")
            }
        }
    }

    // MARK: - DAC & Wave Generator

    public func setDACVoltage(_ volts: Double, channel: DACChannel) {
        guard canRunUnitTest, volts.isFinite else { return }
        let clamped = min(max(volts, -softVoltageLimit), softVoltageLimit)
        dacInputVolts[channel] = clamped
        let code = STMConversions.dacVoltsToCode(clamped)
        Task {
            await sendCommand(.dacSetOne(channel: channel, code: code))
        }
    }

    public func zeroDACChannel(_ channel: DACChannel) {
        setDACVoltage(0.0, channel: channel)
    }

    public func zeroAllDACs() {
        guard canRunUnitTest else { return }
        for ch in DACChannel.allCases {
            dacInputVolts[ch] = 0.0
        }
        Task {
            await sendCommand(.dacSetAll(x: 0x8000, y: 0x8000, z: 0x8000, bias: 0x8000))
        }
    }

    public func startWaveGenerator() {
        guard canRunUnitTest else { return }
        guard (0.01...50).contains(waveFrequencyHz), waveAmplitudeV >= 0,
              abs(waveOffsetV) + waveAmplitudeV <= min(softVoltageLimit, 10.0) else {
            reportError("波形频率应为 0.01–50 Hz，幅值与偏置绝对值之和不能超过限幅。")
            return
        }
        let freqCHz = UInt16((waveFrequencyHz * 100.0).rounded())
        let maxAmpV = min(softVoltageLimit, 10.0)
        let ampMV = Int16((waveAmplitudeV * 1000.0).rounded())
        let offMV = Int16((waveOffsetV * 1000.0).rounded())
        guard Int(ampMV) + abs(Int(offMV)) <= Int(maxAmpV * 1000) else {
            reportError("按毫伏取整后波形超出限幅。")
            return
        }
        Task {
            await sendCommand(.dacWaveCfg(
                channel: waveChannel,
                mode: waveMode,
                freqCHz: freqCHz,
                ampMV: ampMV,
                offsetMV: offMV
            ))
        }
    }

    public func stopWaveGenerator() {
        Task {
            await sendCommand(.dacWaveCfg(
                channel: waveChannel,
                mode: .off,
                freqCHz: 100,
                ampMV: 0,
                offsetMV: 0
            ))
        }
    }

    // MARK: - Stepper Motor

    public func moveMotor(steps: Int32) {
        guard canRunUnitTest else { return }
        let delay = UInt16(min(max(motorStepDelayUs.rounded(), 900.0), Double(UInt16.max)))
        Task {
            await sendCommand(.motorMove(steps: steps, stepDelayUs: delay))
        }
    }

    public func zeroMotorPosition() {
        guard canRunUnitTest else { return }
        Task { await sendCommand(.motorZero) }
    }

    public func startJog(direction: Int8) {
        guard direction == -1 || direction == 1 else {
            stopJog()
            return
        }
        guard canRunUnitTest else { return }
        if isJogging && jogDirection == direction { return }
        stopJog(sendStopCommand: false)

        log(.info, category: "ENGINE", "电机点动方向 \(direction)")
        isJogging = true
        jogDirection = direction
        let delay = UInt16(min(max(motorStepDelayUs.rounded(), 900.0), Double(UInt16.max)))

        Task {
            guard isJogging, jogDirection == direction else { return }
            await sendCommand(.motorJog(dir: direction, stepDelayUs: delay))
        }

        // Send 200 ms heartbeat while pressed so MCU 600 ms watchdog stays fed
        jogTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { break }
                guard let self, self.isJogging else { break }
                let d = UInt16(min(max(self.motorStepDelayUs.rounded(), 900.0), Double(UInt16.max)))
                await self.sendCommand(.motorJog(dir: direction, stepDelayUs: d))
            }
        }
    }

    public func stopJog(sendStopCommand: Bool = true) {
        jogTimerTask?.cancel()
        jogTimerTask = nil
        let wasJogging = isJogging
        isJogging = false
        jogDirection = 0
        if sendStopCommand && wasJogging {
            let delay = UInt16(min(max(motorStepDelayUs.rounded(), 900.0), Double(UInt16.max)))
            Task {
                await sendCommand(.motorJog(dir: 0, stepDelayUs: delay))
            }
        }
    }

    // MARK: - Approach, PID, 2D Scan, I-V

    private func feedbackTarget(_ raw: Int, gains: PIDGains) -> UInt16? {
        guard latestTelemetry.dacBias != 0x8000 else {
            reportError("偏压为零。请在压电与偏压页设置并核实偏压，再开启反馈。")
            return nil
        }
        guard let target = UInt16(exactly: raw), target != 0, target != .max,
              target != 0x8000, gains.isValid else {
            reportError("目标码不能取端点或零电流。PID 增益须有限、非负且不能全为零。")
            return nil
        }
        return target
    }

    public func startApproach() {
        guard canStartMeasurement, !pidEnabled else { return }
        guard firmwareInfo?.supportsV11 == true else {
            reportError("自动逼近需要 v1.1 固件，以便下发本次 PID 参数。")
            return
        }
        let gains = PIDGains(kp: pidKp, ki: pidKi, kd: pidKd)
        guard let target = feedbackTarget(approachTargetADC, gains: gains) else { return }
        guard let interval = UInt16(exactly: approachStepInterval), interval > 0,
              let maxSteps = UInt32(exactly: approachMaxSteps), maxSteps > 0 else {
            reportError("每轮半步数或最大步数超出范围")
            return
        }
        Task {
            guard canStartMeasurement, !pidEnabled else { return }
            await sendCommand(.approachStart(targetADC: target, stepInterval: interval, maxSteps: maxSteps, gains: gains))
        }
    }

    public func applyPID(enable: Bool) {
        guard !enable || canStartMeasurement else { return }
        let gains = PIDGains(kp: pidKp, ki: pidKi, kd: pidKd)
        guard !enable || feedbackTarget(pidTargetADC, gains: gains) != nil else { return }
        let target = UInt16(clamping: pidTargetADC)
        Task {
            await sendCommand(.pidCfg(kp: gains.kp, ki: gains.ki, kd: gains.kd, targetADC: target, enable: enable))
        }
    }

    public func startScan() {
        guard canStartMeasurement else { return }
        guard [scanX0, scanX1, scanY0, scanY1].allSatisfy({ (0...65535).contains($0) }),
              (2...512).contains(scanXRes), (2...512).contains(scanYRes), (1...1000).contains(scanSamplesPerPx) else {
            reportError("扫描码应为 0–65535，分辨率应为 2–512，每像素采样应为 1–1000。")
            return
        }
        let x0 = UInt16(scanX0)
        let x1 = UInt16(scanX1)
        let xRes = UInt16(scanXRes)
        let y0 = UInt16(scanY0)
        let y1 = UInt16(scanY1)
        let yRes = UInt16(scanYRes)
        let spp = UInt16(scanSamplesPerPx)

        // The controller scans X rows, each with Y columns.
        scanGridWidth = Int(yRes)
        scanGridHeight = Int(xRes)
        scanZGrid = Array(repeating: 0x8000, count: scanGridWidth * scanGridHeight)
        scanADCGrid = Array(repeating: 0x8000, count: scanGridWidth * scanGridHeight)
        scanReceivedRows = 0
        scanNextColumn = 0
        pendingZCount = 0
        scanComplete = false
        scanHasData = true
        sawScanActivity = false
        isScanning = true
        scanRenderRevision &+= 1

        Task {
            await sendCommand(.scanStart(
                x0: x0, x1: x1, xRes: xRes,
                y0: y0, y1: y1, yRes: yRes,
                samplesPerPx: spp
            ))
        }
    }

    private var ivPendingPoints: [IVPointRaw] = []

    public func startIVScan() {
        guard canStartMeasurement else { return }
        ivPendingPoints.removeAll()
        isIVRunning = true
        sendNextIVSweep()
    }

    public func stopIVScan() {
        guard isIVRunning else { return }
        isIVRunning = false
        ivPendingPoints.removeAll()
        emergencyStop()
    }

    private func sendNextIVSweep() {
        guard isIVRunning, canControlHardware else {
            isIVRunning = false
            return
        }
        guard abs(ivBiasStartV) <= softVoltageLimit, abs(ivBiasEndV) <= softVoltageLimit,
              (0.001...20000).contains(ivBiasStepMV), (1...1000).contains(ivSamplesPerPt) else {
            isIVRunning = false
            reportError("请核对 I–V 偏压限幅、步进 0.001–20000 mV、每点采样 1–1000 次")
            return
        }
        sawIVActivity = false
        let startCode = STMConversions.dacVoltsToCode(ivBiasStartV)
        let endCode = STMConversions.dacVoltsToCode(ivBiasEndV)
        let stepVolts = ivBiasStepMV / 1000.0
        let stepCodes = UInt16(clamping: max(1, Int((stepVolts / 20.0 * 65536.0).rounded())))
        ivExpectedCount = 1 + (abs(Int(endCode) - Int(startCode)) + Int(stepCodes) - 1) / Int(stepCodes)
        guard ivExpectedCount <= Int(UInt16.max) else {
            isIVRunning = false
            reportError("I–V 采样点数超出协议上限，请增大步进。")
            return
        }
        let spp = UInt16(ivSamplesPerPt)

        Task {
            await sendCommand(.ivStart(
                biasStart: startCode,
                biasEnd: endCode,
                biasStep: stepCodes,
                samplesPerPt: spp
            ))
        }
    }

    // MARK: - Data Clearing & Exports

    public func log(_ level: LogLevel, category: String, _ message: String) {
        systemLogs.append(SystemLogEntry(
            id: UUID(), timestamp: Date(), level: level, category: category, message: message
        ))
        if systemLogs.count > 1000 {
            systemLogs.removeFirst(systemLogs.count - 1000)
        }
    }

    public func clearSystemLogs() {
        systemLogs.removeAll()
    }

    public func exportSystemLogs() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "log") ?? .plainText, .plainText]
        panel.nameFieldStringValue = "panda_stm_\(timestampFileTag()).log"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let contents = systemLogs.map {
            "[\($0.clockTime)] \($0.level.rawValue) [\($0.category)] \($0.message)"
        }.joined(separator: "\n")
        do {
            try (contents + "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            log(.error, category: "APP", "日志导出失败: \(error.localizedDescription)")
        }
    }

    func chooseADCRecordingFolder() {
        guard canRecordADC else { return }
        let snapshot = latestTelemetry
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "开始 5 次采集"
        guard panel.runModal() == .OK, let url = panel.url, canRecordADC,
              latestTelemetry.boardProfile == snapshot.boardProfile, adcRange == snapshot.adcRange else { return }
        let group = adcRange.group(for: boardProfile)
        startADCRecording(in: url.appendingPathComponent("STM_\(group)_\(timestampFileTag())"))
    }

    func startADCRecording(in directory: URL) {
        guard canRecordADC, let firmwareInfo else { return }
        do {
            recording = try ADCRecording(directory: directory, initial: latestTelemetry,
                                         firmware: firmwareInfo, hz: telemetryRateHz)
            recordingProgress = recording?.progress
            log(.info, category: "ADC", "开始分组采集 \(directory.path)")
        } catch { reportError(error.localizedDescription) }
    }

    func stopADCRecording() {
        guard let recording else { return }
        self.recording = nil
        recordingProgress = nil
        do { try recording.close() } catch { reportError(error.localizedDescription) }
        log(.info, category: "ADC", "采集已中止，未完成的文件保留 partial 标记。\(recording.directory.path)")
    }

    private func recordADC(_ event: TelemetryEvent) {
        guard let recording else { return }
        do {
            if try recording.receive(event, host: Date()) {
                self.recording = nil
                recordingProgress = nil
                log(.info, category: "ADC", "5 次采集完成 \(recording.directory.path)")
            } else if recordingProgress != recording.progress {
                recordingProgress = recording.progress
            }
        } catch {
            stopADCRecording()
            reportError("ADC 采集中止 · " + error.localizedDescription)
        }
    }

    public func clearTelemetryHistory() {
        telemetryHistory.removeAll()
    }

    public func clearProtocolLog() {
        protocolLog.removeAll()
    }

    public func exportTelemetryCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        let samples = telemetryHistory
        guard let first = samples.first?.event else { return }
        let group = samples.first?.scaleConfirmed != true || first.rangeError ? "unknown" : first.adcRange.group(for: first.boardProfile)
        panel.nameFieldStringValue = "\(first.boardProfile.shortName)_\(group)_telemetry_\(timestampFileTag()).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let csv = ([TelemetrySample.csvHeader] + samples.map(\.csvRow)).joined(separator: "\n") + "\n"
        do { try csv.write(to: url, atomically: true, encoding: .utf8) }
        catch { reportError("遥测导出失败 \(error.localizedDescription)") }
    }

    public func exportScanData() {
        guard scanComplete else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "选择导出目录"
        guard panel.runModal() == .OK, let dir = panel.url else { return }

        guard scanComplete else { return }
        let tag = "\(boardProfile.shortName)_\(adcRange.group(for: boardProfile))_\(adcRange.fullScaleVolts)V_\(timestampFileTag())"
        // Export PNGs
        if let zImg = selectedColormap.makeCGImage(values: scanZGrid, width: scanGridWidth, height: scanGridHeight) {
            try? HeatmapColormap.savePNG(zImg, to: dir.appendingPathComponent("scan_z_\(tag).png"))
        }
        if let adcImg = selectedColormap.makeCGImage(values: scanADCGrid, width: scanGridWidth, height: scanGridHeight) {
            try? HeatmapColormap.savePNG(adcImg, to: dir.appendingPathComponent("scan_adc_\(tag).png"))
        }

        // Export CSV matrices
        try? matrixCSV(scanZGrid, width: scanGridWidth, height: scanGridHeight)
            .write(to: dir.appendingPathComponent("scan_z_\(tag).csv"), atomically: true, encoding: .utf8)
        try? matrixCSV(scanADCGrid, width: scanGridWidth, height: scanGridHeight)
            .write(to: dir.appendingPathComponent("scan_adc_\(tag).csv"), atomically: true, encoding: .utf8)
    }

    public func exportIVCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        let points = ivPoints
        let range = adcRange
        let board = boardProfile
        let group = range.group(for: board)
        panel.nameFieldStringValue = "\(board.shortName)_\(group)_iv_\(timestampFileTag()).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var csv = "bias_code,bias_volts,adc_raw,adc_volts,current_nA,board,group,adc_range_v,db9_bias_ideal_v\n"
        for pt in points {
            csv += String(format: "%u,%.9f,%u,%.9f,%.8f,%@,%@,%.3f,%.9f\n",
                          pt.biasCode, pt.biasVolts, pt.adcRaw, pt.adcVolts(range: range), pt.currentNA(range: range),
                          board.shortName, group, range.fullScaleVolts, -pt.biasVolts)
        }
        do { try csv.write(to: url, atomically: true, encoding: .utf8) }
        catch { reportError("I–V 导出失败 \(error.localizedDescription)") }
    }

    public func selfTestMarkdownReport() -> String {
        let fw = firmwareInfo?.firmwareVersionString ?? "未知"
        let rtt = lastRttMs.map { String(format: "%.2f ms", $0) } ?? "—"
        let port = selectedPortID.isEmpty ? "未连接" : selectedPortID
        guard let st = selfTestReport else {
            return "# PandaSTM 系统自检报告\n\n- 连接端口: `\(port)`\n- 固件版本: `\(fw)`\n- 主板: `\(boardProfile.shortName)`\n- RTT 延迟: `\(rtt)`\n- 硬件自检: 尚未执行\n"
        }
        let sampleV = STMConversions.adcRawToVolts(st.adcSampleRaw, range: adcRange)
        let sampleI = STMConversions.adcVoltsToCurrentNA(sampleV)
        let sampleText = scaleConfirmed && adcSelfTestPassed
            ? String(format: "%.4f V / %.3f nA", sampleV, sampleI) : "无效或未确认量程"
        let adcRows: String
        if boardProfile == .panda {
            adcRows = """
            | LTC2326-16 转换 | \(adcSelfTestPassed ? "PASS" : "FAIL") | BUSY (触发/就绪) = \(st.adcRvsLow)/\(st.adcRvsHigh)，驱动标识 `0x\(String(format: "%04X", st.adcIdRb))` |
            | 采样读数 | | `0x\(String(format: "%04X", st.adcSampleRaw))` (\(sampleText)) |
            """
        } else {
            adcRows = """
            | ADS8685 SPI | \(st.adcSpiOk ? "PASS" : "FAIL") | `地址寄存器测试值 = 0x\(String(format: "%04X", st.adcIdRb))`, `RVS(CS=0/1) = \(st.adcRvsLow)/\(st.adcRvsHigh)` |
            | ADS8685 AVDD | \(st.adcAvddOk ? "PASS" : "FAIL") | `Alarm Reg = 0x\(String(format: "%04X", st.adcAlarmReg))`, Sample = `0x\(String(format: "%04X", st.adcSampleRaw))` (\(sampleText)) |
            """
        }
        let dacStatus = reportedSelfTestMask & 0x02 == 0 ? "SKIP" : (st.dacOk && st.dacInitOk != 0 ? "PASS" : "FAIL")
        let motorStatus = reportedSelfTestMask & 0x04 == 0 ? "SKIP" : (st.motorOk && st.motorTestOk != 0 ? "PASS" : "FAIL")
        let adcStatus = reportedSelfTestMask & 0x01 == 0 ? "| ADC | SKIP | |" : adcRows
        return """
        # PandaSTM 系统自检报告

        - **连接通道**: `\(port)`
        - **固件版本**: `\(fw)`
        - **主板** `\(boardProfile.shortName)`
        - **ADC 量程** \(scaleConfirmed && st.adcSpiOk ? adcRange.label : "未确认")
        - **USB CDC RTT 延迟**: `\(rtt)`
        - **总结果**: \(selfTestPassed ? "PASS" : "FAIL") (`pass_mask = 0x\(String(format: "%02X", st.passMask))`)

        | 子系统 | 状态 | 寄存器 / 诊断详情 |
        |---|---|---|
        \(adcStatus)
        | 4× AD5761 DAC 初始化命令 | \(dacStatus) | `dac_init_ok = 0x\(String(format: "%02X", st.dacInitOk))` |
        | ULN2003 步进电机 | \(motorStatus) | `motor_test_ok = \(st.motorTestOk)` (仅核对软件步数) |
        """
    }

    // MARK: - Core TX / RX

    private func sendCommand(_ command: STMCommand) async {
        guard let transport, connectionState.isConnected else { return }
        switch command {
        case .setBoard(let profile):
            guard firmwareInfo != nil, firmwareInfo?.fixedBoard == nil,
                  isSwitchingBoard, boardProfile == profile else { return }
        case .setADCRange(let range):
            guard supportsRangeSelection, boardProfile == .selfBoard, pendingADCRange == range else { return }
        case .setStream, .reset:
            guard firmwareInfo != nil else { return }
        case .dacSetOne, .dacSetAll, .motorMove, .motorZero:
            guard canRunUnitTest else { return }
        case .motorJog(let direction, _):
            guard direction == 0 || canRunUnitTest else { return }
        case .dacWaveCfg(_, let mode, _, _, _):
            guard mode == .off || canRunUnitTest else { return }
        case .approachStart, .scanStart, .ivStart:
            guard canControlHardware else { return }
        case .pidCfg(_, _, _, _, let enable):
            guard !enable || canControlHardware else { return }
        default:
            break
        }
        let seq = txSeq
        txSeq &+= 1
        do {
            let frameData = try ProtocolCodec.encodeCommand(command, seq: seq)
            if case .ping = command {
                pendingPingSentAt[seq] = Date()
            }
            if case .setStream = command {
                streamSequence = seq
                streamConfirmed = false
            }
            if case .setADCRange = command {
                pendingRangeSequence = seq
                rangeTimeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled, let self else { return }
                    self.finishRangeSwitch(error: "量程未得到固件和遥测确认，请检查连接。")
                }
            }
            if case .setBoard = command {
                pendingBoardSequence = seq
                boardSwitchTimeout?.cancel()
                boardSwitchTimeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled, let self else { return }
                    self.failBoardSwitch("主板切换超时")
                }
            }
            if case .selfTest(let mask) = command {
                pendingSelfTest = (seq, mask, false)
                selfTestTimeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled, let self else { return }
                    self.failSelfTest("等待自检报告超时")
                }
            }
            if case .approachStart(let target, _, _, _) = command {
                pendingApproach = (seq, target)
            }
            if case .pidCfg(_, _, _, _, let enable) = command {
                pendingPID = (seq, enable)
            }
            logCommand(command, sequence: seq)
            appendLog(ProtocolLogEntry(
                direction: .tx,
                typeRaw: command.messageType.rawValue,
                seq: seq,
                payloadLength: max(0, frameData.count - 7),
                summary: command.summaryDescription,
                rawHex: ProtocolCodec.hexString(frameData)
            ))
            try await transport.send(frameData)
        } catch {
            guard self.transport === transport else { return }
            log(.error, category: "USB", error.localizedDescription)
            if case .selfTest = command, pendingSelfTest?.sequence == seq {
                failSelfTest(error.localizedDescription)
            }
            if case .approachStart = command, pendingApproach?.sequence == seq { pendingApproach = nil }
            if case .pidCfg = command, pendingPID?.sequence == seq { pendingPID = nil }
            if case .setADCRange = command, pendingRangeSequence == seq {
                finishRangeSwitch(error: error.localizedDescription)
            }
            if case .scanStart = command { isScanning = false; scanHasData = false }
            if case .ivStart = command { isIVRunning = false }
            if case .setBoard = command, pendingBoardSequence == seq {
                failBoardSwitch(error.localizedDescription)
            } else {
                lastErrorMessage = error.localizedDescription
            }
        }
    }

    private func logCommand(_ command: STMCommand, sequence: UInt8) {
        log(.debug, category: "PROTO", "TX #\(sequence) \(command.summaryDescription)")
        switch command {
        case .setStream(let enable, let rate):
            log(.debug, category: "USB", enable ? "开启遥测 \(rate) Hz" : "关闭遥测")
        case .motorMove, .dacWaveCfg, .approachStart, .pidCfg, .scanStart, .ivStart:
            log(.info, category: "ENGINE", command.summaryDescription)
        default:
            break
        }
    }

    private func failBoardSwitch(_ message: String) {
        let previous = deviceBoardProfile ?? .selfBoard
        if previous != boardProfile {
            updateBoardProfile(previous)
        }
        lastErrorMessage = message
        log(.error, category: "BOARD", message)
        finishBoardSwitch()
    }

    private func handleIncomingBytes(_ chunk: Data) {
        let frames = parser.feed(chunk)
        let newCRCErrors = parser.crcErrorCount - crcErrorCount
        if newCRCErrors > 0 {
            log(.error, category: "PROTO", "接收帧 CRC 错误 +\(newCRCErrors)")
        }
        crcErrorCount = parser.crcErrorCount
        invalidLengthCount = parser.invalidLengthCount

        for frame in frames {
            do {
                let event = try ProtocolCodec.decodeEvent(from: frame)
                handleDecodedEvent(event, frame: frame)
            } catch {
                log(.error, category: "PROTO", "RX #\(frame.seq) 解码失败: \(error)")
                appendLog(ProtocolLogEntry(
                    direction: .rx,
                    typeRaw: frame.typeRaw,
                    seq: frame.seq,
                    payloadLength: frame.payload.count,
                    summary: "DECODE_ERR: \(error)",
                    rawHex: ProtocolCodec.hexString(frame.rawFrame)
                ))
            }
        }
    }

    private func handleDecodedEvent(_ event: STMEvent, frame: DecodedFrame) {
        let shouldLog: Bool
        if case .telemetry = event {
            shouldLog = logTelemetryFrames && streamConfirmed && scaleConfirmed
        } else {
            shouldLog = true
        }
        if shouldLog {
            log(.debug, category: "PROTO", "RX #\(frame.seq) \(event.summaryDescription)")
            appendLog(ProtocolLogEntry(
                direction: .rx,
                typeRaw: frame.typeRaw,
                seq: frame.seq,
                payloadLength: frame.payload.count,
                summary: event.summaryDescription,
                rawHex: ProtocolCodec.hexString(frame.rawFrame)
            ))
        }

        switch event {
        case .ack(let ack):
            let cmdName = ack.origType?.displayName ?? String(format: "0x%02X", ack.origTypeRaw)
            let errName = ack.errCode?.label ?? String(format: "0x%02X", ack.errCodeRaw)
            lastAckSummary = "\(cmdName) → \(errName)"
            if ack.errCode != .ok {
                log(.error, category: "PROTO", "ACK #\(frame.seq) \(lastAckSummary)")
                if ack.origType == .cmdScanStart { isScanning = false; scanHasData = false }
                if ack.origType == .cmdIvStart { isIVRunning = false }
            }
            if ack.origType == .cmdSetStream, frame.seq == streamSequence {
                streamConfirmed = ack.errCode == .ok
                streamSequence = nil
            }
            if ack.origType == .cmdSetADCRange, frame.seq == pendingRangeSequence {
                if ack.errCode == .ok {
                    rangeAcknowledged = true // Still waiting for matching telemetry.
                } else {
                    finishRangeSwitch(error: "量程设置失败 · " + errName)
                }
                return
            }
            if ack.origType == .cmdSelfTest, frame.seq == pendingSelfTest?.sequence {
                if ack.errCode == .ok {
                    pendingSelfTest?.acknowledged = true
                } else {
                    failSelfTest(errName)
                }
            }
            if ack.origType == .cmdPidCfg, let pendingPID, pendingPID.sequence == frame.seq {
                if ack.errCode == .ok { pidEnabled = pendingPID.enabled }
                self.pendingPID = nil
            }
            if ack.origType == .cmdApproachStart, let pendingApproach, pendingApproach.sequence == frame.seq {
                if ack.errCode == .ok {
                    awaitingApproachLock = true
                    pidTargetADC = Int(pendingApproach.target)
                }
                self.pendingApproach = nil
            }
            if ack.origType == .cmdStop || ack.origType == .cmdReset {
                awaitingApproachLock = false
            }
            if ack.origType == .cmdSetBoard, frame.seq == pendingBoardSequence {
                if ack.errCode == .ok {
                    deviceBoardProfile = boardProfile
                    log(.debug, category: "BOARD", "固件主板已同步 \(boardProfile.shortName)")
                    finishBoardSwitch()
                } else {
                    failBoardSwitch(selfOnlyFirmware ? "自制板 H2 专用固件不支持小熊猫接线。" : lastAckSummary)
                }
            } else if ack.errCode != .ok {
                lastErrorMessage = lastAckSummary
            }

        case .pong(let pong):
            if let sent = pendingPingSentAt.removeValue(forKey: frame.seq) {
                let initial = firmwareInfo == nil
                firmwareInfo = pong
                if initial { startSession(pong) }
                log(.info, category: "BOARD", "固件 \(pong.firmwareVersionString)")
                let rtt = Date().timeIntervalSince(sent) * 1000.0
                lastRttMs = rtt
                log(.debug, category: "USB", String(format: "Ping RTT %.2f ms", rtt))
            }

        case .telemetry(let telem):
            // Ignore pre-open CDC backlog and frames from the previous rate.
            guard streamConfirmed else { return }
            recordADC(telem)
            if let firmwareInfo, !firmwareInfo.matchesPinout(telem) {
                streamConfirmed = false
                lockSystem()
                reportError(String(format: "%@ 与 ADC 标志 0x%02X 不符，已请求停止并断开。",
                                   firmwareInfo.firmwareVersionString, telem.adcFlags))
                Task { [transport] in
                    guard self.transport === transport else { return }
                    await self.disconnect()
                }
                return
            }
            let firstTelemetry = deviceBoardProfile == nil
            if deviceBoardProfile != telem.boardProfile {
                log(.debug, category: "BOARD", "固件报告主板 \(telem.boardProfile.shortName)")
            }
            deviceBoardProfile = telem.boardProfile
            guard !isSwitchingBoard else { return }
            if telem.boardProfile != boardProfile {
                if firstTelemetry && boardProfile == .selfBoard {
                    // The controller can retain panda across USB sessions.
                    lockSystem()
                    selfTestReport = nil
                    isSwitchingBoard = true
                    Task { await sendCommand(.setBoard(.selfBoard)) }
                    return
                }
                updateBoardProfile(telem.boardProfile)
                log(.info, category: "BOARD", "切换主板 → \(telem.boardProfile.shortName)")
            }
            if let requested = pendingADCRange {
                guard rangeAcknowledged else { return }
                if telem.adcRange == requested && !telem.rangeError && !telem.adcTestFailed && telem.rvsOk && !telem.avddLow && !telem.avddHigh {
                    finishRangeSwitch()
                } else {
                    finishRangeSwitch(error: "返回的 ADC 量程与请求不符或未通过校验")
                }
            }
            if telem.adcRange != adcRange {
                updateBoardProfile(telem.boardProfile)
                log(.info, category: "ADC", "固件量程 \(telem.adcRange.label)，已清空旧波形并重新锁定控制")
            }
            let now = Date()
            if lastTelemetryArrival != nil {
                let elapsed = telem.tsMs &- latestTelemetry.tsMs
                if elapsed > UInt32.max / 2 {
                    updateBoardProfile(telem.boardProfile)
                    log(.error, category: "USB", "设备时间回退，已重新开始记录")
                } else if elapsed > 0 {
                    let hz = 1000.0 / Double(elapsed)
                    actualTelemetryHz = actualTelemetryHz == 0 ? hz : (actualTelemetryHz * 0.8 + hz * 0.2)
                    if elapsed > 1500 / UInt32(max(telemetryRateHz, 1)) {
                        log(.error, category: "USB", "设备遥测间隔 \(elapsed) ms")
                    }
                }
            }
            lastTelemetryArrival = now
            // Ordered CDC delivers a successful end event before idle/CC.
            // Ignore pre-start telemetry until we have seen this operation.
            if isScanning && telem.sysState == .scanning { sawScanActivity = true }
            if isIVRunning && telem.sysState == .ivRunning { sawIVActivity = true }
            if telem.sysState == .idle || telem.sysState == .constCurrent {
                if isScanning && sawScanActivity { abortIncompleteTransfer("扫描缺少结束帧") }
                if isIVRunning && sawIVActivity { abortIncompleteTransfer("I–V 缺少结束帧") }
            }
            if telem.sysState == .fault || telem.adcTestFailed || telem.rangeError {
                if firstTelemetry || latestTelemetry.sysState != telem.sysState || latestTelemetry.adcFlags != telem.adcFlags {
                    log(.error, category: "ENGINE", String(format: "控制器状态 %u，ADC 标志 0x%02X", telem.sysStateRaw, telem.adcFlags))
                }
                if isSystemReady { lockSystem() }
                awaitingApproachLock = false
                pidEnabled = false
                isScanning = false
                isIVRunning = false
            } else if telem.sysState == .constCurrent {
                pidEnabled = isSystemReady
                if awaitingApproachLock || latestTelemetry.sysState == .approaching {
                    awaitingApproachLock = false
                    log(.info, category: "ENGINE", "已进入恒流 PID，稳定性需观察电流与 Z")
                }
            }
            if telem.sysState == .idle {
                pidEnabled = false
                awaitingApproachLock = false
            }
            latestTelemetry = telem

            if !waveformPaused {
                let rel = telemetryHistory.last.map {
                    $0.relativeSeconds + Double(telem.tsMs &- $0.event.tsMs) / 1000
                } ?? 0
                telemetryHistory.append(TelemetrySample(hostTime: now, relativeSeconds: rel, event: telem, scaleConfirmed: scaleConfirmed))
                if telemetryHistory.count > 6100 {
                    telemetryHistory.removeFirst(telemetryHistory.count - 6100)
                }
            }

        case .selfTest(let report):
            // The report has its own event sequence. Accept it only after the matching command ACK.
            guard !isSwitchingBoard, let pendingSelfTest, pendingSelfTest.acknowledged else { return }
            selfTestReport = report
            recordSelfTest(report, mask: pendingSelfTest.mask)

        case .scanLine(let line):
            guard !isSwitchingBoard, isScanning else { return }
            sawScanActivity = true
            if line.isEndMarker {
                guard scanReceivedRows == scanGridHeight && pendingZCount == 0 else {
                    abortIncompleteTransfer("扫描提前结束")
                    return
                }
                log(.info, category: "ENGINE", "2D 扫描完成")
                scanComplete = true
                isScanning = false
                scanRenderRevision &+= 1
                return
            }
            let count = line.values.count
            guard Int(line.rowIdx) == scanReceivedRows, scanReceivedRows < scanGridHeight,
                  Int(line.colOffset) == scanNextColumn, count > 0, scanNextColumn + count <= scanGridWidth,
                  line.channel == (pendingZCount == 0 ? .z : .adc),
                  pendingZCount == 0 || count == pendingZCount else {
                abortIncompleteTransfer("扫描分片缺失或顺序异常")
                return
            }
            let first = scanReceivedRows * scanGridWidth + scanNextColumn
            let indices = first..<(first + count)
            if line.channel == .z {
                scanZGrid.replaceSubrange(indices, with: line.values)
                pendingZCount = count
            } else {
                scanADCGrid.replaceSubrange(indices, with: line.values)
                pendingZCount = 0
                scanNextColumn += count
                if scanNextColumn == scanGridWidth {
                    scanReceivedRows += 1
                    scanNextColumn = 0
                }
                scanRenderRevision &+= 1
            }

        case .ivChunk(let chunk):
            guard !isSwitchingBoard, isIVRunning else { return }
            sawIVActivity = true
            guard Int(chunk.offset) == ivPendingPoints.count,
                  ivPendingPoints.count + chunk.points.count <= ivExpectedCount,
                  !chunk.isEndMarker || ivPendingPoints.count == ivExpectedCount else {
                abortIncompleteTransfer("I–V 分片缺失或顺序异常")
                return
            }
            if chunk.isEndMarker {
                ivPoints = ivPendingPoints
                ivPendingPoints.removeAll()
                if continuousIV {
                    sendNextIVSweep()
                } else {
                    isIVRunning = false
                    log(.info, category: "ENGINE", "I–V 单次采样完成")
                }
            } else {
                ivPendingPoints.append(contentsOf: chunk.points)
            }

        case .unknown:
            break
        }
    }

    private func abortIncompleteTransfer(_ message: String) {
        reportError(message)
        ivPendingPoints.removeAll()
        if isScanning { scanHasData = false }
        emergencyStop()
    }

    private func handleStreamEnded(error: String? = nil) {
        guard connectionState.isConnected else { return }
        let port = transport?.portName ?? selectedPortID
        endSession()
        log(.debug, category: "USB", "遥测已停止")
        log(.info, category: "USB", "串口已断开 \(port)")
        if let error {
            connectionState = .error(error)
            lastErrorMessage = error
            log(.error, category: "USB", error)
        }
    }

    private func appendLog(_ entry: ProtocolLogEntry) {
        protocolLog.append(entry)
        if protocolLog.count > 300 {
            protocolLog.removeFirst(protocolLog.count - 300)
        }
    }

    private func matrixCSV(_ values: [UInt16], width: Int, height: Int) -> String {
        var lines: [String] = []
        lines.reserveCapacity(height)
        for row in 0..<height {
            let base = row * width
            let rowStr = values[base..<(base + width)].map(String.init).joined(separator: ",")
            lines.append(rowStr)
        }
        return lines.joined(separator: "\n")
    }

    private func timestampFileTag() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter.string(from: Date())
    }
}
