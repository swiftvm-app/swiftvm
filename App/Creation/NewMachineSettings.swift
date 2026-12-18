import AppKit
import SwiftVMProtocol

/// Whether extra fields are expanded. Raw values preserve the saved preference.
enum NewMachineMode: String {
    case simple = "Simple"
    case advanced = "Advanced"

    /// The forms scroll within the same space when the source changes.
    var formHeight: CGFloat { self == .simple ? 480 : 680 }
}

/// The form keeps the same edits when Advanced is collapsed.
struct MacMachineSettings {
    var cpuCount: Int
    var memoryGigabytes: Double
    var diskGigabytes: Int
    var userName: String
    var fullName = NSFullUserName()
    var password = ""
    var logsInAutomatically = true
    var installsSSHKey = true
    var location: URL?

    init(defaults: HostSnapshot.Recommendation) {
        cpuCount = defaults.cpuCount
        memoryGigabytes = Double(defaults.memorySize >> 30)
        diskGigabytes = Int(defaults.diskCapacity >> 30)
        userName = defaults.userName ?? NSUserName()
    }

    var account: ControlRequest.CreateParameters {
        .init(distribution: ControlRequest.CreateParameters.macOS, user: userName.trimmingCharacters(in: .whitespaces),
              password: password.isEmpty ? nil : password, installsSSHKey: installsSSHKey,
              fullName: fullName, logsInAutomatically: logsInAutomatically)
    }

    func request(name: String, image: ControlResponse.RestoreImage, file: URL?) -> ControlRequest.CreateParameters {
        var form = image.supportsProvisioning ? account : .init(distribution: ControlRequest.CreateParameters.macOS, installsSSHKey: false)
        form.name = name
        form.restoreImagePath = file?.path
        form.cpuCount = max(cpuCount, image.minimumCPUCount ?? 2)
        form.memoryGigabytes = max(Int(memoryGigabytes), image.minimumMemoryGigabytes)
        form.diskGigabytes = diskGigabytes
        form.location = location?.path
        return form
    }
}

extension ControlResponse.RestoreImage {
    var minimumMemoryGigabytes: Int {
        let gibibyte: UInt64 = 1 << 30
        return Int(((minimumMemorySize ?? 4 * gibibyte) + gibibyte - 1) / gibibyte)
    }
}

/// Untouched hardware stays exactly as saved in the template, even between whole GiB.
struct TemplateMachineSettings {
    var cpuCount: Int
    var memoryGigabytes: Double
    var diskGigabytes: Int
    var startsWhenReady = true
    var location: URL?

    init(template: VMTemplate) {
        cpuCount = template.configuration.cpuCount
        memoryGigabytes = Double(Self.memoryGigabytes(of: template))
        diskGigabytes = Self.diskGigabytes(of: template)
    }

    static func memoryGigabytes(of template: VMTemplate) -> Int {
        max(Int(template.configuration.memorySize >> 30), 1)
    }

    static func diskGigabytes(of template: VMTemplate) -> Int {
        let gibibyte: UInt64 = 1 << 30
        return Int(((template.configuration.systemDisk?.capacity ?? 0) + gibibyte - 1) / gibibyte)
    }

    func request(name: String, template: VMTemplate) -> ControlRequest.CreateParameters {
        .init(
            distribution: "", name: name, cpuCount: cpuCount,
            memoryGigabytes: Int(memoryGigabytes) == Self.memoryGigabytes(of: template) ? nil : Int(memoryGigabytes),
            diskGigabytes: diskGigabytes > Self.diskGigabytes(of: template) ? diskGigabytes : nil,
            location: location?.path, template: template.id.uuidString, start: startsWhenReady
        )
    }
}
