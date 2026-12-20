import Charts
import PandaSTMCore
import SwiftUI

struct ScanDashboardView: View {
    @Bindable var store: STMStore

    @State private var hoverCoord: (col: Int, row: Int)?
    @State private var inspectorTab: ScanInspectorTab = .scan

    enum ScanInspectorTab: String, CaseIterable, Identifiable {
        case scan = "2D 扫描"
        case approach = "自动逼近"
        case pid = "恒流 PID"
        var id: String { rawValue }
    }

    var body: some View {
        HStack(spacing: 20) {
            // Left: Spacious Dual Heatmaps + Clean Live Chart
            VStack(spacing: 16) {
                HStack(spacing: 16) {
                    HeatmapPanel(
                        title: "高度形貌 (DACZ)",
                        values: store.scanZGrid,
                        width: store.scanGridWidth,
                        height: store.scanGridHeight,
                        hasData: store.scanHasData,
                        colormap: store.selectedColormap,
                        revision: store.scanRenderRevision,
                        hoverCoord: $hoverCoord,
                        valueFormatter: { String(format: "%+.3f V", STMConversions.dacCodeToVolts($0)) }
                    )

                    HeatmapPanel(
                        title: "电流反馈 (ADC)",
                        values: store.scanADCGrid,
                        width: store.scanGridWidth,
                        height: store.scanGridHeight,
                        hasData: store.scanHasData,
                        colormap: store.selectedColormap,
                        revision: store.scanRenderRevision,
                        hoverCoord: $hoverCoord,
                        valueFormatter: {
                            let v = STMConversions.adcRawToVolts($0, range: store.adcRange)
                            return String(format: "%+.3f nA", STMConversions.adcVoltsToCurrentNA(v))
                        }
                    )
                }
                .frame(maxHeight: .infinity)

                // Bottom: Two Airy Minimalist Real-Time Charts (140pt height, zero overlap)
                let current = store.latestTelemetry.currentNA
                let curr = abs(current) < 0.0005 ? 0.0 : current
                HStack(spacing: 16) {
                    LiveSparkCard(
                        title: "折算电流 (ADC)",
                        value: store.hasLiveTelemetry && store.scaleConfirmed && store.latestTelemetry.adcValid ? String(format: "%+.3f nA", curr) : "—",
                        samples: recentSamples.filter { $0.valid },
                        sampleValue: { $0.currentNA }
                    )

                    LiveSparkCard(
                        title: "Z 轴输出 (DACZ)",
                        value: String(format: "%+.4f V", STMConversions.dacCodeToVolts(store.latestTelemetry.dacZ)),
                        samples: recentSamples,
                        sampleValue: { $0.zVolts }
                    )
                }
                .frame(height: 148)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Right: Clean Segmented Inspector (no cramped 3-card pileup)
            VStack(spacing: 16) {
                // Top quick status KPIs
                HStack(spacing: 10) {
                    KPITile(
                        label: "电机步数",
                        value: "\(store.latestTelemetry.motorPos)",
                        detail: "半步"
                    )
                    KPITile(
                        label: "状态",
                        value: shortStateName(store.latestTelemetry.sysState),
                        detail: store.isScanning ? "\(store.scanReceivedRows)/\(store.scanGridHeight) 行" : (store.canControlHardware ? "就绪" : "未解锁"),
                        highlighted: store.isScanning || store.pidEnabled
                    )
                }

                // Segmented Control Card
                CleanCard(padding: 18) {
                    VStack(spacing: 18) {
                        HStack(spacing: 4) {
                            ForEach(ScanInspectorTab.allCases) { tab in
                                let active = tab == inspectorTab
                                Button {
                                    withAnimation(.snappy(duration: 0.16)) {
                                        inspectorTab = tab
                                    }
                                } label: {
                                    Text(tab.rawValue)
                                        .font(.system(size: 12, weight: active ? .semibold : .medium))
                                        .foregroundStyle(active ? .white : AppTheme.textSecondary)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 7)
                                        .background(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(active ? AppTheme.surfaceElevated : Color.clear)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(3)
                        .background(AppTheme.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        ReadinessHint(store: store)

                        switch inspectorTab {
                        case .scan:
                            scanControls
                        case .approach:
                            approachControls
                        case .pid:
                            pidControls
                        }
                    }
                }

                // Colormap & Export Footer Card
                CleanCard(title: "显示与导出", padding: 16) {
                    VStack(spacing: 12) {
                        HStack {
                            Text("色表")
                                .font(.system(size: 12))
                                .foregroundStyle(AppTheme.textSecondary)
                            Spacer()
                            HStack(spacing: 4) {
                                ForEach(HeatmapColormap.allCases) { map in
                                    let active = store.selectedColormap == map
                                    Button(map.rawValue) {
                                        store.selectedColormap = map
                                    }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 12, weight: active ? .semibold : .medium))
                                    .foregroundStyle(active ? AppTheme.accent : AppTheme.textSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(active ? AppTheme.accentSoft : Color.clear, in: Capsule())
                                }
                            }
                        }

                        PillActionButton(
                            title: "导出 PNG / CSV",
                            systemImage: "square.and.arrow.up",
                            style: .subtle,
                            isDisabled: !store.scanComplete
                        ) {
                            store.exportScanData()
                        }
                        .frame(maxWidth: .infinity)
                    }
                }

                Spacer(minLength: 0)
            }
            .frame(width: 310)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 22)
        .padding(.top, 6)
    }

    private var scanControls: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                DarkField(label: "X0", intValue: $store.scanX0)
                DarkField(label: "X1", intValue: $store.scanX1)
                DarkField(label: "X 分辨率", intValue: $store.scanXRes)
            }
            HStack(spacing: 10) {
                DarkField(label: "Y0", intValue: $store.scanY0)
                DarkField(label: "Y1", intValue: $store.scanY1)
                DarkField(label: "Y 分辨率", intValue: $store.scanYRes)
            }
            DarkField(label: "每像素采样", intValue: $store.scanSamplesPerPx)

            HStack(spacing: 10) {
                PillActionButton(
                    title: store.isScanning ? "扫描中..." : (store.pidEnabled ? "开始恒流扫描" : "开始开环扫描"),
                    systemImage: "play.fill",
                    style: .primary,
                    isDisabled: !store.canStartMeasurement
                ) {
                    store.startScan()
                }
                PillActionButton(
                    title: "停止",
                    style: .subtle,
                    isDisabled: !store.connectionState.isConnected
                ) {
                    store.emergencyStop()
                }
            }
        }
    }

    private var approachControls: some View {
        VStack(spacing: 14) {
            Text("先核实偏压、Z 与电机方向。达标后按此目标和 PID 页的增益转恒流。")
                .font(.caption).foregroundStyle(AppTheme.textSecondary)
            DarkField(label: targetLabel(store.approachTargetADC), intValue: $store.approachTargetADC)
            HStack(spacing: 10) {
                DarkField(label: "每轮半步数", intValue: $store.approachStepInterval)
                DarkField(label: "最大步数", intValue: $store.approachMaxSteps)
            }

            HStack(spacing: 10) {
                PillActionButton(
                    title: "逼近并转恒流",
                    systemImage: "arrow.down.to.line",
                    style: .primary,
                    isDisabled: !store.canStartMeasurement || store.pidEnabled
                ) {
                    store.startApproach()
                }
                PillActionButton(
                    title: "停止",
                    style: .subtle,
                    isDisabled: !store.connectionState.isConnected
                ) {
                    store.emergencyStop()
                }
            }
        }
    }

    private var pidControls: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                DarkField(
                    label: "Kp",
                    doubleValue: Binding(get: { Double(store.pidKp) }, set: { store.pidKp = Float($0) })
                )
                DarkField(
                    label: "Ki",
                    doubleValue: Binding(get: { Double(store.pidKi) }, set: { store.pidKi = Float($0) })
                )
                DarkField(
                    label: "Kd",
                    doubleValue: Binding(get: { Double(store.pidKd) }, set: { store.pidKd = Float($0) })
                )
            }
            DarkField(label: targetLabel(store.pidTargetADC), intValue: $store.pidTargetADC)

