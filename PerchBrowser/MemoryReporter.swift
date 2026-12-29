import Foundation

/// Optional, cheap memory reporting (only evaluated when the settings menu opens).
///
/// Reports `phys_footprint`, the figure Activity Monitor shows in its "Memory" column. `resident_size` counts
/// shared framework pages too, so it overstates what the app really costs.
///
/// NOTE: this is the PerchBrowser process itself. The page's own memory lives in the separate
/// `com.apple.WebKit.WebContent` process (visible in Activity Monitor).
enum MemoryReporter {
    static func footprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : nil
    }

    static func formattedFootprint() -> String {
        guard let bytes = footprintBytes() else { return "n/a" }
        return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
    }
}
