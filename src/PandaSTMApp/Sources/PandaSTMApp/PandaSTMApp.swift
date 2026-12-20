import AppKit
import PandaSTMCore
import SwiftUI

final class PandaAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)

        if let arg = CommandLine.arguments.first(where: { $0.hasPrefix("--snapshot=") }) {
            let outPath = String(arg.dropFirst("--snapshot=".count))
            let delay: Double = CommandLine.arguments
                .first(where: { $0.hasPrefix("--snapshot-delay=") })
                .flatMap { Double($0.dropFirst("--snapshot-delay=".count)) } ?? 0.6
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if let win = NSApplication.shared.windows.first,
                   let view = win.contentView {
                    view.layoutSubtreeIfNeeded()
                    let bounds = view.bounds
                    if let rep = view.bitmapImageRepForCachingDisplay(in: bounds) {
                        view.cacheDisplay(in: bounds, to: rep)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: outPath))
                        }
                    }
                }
                NSApplication.shared.terminate(nil)
            }
        }
    }
}

@main
struct PandaSTMApp: App {
    @NSApplicationDelegateAdaptor(PandaAppDelegate.self) private var appDelegate
    @State private var store = STMStore()

    var body: some Scene {
        WindowGroup("PandaSTM") {
            ContentView(store: store)
                .frame(minWidth: 1120, minHeight: 740)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1280, height: 840)
        .windowStyle(.hiddenTitleBar)
    }
}

struct ContentView: View {
    @Bindable var store: STMStore

