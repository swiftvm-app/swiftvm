import SwiftVMProtocol
import VZEngine

/// What to tell someone who is looking for a USB device that isn't in the list.
public enum USBDevicesHint {
    /// macOS decides which app a USB device is used with, and asks the person at the Mac.
    public static var howToGiveOne: String {
        "To use a USB device in a virtual machine, plug it in and choose “Use with \(AppIdentity.current.name)” for it in the Virtual Machine Accessories menu, in the menu bar."
    }
}

extension MachineHost {
    /// Asks macOS which USB devices it has given the app, in a copy that is signed to be given any.
    func startUSBDevices() {
        guard USBAccessoryService.isEntitled else {
            usb.availability = .notSigned
            return
        }
        Task {
            do {
                try await usbAccessories.start()
                usb.availability = .available
            } catch {
                usb.availability = .failed(error.localizedDescription)
            }
        }
    }
}
