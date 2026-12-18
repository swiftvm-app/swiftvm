import AppKit
import SwiftVMProtocol

extension AppModel {
    /// Saves a machine as a template for a menu command, under the next free name, and shows the
    /// Templates window: that is where the template turns up and can be given a name, and where it says
    /// so if it couldn't be saved. To another disk the saving takes a while, and whoever has closed
    /// the window by then hears of a failure wherever the machine's errors are shown.
    func saveTemplateReportingErrors(of machine: MachineSnapshot, at snapshot: VMSnapshot? = nil) {
        windows.showTemplates()
        isShowingTemplates = true
        Task {
            do {
                _ = try await client.connection.send(.init(
                    command: .saveTemplate, machine: machine.id.uuidString, snapshot: snapshot?.id.uuidString
                ))
            } catch {
                let problem = VMErrorInfo(title: "Couldn't save “\(machine.name)” as a template", message: error.localizedDescription)
                if isShowingTemplates {
                    client.templateError = problem
                } else {
                    client.report(problem, for: machine.id)
                }
            }
        }
    }

    func revealInFinder(_ template: VMTemplate) {
        guard let url = client.host?.templates.first(where: { $0.id == template.id })?.url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
