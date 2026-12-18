import SwiftVMProtocol
import VZEngine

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
