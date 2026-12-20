import Charts
import PandaSTMCore
import SwiftUI

struct IVSpectroscopyView: View {
    @Bindable var store: STMStore

    var body: some View {
        HStack(spacing: 20) {
            // Left: Spacious I-V Chart
            CleanCard(title: "I-V 曲线", padding: 20) {
                if store.ivPoints.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(AppTheme.textMuted)
                        Text("暂无 I-V 数据")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(AppTheme.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    Chart(Array(store.ivPoints.enumerated()), id: \.offset) { _, pt in
                        LineMark(
                            x: .value("Bias DAC (V)", pt.biasVolts),
                            y: .value("Current (nA)", pt.currentNA(range: store.adcRange))
                        )
                        .foregroundStyle(AppTheme.accent)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                    }
                    .chartXAxisLabel("Bias DAC (V)")
                    .chartYAxisLabel("Current (nA)")
                    .chartXAxis {
                        AxisMarks {
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(Color.white.opacity(0.06))
                            AxisValueLabel()
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading) {
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(Color.white.opacity(0.08))
                            AxisValueLabel()
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } trailing: {
                if let pt = store.ivPoints.last {
                    HStack(spacing: 8) {
                        Text(String(format: "%+.3f nA", pt.currentNA(range: store.adcRange)))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(AppTheme.textSecondary)
                        CleanBadge(text: "\(store.ivPoints.count) 点", tone: .accent)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Right: Clean Parameter Card
            VStack(spacing: 16) {
                CleanCard(title: "偏压 DAC 参数（DB9 输出反相）", padding: 20) {
                    VStack(spacing: 14) {
                        HStack(spacing: 10) {
                            DarkField(label: "起始偏压 (V)", doubleValue: $store.ivBiasStartV)
                            DarkField(label: "终止偏压 (V)", doubleValue: $store.ivBiasEndV)
                        }
                        DarkField(label: "步进 (mV)", doubleValue: $store.ivBiasStepMV)

                        DarkField(label: "每点采样次数", intValue: $store.ivSamplesPerPt)
                        Toggle("连续扫描", isOn: $store.continuousIV)
                        Text("每步取整至 DAC 码，最小约 0.305 mV。扫描期间固定 Z，结束后恢复原偏压。")
                            .font(.caption).foregroundStyle(AppTheme.textSecondary)
                        ReadinessHint(store: store)

                        HStack(spacing: 10) {
                            PillActionButton(
                                title: store.isIVRunning ? "采样中..." : "开始采样",
                                systemImage: "play.fill",
                                style: .primary,
                                isDisabled: !store.canStartMeasurement
                            ) {
                                store.startIVScan()
                            }
                            PillActionButton(
                                title: "停止",
                                style: .subtle,
                                isDisabled: !store.isIVRunning
                            ) {
                                store.stopIVScan()
                            }
                        }

                        PillActionButton(
                            title: "导出 CSV",
                            systemImage: "square.and.arrow.up",
                            style: .subtle,
                            isDisabled: store.ivPoints.isEmpty
                        ) {
                            store.exportIVCSV()
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(width: 300)
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 24)
        .padding(.top, 6)
    }
}
