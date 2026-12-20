import Charts
import PandaSTMCore
import SwiftUI

struct ADCMonitorView: View {
    @Bindable var store: STMStore

    @State private var showVoltage = CommandLine.arguments.contains("--voltage")
    @State private var showProtocolLog = false

    private let windows: [Double] = [5, 15, 60]

    private var visibleSamples: [TelemetrySample] {
        guard let last = store.telemetryHistory.last else { return [] }
        let minTime = last.relativeSeconds - store.monitorWindowSeconds
        return store.telemetryHistory.filter { $0.relativeSeconds >= minTime }
    }

    private func sampleValue(_ sample: TelemetrySample) -> Double {
        showVoltage ? sample.adcVolts : sample.currentNA
    }

    private func sampleStatistics(_ samples: [TelemetrySample], excluded: Int) -> String {
        let values = samples.map(sampleValue)
        guard let minValue = values.min(), let maxValue = values.max() else { return "" }
        let count = Double(values.count)
        let mean = values.reduce(0, +) / count
        let noise = sqrt(values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / count)
        let scaled = showVoltage ? 1e6 : 1e3
        return String(format: "%d 点  ·  排除 %d 点    均值 %+.3f    去均值 RMS %.3f    峰峰值 %.3f %@",
                      values.count, excluded, mean * scaled, noise * scaled, (maxValue - minValue) * scaled,
                      showVoltage ? "µV" : "pA")
    }

    private var statusValue: String {
        guard store.hasLiveTelemetry else { return "—" }
        let t = store.latestTelemetry
        if !store.scaleConfirmed || t.rangeError { return "量程未确认" }
        if !t.rvsOk { return store.boardProfile == .panda ? "BUSY 异常" : "RVS / SPI 异常" }
        if t.avddLow || t.avddHigh { return "AVDD 告警" }
        if t.adcTestFailed { return "ADC 自检失败" }
        if t.atRail { return "端点码" }
        return t.sysState == .fault ? "控制器故障" : "正常"
    }

