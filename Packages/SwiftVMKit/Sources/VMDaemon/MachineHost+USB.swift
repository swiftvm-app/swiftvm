import SwiftVMProtocol
import VZEngine

extension MachineHost {
    /// Asks macOS which USB devices it has given the app, in a copy that is signed to be given any.
    func startUSBDevices() {
        guard USBAccessoryService.isEntitled else {
            usb.availability = .notSigned
            return
        }
        guard #available(macOS 27, *) else {
            usb.availability = .failed("handing a USB device to a virtual machine takes macOS 27 or later.")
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
