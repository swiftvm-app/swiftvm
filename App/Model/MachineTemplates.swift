import AppKit
import SwiftVMProtocol
import VMCore

extension AppModel {
    /// Saves a machine as a template for a menu command, under the next free name, and shows the
    /// Templates window: that is where the template turns up and can be given a name, and where it says
    /// so if it couldn't be saved. To another disk the saving takes a while, and whoever has closed
    /// the window by then hears of a failure wherever the machine's errors are shown.
    func saveTemplateReportingErrors(of machine: VirtualMachine, at snapshot: VMSnapshot? = nil) {
        windows.showTemplates()
        isShowingTemplates = true
        Task {
            do {
                try await host.saveTemplate(of: machine, at: snapshot)
            } catch is CancellationError {
                // Called off by whoever started it.
            } catch {
                let problem = VMErrorInfo(title: "Couldn't save “\(machine.name)” as a template", message: error.localizedDescription)
                if isShowingTemplates {
                    host.templateProblem = problem
                } else {
                    machine.lastError = problem
                }
            }
        }
    }

    func revealInFinder(_ template: VMTemplate) {
        guard let url = host.templateURL(for: template) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