    var body: some View {
        let t = store.latestTelemetry
        let valid = store.hasLiveTelemetry && store.scaleConfirmed && t.adcValid
        let current = t.currentNA
        let window = visibleSamples
        let samples = window.filter { $0.valid }
        VStack(spacing: 16) {
            // 4-up ClickClack KPI Strip
            HStack(spacing: 14) {
                KPITile(
                    label: "\(store.boardProfile.adcChipName) 电压",
                    value: valid ? String(format: "%+.6f V", t.adcVolts) : "—",
                    detail: store.hasLiveTelemetry ? String(format: "0x%04X  ·  %@", t.adcRaw, !store.scaleConfirmed || t.rangeError ? "量程未确认" : t.adcRange.label) : "等待遥测"
                )
                KPITile(
                    label: "折算电流",
                    value: valid ? String(format: "%+.5f nA", current == 0 ? 0 : current) : "—",
                    detail: "按 100 MΩ 反相前放",
                    highlighted: valid
                )
                KPITile(
                    label: "设备遥测速率",
                    value: String(format: "%.0f Hz", store.actualTelemetryHz),
                    detail: "CRC 错 \(store.crcErrorCount)"
                )
                KPITile(
                    label: store.boardProfile == .panda ? "BUSY 状态" : "RVS / AVDD",
                    value: statusValue,
                    detail: store.hasLiveTelemetry ? String(format: "flags 0x%02X · %@", t.adcFlags, t.sysState.chineseName) : "未确认"
                )
            }

            // Main Oscilloscope Chart Card
            CleanCard(title: showVoltage ? "实时电压 (V)" : "实时电流 (nA)", padding: 18) {
                if samples.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "waveform")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(AppTheme.textMuted)
                        Text(window.isEmpty ? "连接设备后显示实时波形" : "窗口内 \(window.count) 点均无效，原始码和状态可导出")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(AppTheme.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    let xEnd = window.last?.relativeSeconds ?? store.monitorWindowSeconds
                    let xStart = max(samples.first?.relativeSeconds ?? 0, xEnd - store.monitorWindowSeconds)
                    let domainEnd = max(xStart + 1.0, xEnd)
                    Chart(samples) { sample in
                        LineMark(
                            x: .value("时间", sample.relativeSeconds),
                            y: .value("数值", sampleValue(sample))
                        )
                        .foregroundStyle(AppTheme.accent)
                        .lineStyle(StrokeStyle(lineWidth: 1.8))
                    }
                    .chartXScale(domain: xStart...domainEnd)
                    .chartXAxis {
                        AxisMarks(values: .automatic(desiredCount: 6)) {
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(Color.white.opacity(0.06))
                            AxisValueLabel()
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(AppTheme.textMuted)
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading, values: .automatic(desiredCount: 5)) {
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(Color.white.opacity(0.08))
                            AxisValueLabel()
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Text(sampleStatistics(samples, excluded: window.count - samples.count))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(AppTheme.textSecondary)
                }
            } trailing: {
                HStack(spacing: 8) {
                    Button(store.recordingProgress.map { "结束  " + $0 } ?? "60 s × 5 次") {
                        if store.isRecording { store.stopADCRecording() }
                        else { store.chooseADCRecordingFolder() }
                    }
                    .disabled(!store.isRecording && !store.canRecordADC)
                    .help("按当前量程连续采集 5 段，每段 60 秒。暂停图表不影响写入。异常会停止并保留未完成文件。")

                    // Unit toggle
                    Button(showVoltage ? "切 nA" : "切 V") {
                        showVoltage.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AppTheme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(AppTheme.accentSoft, in: Capsule())

                    // Time window pills
                    HStack(spacing: 2) {
                        ForEach(windows, id: \.self) { sec in
                            let active = abs(store.monitorWindowSeconds - sec) < 0.1
                            Button("\(Int(sec))s") {
                                store.monitorWindowSeconds = sec
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: active ? .semibold : .medium).monospacedDigit())
                            .foregroundStyle(active ? AppTheme.accent : AppTheme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(active ? AppTheme.accentSoft : Color.clear, in: Capsule())
                        }
                    }
                    .padding(2)
                    .background(AppTheme.well, in: Capsule())

                    Button {
                        store.waveformPaused.toggle()
                    } label: {
                        Image(systemName: store.waveformPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(AppTheme.textPrimary)
                            .frame(width: 26, height: 26)
                            .background(AppTheme.surfaceElevated, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(store.waveformPaused ? "继续" : "暂停")

                    Button {
                        store.clearTelemetryHistory()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(AppTheme.textSecondary)
                            .frame(width: 26, height: 26)
                            .background(AppTheme.surfaceElevated, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("清空")

                    Button {
                        store.exportTelemetryCSV()
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 11))
                            .foregroundStyle(AppTheme.textSecondary)
                            .frame(width: 26, height: 26)
                            .background(AppTheme.surfaceElevated, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("导出 CSV")
                }
            }

            // Collapsible Protocol Frame Monitor
            CleanCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                showProtocolLog.toggle()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: showProtocolLog ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("协议帧监视器 (\(store.protocolLog.count))")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundStyle(AppTheme.textPrimary)
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        if showProtocolLog {
                            Toggle("含遥测帧", isOn: $store.logTelemetryFrames)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 11))
                                .foregroundStyle(AppTheme.textSecondary)

                            Button("清空") {
                                store.clearProtocolLog()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AppTheme.textSecondary)
                        }
                    }

                    if showProtocolLog {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(store.protocolLog.suffix(60).reversed()) { entry in
                                    HStack(spacing: 10) {
                                        Text(entry.direction.rawValue)
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(entry.direction == .tx ? AppTheme.accent : AppTheme.textPrimary)
                                            .frame(width: 24, alignment: .leading)
                                        Text(String(format: "#%03d", entry.seq))
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(AppTheme.textMuted)
                                            .frame(width: 36, alignment: .leading)
                                        Text(entry.summary)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(AppTheme.textPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(entry.rawHex)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(AppTheme.textMuted)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                            .frame(maxWidth: 340, alignment: .trailing)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                        .frame(height: 150)
                    }
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 22)
    }
}
