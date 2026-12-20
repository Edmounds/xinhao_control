import PandaSTMCore
import SwiftUI

struct StepperTestView: View {
    @Bindable var store: STMStore

    private let discreteSteps: [Int32] = [-100, -10, -1, 1, 10, 100]

    private var rpm: Double {
        60_000_000.0 / (4096.0 * max(store.motorStepDelayUs, 900.0))
    }

    private var revolutions: Double {
        Double(store.latestTelemetry.motorPos) / 4096.0
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                // Hero Position Readout Card
                CleanCard(padding: 24) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("当前步数")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(AppTheme.textSecondary)
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text("\(store.latestTelemetry.motorPos)")
                                    .font(.system(size: 46, weight: .semibold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(AppTheme.textPrimary)
                                Text("半步")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(AppTheme.textSecondary)
                            }
                        }

                        Spacer()

                        HStack(spacing: 14) {
                            KPITile(
                                label: "折算圈数",
                                value: String(format: "%+.3f", revolutions),
                                detail: "4096 半步/圈"
                            )
                            .frame(width: 150)

                            KPITile(
                                label: "当前转速",
                                value: String(format: "%.1f RPM", rpm),
                                detail: "\(Int(store.motorStepDelayUs)) µs/步",
                                highlighted: store.isJogging
                            )
                            .frame(width: 150)

                            PillActionButton(
                                title: "步数清零",
                                style: .subtle,
                                isDisabled: !store.canRunUnitTest
                            ) {
                                store.zeroMotorPosition()
                            }
                            .frame(width: 100)
                        }
                    }
                }


                // Discrete Step Jog
                CleanCard(title: "定步长点动", padding: 20) {
                    HStack(spacing: 10) {
                        ForEach(discreteSteps, id: \.self) { step in
                            let label = step > 0 ? "+\(step)" : "\(step)"
                            Button {
                                store.moveMotor(steps: step)
                            } label: {
                                Text(label)
                                    .font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(step > 0 ? AppTheme.accent : AppTheme.textPrimary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                                    .background(
                                        step > 0 ? AppTheme.accentSoft : AppTheme.surfaceElevated,
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(step > 0 ? AppTheme.accent.opacity(0.32) : AppTheme.border, lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(!store.canRunUnitTest)
                            .opacity(store.canRunUnitTest ? 1 : 0.35)
                        }
                    }
                }

                // Press-and-Hold Continuous Jog + Speed
                HStack(spacing: 20) {
                    CleanCard(title: "按住连续运动", padding: 20) {
                        HStack(spacing: 14) {
                            HoldJogPill(
                                title: "回退",
                                systemImage: "arrow.up",
                                isActive: store.isJogging && store.jogDirection == -1,
                                isAccent: false,
                                isDisabled: !store.canRunUnitTest,
                                onPress: { store.startJog(direction: -1) },
                                onRelease: { store.stopJog() }
                            )

                            HoldJogPill(
                                title: "逼近",
                                systemImage: "arrow.down",
                                isActive: store.isJogging && store.jogDirection == 1,
                                isAccent: true,
                                isDisabled: !store.canRunUnitTest,
                                onPress: { store.startJog(direction: 1) },
                                onRelease: { store.stopJog() }
                            )
                        }
                    }

                    CleanCard(title: "步进间隔", padding: 20) {
                        VStack(spacing: 14) {
                            HStack {
                                Text("\(Int(store.motorStepDelayUs)) µs")
                                    .font(.system(size: 18, weight: .semibold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(AppTheme.textPrimary)
                                Spacer()
                                Text(String(format: "%.1f RPM", rpm))
                                    .font(.system(size: 13).monospacedDigit())
                                    .foregroundStyle(AppTheme.accent)
                            }
                            Slider(value: $store.motorStepDelayUs, in: 900...20000)
                                .tint(AppTheme.accent)
                            HStack {
                                Text("900 µs (快)")
                                Spacer()
                                Text("20000 µs (慢)")
                            }
                            .font(.system(size: 11))
                            .foregroundStyle(AppTheme.textMuted)
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
        }
        .onDisappear { store.stopJog() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            store.stopJog()
        }
    }
}

private struct HoldJogPill: View {
    let title: String
    let systemImage: String
    let isActive: Bool
    let isAccent: Bool
    let isDisabled: Bool
    let onPress: () -> Void
    let onRelease: () -> Void

    @State private var pressing = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .semibold))
            Text(title)
                .font(.system(size: 15, weight: .semibold))
        }
        .foregroundStyle(isActive || isAccent ? .white : AppTheme.textPrimary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .background(
            isActive
                ? AppTheme.accent
                : (isAccent ? AppTheme.accent.opacity(0.75) : AppTheme.surfaceElevated),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isActive ? Color.white.opacity(0.35) : AppTheme.border, lineWidth: 1)
        )
        .opacity(isDisabled ? 0.35 : 1)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !isDisabled, !pressing else { return }
                    pressing = true
                    onPress()
                }
                .onEnded { _ in
                    pressing = false
                    onRelease()
                }
        )
    }
}