    var body: some View {
        VStack(spacing: 0) {
            TopChromeBar(store: store)
            if let message = store.lastErrorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                    Text(message).lineLimit(2)
                    Spacer()
                    Button { store.lastErrorMessage = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                }
                .font(.system(size: 12))
                .foregroundStyle(AppTheme.danger)
                .padding(.horizontal, 28).padding(.bottom, 8)
            }

            Group {
                switch store.selectedTab {
                case .scanDashboard:
                    ScanDashboardView(store: store)
                case .selfTest:
                    SelfTestView(store: store)
                case .unitTest:
                    UnitTestView(store: store)
                case .ivSpectroscopy:
                    IVSpectroscopyView(store: store)
                case .logs:
                    LogView(store: store)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(AppTheme.canvas)
        .task {
            let args = CommandLine.arguments
            guard args.contains("--live-wave") || args.contains("--live-iv") else { return }
            store.refreshPorts()
            let targetBoard: BoardProfile = args.contains("--board=self") ? .selfBoard : .panda
            store.selectBoardProfile(targetBoard)
            await store.connect()
            try? await Task.sleep(for: .milliseconds(500))
            guard store.hasLiveTelemetry, store.boardProfile == targetBoard else { return }
            if args.contains("--live-wave") {
                store.monitorWindowSeconds = 5
                store.waveChannel = .z
                store.waveMode = .sine
                store.waveFrequencyHz = 0.5
                store.waveAmplitudeV = 4.0
                store.waveOffsetV = 0.0
                store.clearTelemetryHistory()
                store.startWaveGenerator()
            } else if args.contains("--live-iv") {
                store.selectedTab = .ivSpectroscopy
                store.startSystem()
                for _ in 0..<30 where !store.isSystemReady {
                    try? await Task.sleep(for: .milliseconds(150))
                }
                if store.isSystemReady {
                    store.startIVScan()
                }
            }
        }
    }
}

// MARK: - ClickClack-Style Floating Top Chrome

private struct TopChromeBar: View {
    @Bindable var store: STMStore

    private var selectedPortTitle: String {
        store.availablePorts.first(where: { $0.id == store.selectedPortID })?.displayName ?? "未连接串口"
    }

    private var boardSelector: some View {
        HStack(spacing: 2) {
            ForEach([BoardProfile.panda, .selfBoard]) { profile in
                let selected = store.boardProfile == profile
                Button {
                    store.selectBoardProfile(profile)
                } label: {
                    Text(profile == .panda && store.pandaOnlyFirmware ? "小熊猫 H1" : profile.shortName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(selected ? Color.white : AppTheme.textSecondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(selected ? AppTheme.accent : Color.clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(store.firmwareInfo?.fixedBoard.map { $0 != profile } ?? false)
                .help(profile.displayTitle)
            }
        }
        .padding(3)
        .background(AppTheme.surfaceElevated, in: Capsule())
        .overlay(Capsule().strokeBorder(AppTheme.border, lineWidth: 1))
        .disabled(store.isRecording || store.isSwitchingBoard || store.pendingADCRange != nil)
    }

    private var runToggleButton: some View {
        let isRunning = store.isSystemReady || store.isJogging || (store.hasLiveTelemetry &&
            store.latestTelemetry.sysState != .idle && store.latestTelemetry.sysState != .fault)
        let isTesting = store.readiness == .testing
        let canPress = isRunning || isTesting || store.canRunSelfTest

        return Button {
            if isRunning || isTesting {
                store.emergencyStop()
            } else {
                store.startSystem()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isRunning ? "stop.fill" : (isTesting ? "hourglass" : "play.fill"))
                    .font(.system(size: 10, weight: .bold))
                Text(isRunning ? "STOP" : (isTesting ? "自检中" : "START"))
                    .font(.system(size: 12, weight: .bold))
            }
            .foregroundStyle(isTesting ? AppTheme.accent : .white)
            .frame(minWidth: 78, minHeight: 30)
            .padding(.horizontal, 12)
            .background(
                isRunning ? AppTheme.danger : (isTesting ? AppTheme.accentSoft : AppTheme.accent),
                in: Capsule()
            )
            .overlay(Capsule().strokeBorder(isTesting ? AppTheme.accent.opacity(0.6) : .clear))
            .opacity(canPress ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .disabled(!canPress)
        .background {
            // The stop shortcut must never dispatch START when controls are locked.
            Button("停止") { store.emergencyStop() }
                .keyboardShortcut(".", modifiers: [.command])
                .hidden()
        }
        .help(isRunning ? "停止运行并锁定控制 (⌘.)" : "启动硬件自检并解锁控制")
    }

    var body: some View {
        HStack(spacing: 10) {
            // Left: USB CDC Port Selector + Connect
            HStack(spacing: 6) {
                Menu {
                    if store.availablePorts.isEmpty {
                        Text("未检测到 USB CDC 设备")
                    } else {
                        ForEach(store.availablePorts) { port in
                            Button {
                                store.selectedPortID = port.id
                            } label: {
                                Text(port.displayName)
                            }
                        }
                    }
                    Divider()
                    Button("刷新串口") {
                        store.refreshPorts()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(store.connectionState.isConnected ? AppTheme.accent : AppTheme.textMuted)
                            .frame(width: 7, height: 7)
                        Text(selectedPortTitle)
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(AppTheme.textPrimary)
                            .lineLimit(1)
                            .frame(maxWidth: 155)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(store.connectionState.isConnected)

                Button {
                    store.refreshPorts()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AppTheme.textSecondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .disabled(store.connectionState.isConnected)
                .help("刷新串口")

                Button {
                    store.toggleConnection()
                } label: {
                    Text(store.connectionState.isConnected ? "断开" : "连接")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(store.connectionState.isConnected ? AppTheme.textPrimary : .white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule().fill(store.connectionState.isConnected ? AppTheme.surfaceElevated : AppTheme.accent)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!store.connectionState.isConnected && store.availablePorts.isEmpty)
                .opacity((!store.connectionState.isConnected && store.availablePorts.isEmpty) ? 0.35 : 1)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(AppTheme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(AppTheme.border, lineWidth: 1))

            Spacer(minLength: 0)

            PillSegmentBar(
                items: SidebarTab.allCases,
                selection: $store.selectedTab,
                title: { $0.rawValue }
            )
            .fixedSize()

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                boardSelector
                if store.connectionState.isConnected {
                    HStack(spacing: 8) {
                        Text(String(format: "%.0f Hz", store.actualTelemetryHz))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(AppTheme.accent)
                        if let rtt = store.lastRttMs {
                            Text(String(format: "%.1f ms", rtt))
                                .font(.system(size: 12).monospacedDigit())
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(AppTheme.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(AppTheme.border, lineWidth: 1))
                }

                Button {
                    store.resetController()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                        .frame(width: 34, height: 32)
                        .background(AppTheme.surface, in: Capsule())
                        .overlay(Capsule().strokeBorder(AppTheme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(!store.connectionState.isConnected || store.isRecording)
                .opacity(store.connectionState.isConnected ? 1 : 0.35)
                .help("复位全部 DAC 至 0V 并清零步数")

                runToggleButton
            }
        }
        .padding(.leading, 82)   // Leave clean space for macOS traffic lights
        .padding(.trailing, 20)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }
}
