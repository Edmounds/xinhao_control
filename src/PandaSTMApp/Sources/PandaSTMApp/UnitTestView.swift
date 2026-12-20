import SwiftUI
import PandaSTMCore

struct UnitTestView: View {
    @Bindable var store: STMStore

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                PillSegmentBar(
                    items: UnitTestSubtab.allCases,
                    selection: $store.selectedUnitSubtab,
                    title: { $0.rawValue }
                )
                Spacer()
                if store.selectedUnitSubtab == .adcMonitor {
                    if store.boardProfile == .panda {
                        Text(store.pandaOnlyFirmware ? "A  ·  小熊猫 H1  ±10.24 V（固定）" : "A  ·  小熊猫  ±10.24 V（固定）")
                            .font(.system(size: 13, weight: .medium))
                    } else {
                        if let requested = store.pendingADCRange {
                            Text("确认 \(requested.label)…")
                        } else if store.hasLiveTelemetry && !store.supportsRangeSelection {
                            Text("切换量程需固件 v1.1")
                        } else {
                            Text(store.selfOnlyFirmware ? "自制 H2 · ADC 量程" : (store.hasLiveTelemetry ? "通用固件 · ADC 量程" : "自制板 ADC 量程"))
                        }
                        PillSegmentBar(
                            items: ADCRange.allCases,
                            selection: Binding(get: { store.adcRange }, set: store.selectADCRange),
                            title: { "\($0.group(for: .selfBoard))  \($0.label)" }
                        )
                        .disabled(!store.canSetADCRange)
                        .opacity(store.canSetADCRange ? 1 : 0.65)
                        .help("连接自制板并停止当前任务后可切换。换档后清空旧波形、扫描和自检记录，请先导出。")
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 6)

            Group {
                switch store.selectedUnitSubtab {
                case .stepper:
                    StepperTestView(store: store)
                case .piezo:
                    PiezoTestView(store: store)
                case .adcMonitor:
                    ADCMonitorView(store: store)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
