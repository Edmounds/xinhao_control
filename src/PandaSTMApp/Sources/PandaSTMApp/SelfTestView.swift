import AppKit
import PandaSTMCore
import SwiftUI
import UniformTypeIdentifiers

struct SelfTestView: View {
    @Bindable var store: STMStore

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                // Header action bar (clean, zero fluff)
                HStack(spacing: 12) {
                    Text("硬件自检")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(AppTheme.textPrimary)

                    if store.selfTestReport != nil {
                        CleanBadge(
                            text: store.selfTestPassed ? "所选项目通过" : "存在异常",
                            tone: store.selfTestPassed ? .accent : .fault
                        )
                    }

                    Spacer()

                    HStack(spacing: 12) {
                        Toggle("ADC", isOn: $store.selfTestMaskADC)
                        Toggle("DAC 归零", isOn: $store.selfTestMaskDAC)
                        Toggle("电机往返 4 半步", isOn: $store.selfTestMaskMotor)
                    }
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AppTheme.textSecondary)

                    Button {
                        copyReport()
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 13))
                            .foregroundStyle(AppTheme.textSecondary)
                            .frame(width: 34, height: 34)
                            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(AppTheme.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("复制自检报告")

                    Button {
                        exportReport()
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13))
                            .foregroundStyle(AppTheme.textSecondary)
                            .frame(width: 34, height: 34)
                            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(AppTheme.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("导出 Markdown 报告")

                    PillActionButton(
                        title: store.isRunningSelfTest ? "检测中..." : "开始自检",
                        systemImage: "play.fill",
                        style: .primary,
                        isDisabled: !store.canRunSelfTest
                    ) {
                        store.runSelfTest()
                    }
                    .frame(width: 126)
                }

                // Top 4-up ClickClack KPI Summary Strip
                HStack(spacing: 14) {
                    KPITile(
                        label: "固件版本",
                        value: store.firmwareInfo?.firmwareVersionString ?? "—",
                        highlighted: store.connectionState.isConnected
                    )
                    KPITile(
                        label: "通信延迟",
                        value: store.lastRttMs.map { String(format: "%.1f ms", $0) } ?? "—"
                    )
                    KPITile(
                        label: "遥测速率",
                        value: store.connectionState.isConnected ? String(format: "%.0f Hz", store.actualTelemetryHz) : "—"
                    )
                    KPITile(
                        label: "CRC 错误",
                        value: "\(store.crcErrorCount)"
                    )
                }

                // 2x2 Hardware Subsystem Cards
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 16) {
                    // USB CDC
                    CleanCard(title: "USB CDC 链路") {
                        VStack(spacing: 10) {
                            KeyValueRow(label: "设备", value: store.selectedPortID.isEmpty ? "—" : store.selectedPortID)
                            KeyValueRow(label: "运行时间", value: store.firmwareInfo.map { String(format: "%.1f s", Double($0.uptimeMs) / 1000.0) } ?? "—")
                            KeyValueRow(label: "最近应答", value: store.lastAckSummary)
                        }
                    } trailing: {
                        CleanBadge(
                            text: store.connectionState.isConnected ? "已连接" : "离线",
                            tone: store.connectionState.isConnected ? .accent : .neutral
                        )
                    }

                    CleanCard(title: "\(store.boardProfile.adcChipName) ADC") {
                        if let st = store.selfTestReport, store.reportedSelfTestMask & 0x01 != 0 {
                            let v = STMConversions.adcRawToVolts(st.adcSampleRaw, range: store.adcRange)
                            VStack(spacing: 10) {
                                if store.boardProfile == .panda {
                                    KeyValueRow(label: "BUSY (触发/就绪)", value: "\(st.adcRvsLow) / \(st.adcRvsHigh)", accent: st.adcSpiOk)
                                    KeyValueRow(label: "驱动标识", value: String(format: "0x%04X", st.adcIdRb))
                                    KeyValueRow(label: "转换状态", value: store.adcSelfTestPassed ? "正常" : "异常", accent: store.adcSelfTestPassed)
                                } else {
                                    KeyValueRow(label: "RVS (CS=0/1)", value: "\(st.adcRvsLow) / \(st.adcRvsHigh)", accent: st.adcSpiOk)
                                    KeyValueRow(label: "地址测试值", value: String(format: "0x%04X", st.adcIdRb), accent: st.adcIdRb == 0x000A)
                                    KeyValueRow(label: "Alarm 寄存器", value: String(format: "0x%04X", st.adcAlarmReg), accent: st.adcAlarmReg == 0)
                                }
                                KeyValueRow(label: "ADC 量程", value: store.scaleConfirmed && st.adcSpiOk ? store.adcRange.label : "未确认")
                                KeyValueRow(label: "采样读数", value: store.scaleConfirmed && store.adcSelfTestPassed ? String(format: "%+.6f V", v) : String(format: "0x%04X（无效）", st.adcSampleRaw))
                            }
                        } else {
                            emptyDiagRow
                        }
                    } trailing: {
                        if store.selfTestReport != nil, store.reportedSelfTestMask & 0x01 != 0 {
                            CleanBadge(
                                text: store.adcSelfTestPassed ? "通过" : "异常",
                                tone: store.adcSelfTestPassed ? .accent : .fault
                            )
                        } else {
                            CleanBadge(text: store.selfTestReport == nil ? "待测" : "未选", tone: .neutral)
                        }
                    }

                    // 4x AD5761 DAC
                    CleanCard(title: "4× AD5761RBRUZ DAC") {
                        if let st = store.selfTestReport, store.reportedSelfTestMask & 0x02 != 0 {
                            VStack(spacing: 10) {
                                KeyValueRow(label: "初始化命令标志", value: String(format: "0x%02X", st.dacInitOk), accent: st.dacOk)
                                KeyValueRow(label: "配置量程", value: "±10.0 V (2.5V 外置基准)")
                                KeyValueRow(label: "上电默认", value: "0.000 V (0x8000)")
                            }
                        } else {
                            emptyDiagRow
                        }
                    } trailing: {
                        if let st = store.selfTestReport, store.reportedSelfTestMask & 0x02 != 0 {
                            let passed = st.dacOk && st.dacInitOk != 0
                            CleanBadge(text: passed ? "命令已发送" : "异常", tone: passed ? .accent : .fault)
                        } else {
                            CleanBadge(text: store.selfTestReport == nil ? "待测" : "未选", tone: .neutral)
                        }
                    }

                    // ULN2003 Stepper
                    CleanCard(title: "ULN2003 步进电机") {
                        if let st = store.selfTestReport, store.reportedSelfTestMask & 0x04 != 0 {
                            VStack(spacing: 10) {
                                KeyValueRow(label: "软件步数", value: st.motorTestOk != 0 ? "±4 半步计数复原" : "异常", accent: st.motorOk)
                                KeyValueRow(label: "线圈保护", value: "空闲自动断电")
                                KeyValueRow(label: "当前步数", value: "\(store.latestTelemetry.motorPos) 半步")
                            }
                        } else {
                            emptyDiagRow
                        }
                    } trailing: {
                        if let st = store.selfTestReport, store.reportedSelfTestMask & 0x04 != 0 {
                            let passed = st.motorOk && st.motorTestOk != 0
                            CleanBadge(text: passed ? "计数复原" : "异常", tone: passed ? .accent : .fault)
                        } else {
                            CleanBadge(text: store.selfTestReport == nil ? "待测" : "未选", tone: .neutral)
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 16)
        }
    }

    private var emptyDiagRow: some View {
        Text("—")
            .font(.system(size: 14))
            .foregroundStyle(AppTheme.textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 18)
    }

    private func copyReport() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(store.selfTestMarkdownReport(), forType: .string)
    }

    private func exportReport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "panda_stm_selftest.md"
        if panel.runModal() == .OK, let url = panel.url {
            try? store.selfTestMarkdownReport().write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
