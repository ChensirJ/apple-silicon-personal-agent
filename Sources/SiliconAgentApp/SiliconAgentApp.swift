import SwiftUI
import SiliconAgentCore

@main
struct SiliconAgentApp: App {
    private let coordinator: AgentCoordinator
    private let viewModel: DashboardViewModel

    init() {
        let coord: AgentCoordinator
        do {
            coord = try AgentCoordinator()
        } catch {
            fatalError("Failed to initialize Apple Silicon Personal Agent: \(error.localizedDescription)")
        }
        self.coordinator = coord
        self.viewModel = DashboardViewModel(coordinator: coord)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanelView(coordinator: coordinator)
        } label: {
            MenuBarLabelView(coordinator: coordinator)
        }
        .menuBarExtraStyle(.window)

        Window(L("SiliconAgent 控制台", "SiliconAgent Console"), id: "main-console") {
            DashboardView(coordinator: coordinator, viewModel: viewModel)
        }
        .defaultSize(width: 1040, height: 680)
    }
}

struct MenuBarLabelView: View {
    @ObservedObject var coordinator: AgentCoordinator

    var body: some View {
        Label("SiliconAgent", systemImage: coordinator.isMonitoring ? "brain.head.profile.fill" : "brain.head.profile")
    }
}

struct MenuBarPanelView: View {
    @ObservedObject var coordinator: AgentCoordinator
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(coordinator.isMonitoring ? Color.green.opacity(0.18) : Color.secondary.opacity(0.15))
                        .frame(width: 34, height: 34)
                    Image(systemName: coordinator.isMonitoring ? "waveform" : "pause.fill")
                        .foregroundStyle(coordinator.isMonitoring ? .green : .secondary)
                        .font(.system(size: 15, weight: .semibold))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("SiliconAgent")
                        .font(.system(size: 14, weight: .bold))
                    Text(coordinator.lastStatusMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Divider()

            VStack(spacing: 7) {
                MenuMetricRow(
                    label: L("本地记忆", "Memories"),
                    value: L("\(coordinator.metrics.recordsStored) 条", "\(coordinator.metrics.recordsStored)")
                )
                MenuMetricRow(
                    label: L("Metal 去重率", "Metal Dedup"),
                    value: String(format: "%.1f%% (%d/%d)",
                                  coordinator.metrics.deduplicationRate * 100,
                                  coordinator.metrics.framesDeduplicated,
                                  coordinator.metrics.totalFramesCaptured)
                )
                MenuMetricRow(
                    label: L("隐私拦截", "Privacy Blocked"),
                    value: L("\(coordinator.metrics.framesPrivacyBlocked) 次", "\(coordinator.metrics.framesPrivacyBlocked)")
                )
                MenuMetricRow(
                    label: L("内存 / 散热", "RAM / Thermal"),
                    value: String(format: "%.1f MB · %@", coordinator.metrics.appMemoryMB, coordinator.metrics.lastThermalState)
                )
                MenuMetricRow(
                    label: L("GPU 大脑 (MLX)", "GPU Brain (MLX)"),
                    value: coordinator.metrics.brainLoaded
                        ? L("已加载 (爆发态)", "Loaded (Burst)")
                        : (coordinator.brainServerReachable ? L("待命 (已卸载)", "Standby (Unloaded)") : L("未启动", "Offline"))
                )
            }

            Divider()

            HStack(spacing: 8) {
                Button {
                    if coordinator.isMonitoring {
                        coordinator.stopMonitoring()
                    } else {
                        coordinator.startMonitoring()
                    }
                } label: {
                    Text(coordinator.isMonitoring ? L("暂停监听", "Pause") : L("启动监听", "Start"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button(L("立即采样", "Capture Now")) {
                    Task { await coordinator.captureSingleScreenTick() }
                }
                .buttonStyle(.bordered)
            }

            HStack {
                Button(L("打开主控制台", "Open Console")) {
                    openWindow(id: "main-console")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.accentColor)

                Spacer()

                Button(L("退出", "Quit")) {
                    coordinator.stopMonitoring()
                    NSApp.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(width: 330)
    }
}

private struct MenuMetricRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .lineLimit(1)
        }
    }
}
