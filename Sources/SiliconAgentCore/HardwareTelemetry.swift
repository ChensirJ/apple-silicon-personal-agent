import Foundation
import Darwin

/// 硬件与热管理监控器：追踪应用物理内存占用 (phys_footprint) 与 macOS 无风扇散热墙状态
public final class HardwareTelemetry: Sendable {
    public init() {}

    /// 获取当前进程真实物理内存占用（MB），对应 Activity Monitor 的 Memory 列
    public func currentMemoryFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    /// 读取 Apple Silicon 散热墙状态（针对 MacBook Air M5 无风扇被动散热调优）
    public func currentThermalState() -> ProcessInfo.ThermalState {
        ProcessInfo.processInfo.thermalState
    }

    public func thermalStateLabel() -> String {
        switch currentThermalState() {
        case .nominal: return L("冷静", "Nominal")
        case .fair: return L("温热", "Fair")
        case .serious: return L("降频保护", "Throttling")
        case .critical: return L("过热暂停", "Critical")
        @unknown default: return L("未知", "Unknown")
        }
    }

    /// 根据当前散热状态动态调节采样间隔倍率，保护无风扇 MacBook Air
    public func recommendedThrottleMultiplier() -> Double {
        switch currentThermalState() {
        case .nominal: return 1.0
        case .fair: return 1.5
        case .serious: return 3.0
        case .critical: return 6.0
        @unknown default: return 1.0
        }
    }
}