            HStack(spacing: 10) {
                PillActionButton(
                    title: store.isIVRunning ? "I–V 期间暂停" : (store.pidEnabled ? "更新恒流参数" : "开启恒流"),
                    systemImage: "waveform.path",
                    style: .primary,
                    isDisabled: !store.canStartMeasurement
                ) {
                    store.applyPID(enable: true)
                }
                PillActionButton(
                    title: "关闭",
                    style: .subtle,
                    isDisabled: !store.connectionState.isConnected
                ) {
                    store.applyPID(enable: false)
                }
            }
        }
    }

    private func targetLabel(_ code: Int) -> String {
        let volts = STMConversions.adcRawToVolts(UInt16(clamping: code), range: store.adcRange)
        let current = STMConversions.adcVoltsToCurrentNA(volts)
        return String(format: "目标 ADC  ·  |I| ≈ %.4f nA", abs(current))
    }

    private var recentSamples: [TelemetrySample] {
        Array(store.telemetryHistory.suffix(180))
    }

    private func shortStateName(_ state: SystemState) -> String {
        switch state {
        case .idle: return "空闲"
        case .motorRunning: return "电机"
        case .waveRunning: return "波形"
        case .approaching: return "逼近"
        case .constCurrent: return "恒流"
        case .scanning: return "扫描"
        case .ivRunning: return "I-V"
        case .fault: return "告警"
        }
    }
}

