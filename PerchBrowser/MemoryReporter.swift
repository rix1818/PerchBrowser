import Foundation

/// Optional, cheap resident-size reporting (only evaluated when the settings menu opens).
///
/// NOTE: this is the resident size of the PerchBrowser process itself. The page's own memory lives in
/// the separate `com.apple.WebKit.WebContent` process (visible in Activity Monitor).
enum MemoryReporter {
    static func residentBytes() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.resident_size) : nil
    }

    static func formattedResident() -> String {
        guard let bytes = residentBytes() else { return "n/a" }
        return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
    }
}
