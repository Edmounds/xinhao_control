import PandaSTMCore
import SwiftUI

struct PiezoTestView: View {
    @Bindable var store: STMStore

    private let softLimitOptions: [Double] = [2.0, 5.0, 10.0]

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {

                // Top action bar: Soft limit + Zero All
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Text("限幅")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AppTheme.textSecondary)
                            .padding(.leading, 8)
                        ForEach(softLimitOptions, id: \.self) { lim in
                            let active = abs(store.softVoltageLimit - lim) < 0.01
                            Button("±\(Int(lim))V") {
                                store.softVoltageLimit = lim
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: active ? .semibold : .medium).monospacedDigit())
                            .foregroundStyle(active ? AppTheme.accent : AppTheme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(active ? AppTheme.accentSoft : Color.clear, in: Capsule())
                        }
                    }
                    .padding(4)
                    .background(AppTheme.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(AppTheme.border, lineWidth: 1))

                    Spacer()

                    PillActionButton(
                        title: "全部归零 (0V)",
                        systemImage: "0.circle",
                        style: .subtle,
                        isDisabled: !store.canRunUnitTest
                    ) {
                        store.zeroAllDACs()
                    }
                    .frame(width: 145)
                }

                // 2x2 DAC Channel Grid
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 16) {
                    ForEach(DACChannel.allCases) { ch in
                        DACChannelCard(store: store, channel: ch)
                    }
                }

                // DB9 Op-Amp Differential Readout Strip
                let db9 = STMConversions.db9DifferentialVoltages(
                    xVolts: STMConversions.dacCodeToVolts(store.latestTelemetry.dacX),
                    yVolts: STMConversions.dacCodeToVolts(store.latestTelemetry.dacY),
                    zVolts: STMConversions.dacCodeToVolts(store.latestTelemetry.dacZ),
                    biasVolts: STMConversions.dacCodeToVolts(store.latestTelemetry.dacBias)
                )
                let isSelf = store.boardProfile == .selfBoard
                CleanCard(title: "DB9 理想输出（按 PCB 焊盘编号，未测量）", padding: 16) {
                    HStack(spacing: 12) {
                        DB9Chip(pin: isSelf ? "U12.3  X − Z" : "DSUB1.8  X − Z", value: db9.xMinusZ)
                        DB9Chip(pin: isSelf ? "U12.4  −(Z + X)" : "DSUB1.9  −(Z + X)", value: db9.negZPlusX)
                        DB9Chip(pin: isSelf ? "U12.2  Y − Z" : "DSUB1.6  Y − Z", value: db9.yMinusZ)
                        DB9Chip(pin: isSelf ? "U12.1  −(Z + Y)" : "DSUB1.7  −(Z + Y)", value: db9.negZPlusY)
                        DB9Chip(pin: isSelf ? "U13.1  −Bias" : "DSUB2.1  −Bias", value: db9.negBias)
                    }
                }

                // Waveform Generator Bar
                let waveActive = store.latestTelemetry.waveMode != .off
                CleanCard(title: "波形发生器", padding: 18) {
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("通道")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(AppTheme.textSecondary)
                            Picker("", selection: $store.waveChannel) {
                                Text("DACX").tag(DACChannel.x)
                                Text("DACY").tag(DACChannel.y)
                                Text("DACZ").tag(DACChannel.z)
                                Text("Bias").tag(DACChannel.bias)
                            }
                            .labelsHidden()
                            .frame(width: 90)
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            Text("波形")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(AppTheme.textSecondary)
                            Picker("", selection: $store.waveMode) {
                                Text("锯齿波").tag(WaveMode.sawtooth)
                                Text("三角波").tag(WaveMode.triangle)
                                Text("正弦波").tag(WaveMode.sine)
                            }
                            .labelsHidden()
                            .frame(width: 100)
                        }

                        DarkField(label: "频率 (Hz)", doubleValue: $store.waveFrequencyHz)
                        DarkField(label: "幅值 (V)", doubleValue: $store.waveAmplitudeV)
                        DarkField(label: "偏置 (V)", doubleValue: $store.waveOffsetV)

                        VStack(spacing: 0) {
                            Spacer().frame(height: 16)
                            HStack(spacing: 8) {
                                PillActionButton(
                                    title: "输出",
                                    systemImage: "waveform",
                                    style: .primary,
                                    isDisabled: !store.canRunUnitTest
                                ) {
                                    store.startWaveGenerator()
                                }
                                .frame(width: 90)

                                PillActionButton(
                                    title: "停止",
                                    style: .subtle,
                                    isDisabled: !store.connectionState.isConnected
                                ) {
                                    store.stopWaveGenerator()
                                }
                                .frame(width: 72)
                            }
                        }
                    }
                } trailing: {
                    if waveActive {
                        CleanBadge(
                            text: "\(store.latestTelemetry.waveChannel.shortName) · \(store.latestTelemetry.waveMode.displayName)",
                            tone: .accent
                        )
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
        }
    }
}

private struct DACChannelCard: View {
    @Bindable var store: STMStore
    let channel: DACChannel

    private var telemetryCode: UInt16 {
        switch channel {
        case .x: return store.latestTelemetry.dacX
        case .y: return store.latestTelemetry.dacY
        case .z: return store.latestTelemetry.dacZ
        case .bias: return store.latestTelemetry.dacBias
        }
    }

    private var bindingVolts: Binding<Double> {
        Binding(
            get: { store.dacInputVolts[channel] ?? 0.0 },
            set: { store.setDACVoltage($0, channel: channel) }
        )
    }

    private var channelTitle: String {
        switch channel {
        case .x: return "DACX"
        case .y: return "DACY"
        case .z: return "DACZ"
        case .bias: return "Bias"
        }
    }

    var body: some View {
        CleanCard(padding: 18) {
            VStack(spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text(channelTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AppTheme.textPrimary)

                    Text(String(format: "0x%04X", telemetryCode))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(AppTheme.textMuted)

                    Spacer()

                    Text(String(format: "%+.3f V", STMConversions.dacCodeToVolts(telemetryCode)))
                        .font(.system(size: 22, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(AppTheme.textPrimary)

                    Button("0V") {
                        store.zeroDACChannel(channel)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AppTheme.accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(AppTheme.accentSoft, in: Capsule())
                    .disabled(!store.canRunUnitTest)
                    .opacity(store.canRunUnitTest ? 1 : 0.35)
                }

                Slider(
                    value: bindingVolts,
                    in: -store.softVoltageLimit...store.softVoltageLimit
                )
                .tint(AppTheme.accent)
                .disabled(!store.canRunUnitTest)

                HStack {
                    Text(String(format: "−%.0f V", store.softVoltageLimit))
                    Spacer()
                    Text("0 V")
                    Spacer()
                    Text(String(format: "+%.0f V", store.softVoltageLimit))
                }
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(AppTheme.textMuted)
            }
        }
    }
}

private struct DB9Chip: View {
    let pin: String
    let value: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(pin)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppTheme.textSecondary)
            Text(String(format: "%+.2f V", abs(value) < 0.0005 ? 0.0 : value))
                .font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(AppTheme.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(AppTheme.border, lineWidth: 1))
    }
}