// MARK: - Minimalist Heatmap Panel

private struct HeatmapPanel: View {
    let title: String
    let values: [UInt16]
    let width: Int
    let height: Int
    let hasData: Bool
    let colormap: HeatmapColormap
    let revision: Int
    @Binding var hoverCoord: (col: Int, row: Int)?
    let valueFormatter: (UInt16) -> String

    var body: some View {
        CleanCard(title: title, padding: 16) {
            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(AppTheme.well)

                    if hasData, let img = colormap.makeCGImage(values: values, width: width, height: height) {
                        Image(decorative: img, scale: 1.0, orientation: .up)
                            .interpolation(.none)
                            .resizable()
                            .aspectRatio(CGFloat(width) / CGFloat(height), contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    } else {
                        // Clean ClickClack empty state (no flat teal/green square!)
                        VStack(spacing: 10) {
                            Image(systemName: "square.grid.3x3")
                                .font(.system(size: 28, weight: .light))
                                .foregroundStyle(AppTheme.textMuted)
                            Text("暂无扫描数据")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard hasData else { hoverCoord = nil; return }
                    switch phase {
                    case .active(let loc):
                        let scale = min(geo.size.width / CGFloat(width), geo.size.height / CGFloat(height))
                        let w = CGFloat(width) * scale, h = CGFloat(height) * scale
                        let nx = (loc.x - (geo.size.width - w) / 2) / max(w, 1)
                        let ny = (loc.y - (geo.size.height - h) / 2) / max(h, 1)
                        if nx >= 0, nx < 1, ny >= 0, ny < 1 {
                            let col = min(max(Int(nx * Double(width)), 0), width - 1)
                            let row = min(max(height - 1 - Int(ny * Double(height)), 0), height - 1)
                            hoverCoord = (col, row)
                        } else {
                            hoverCoord = nil
                        }
                    case .ended:
                        hoverCoord = nil
                    }
                }
            }
            .id("\(revision)-\(colormap.rawValue)-\(hasData)")
        } trailing: {
            if let coord = hoverCoord, hasData {
                let idx = coord.row * width + coord.col
                let raw = idx < values.count ? values[idx] : 0x8000
                Text("(X\(coord.row), Y\(coord.col))  \(valueFormatter(raw))")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(AppTheme.accent)
            }
        }
    }
}

// MARK: - Clean Sparkline Card (ClickClack Horizontal Hairline Style)

private struct LiveSparkCard: View {
    let title: String
    let value: String
    let samples: [TelemetrySample]
    let sampleValue: (TelemetrySample) -> Double

    var body: some View {
        CleanCard(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AppTheme.textSecondary)
                    Spacer()
                    Text(value)
                        .font(.system(size: 18, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(AppTheme.textPrimary)
                }

                Chart(samples) { s in
                    LineMark(
                        x: .value("t", s.relativeSeconds),
                        y: .value("v", sampleValue(s))
                    )
                    .foregroundStyle(AppTheme.accent)
                    .lineStyle(StrokeStyle(lineWidth: 1.8))
                }
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) {
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                            .foregroundStyle(Color.white.opacity(0.07))
                        AxisValueLabel()
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(AppTheme.textMuted)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
