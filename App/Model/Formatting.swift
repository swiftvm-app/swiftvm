import Foundation
import SwiftVMProtocol

/// Text formatting shared by the menu bar panel and the machine windows.
enum Formatting {
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        return formatter
    }()

    /// A size such as `7.47 GB`, `135.1 MB` or `Zero KB`.
    static func bytes(_ value: UInt64) -> String {
        byteFormatter.string(fromByteCount: Int64(clamping: value))
    }

    /// `4 CPU · 8 GB RAM`
    static func hardware(of configuration: VMConfiguration) -> String {
        "\(configuration.cpuCount) CPU · \(bytes(configuration.memorySize)) RAM"
    }

    /// `23.4% CPU · 3.1 GB`, the processor's share in percent of one of this Mac's cores.
    static func usage(_ usage: ResourceUsage) -> String {
        "\(MachineUsage.percent(usage.cpuPercent)) CPU · \(bytes(usage.memoryBytes))"
    }

    /// `23% · 3.1 GB`: short enough for a toolbar, with the processor's share in whole percent.
    static func compactUsage(_ usage: ResourceUsage) -> String {
        let percent = usage.cpuPercent.isFinite ? Int(max(usage.cpuPercent, 0).rounded()) : 0
        return "\(percent)% · \(bytes(usage.memoryBytes))"
    }

    /// `4 CPU · 8 GB RAM · 7.47 GB of 1 TB · macOS 27.0.1 (26A434)`
    static func summary(of machine: MachineSnapshot) -> String {
        let configuration = machine.configuration
        var parts = [hardware(of: configuration)]
        if configuration.totalDiskCapacity > 0 {
            parts.append("\(bytes(machine.allocatedDiskSize)) of \(bytes(configuration.totalDiskCapacity))")
        }
        parts.append(configuration.os.summary)
        return parts.joined(separator: " · ")
    }

    static func guestToolsDetail(_ progress: GuestToolsProgress) -> String {
        guard let fraction = progress.fraction else { return progress.status }
        return "\(progress.status) · \(Int((fraction * 100).rounded()))%"
    }

    static func guestToolsStatus(_ progress: GuestToolsProgress) -> String {
        guard let fraction = progress.fraction else { return progress.status + "…" }
        return "\(progress.status)… \(Int((fraction * 100).rounded()))%"
    }

    static func transferTitle(_ transfer: FileTransferProgress) -> String {
        let direction = transfer.direction == .toGuest ? "to guest" : "from guest"
        if transfer.itemCount == 1, let name = transfer.itemName {
            return "Copying “\(name)” \(direction)"
        }
        return "Copying \(transfer.itemCount) \(transfer.itemCount == 1 ? "item" : "items") \(direction)"
    }

    static func transferDetail(_ transfer: FileTransferProgress) -> String? {
        if let totalBytes = transfer.totalBytes, let fraction = transfer.fraction {
            let sent = min(transfer.bytesTransferred, totalBytes)
            return "\(bytes(sent)) of \(bytes(totalBytes)) · \(Int((fraction * 100).rounded()))%"
        }
        var parts: [String] = []
        if transfer.itemCount > 1, transfer.completedItems > 0 {
            parts.append("\(transfer.completedItems) of \(transfer.itemCount) items")
        }
        if transfer.bytesTransferred > 0 {
            parts.append(bytes(transfer.bytesTransferred))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func transferStatus(_ transfer: FileTransferProgress) -> String {
        let title = transferTitle(transfer)
        if let fraction = transfer.fraction {
            return "\(title)… \(Int((fraction * 100).rounded()))%"
        }
        if let detail = transferDetail(transfer) {
            return "\(title)… · \(detail)"
        }
        return title + "…"
    }
}

extension VMState {
    /// Short description for accessibility and tooltips.
    var label: String {
        switch self {
        case .stopped: "Stopped"
        case .starting: "Starting"
        case .running: "Running"
        case .paused: "Paused"
        case .suspending: "Suspending"
        case .suspended: "Suspended"
        case .restoring: "Resuming"
        case .stopping: "Shutting Down"
        }
    }
}
