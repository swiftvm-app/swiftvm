import Foundation
import SwiftVMProtocol

/// A picked file keeps the contents the person chose. Catalog scripts are resolved by ID at creation.
struct SetupScriptChoice: Equatable {
    let script: SetupScriptSummary
    var file: URL?
    var source: String?

    var reference: String { file?.path ?? script.id }

    func supports(_ distribution: ControlResponse.Distribution) -> Bool {
        let systems = script.systems
        return systems.isEmpty || systems.contains(distribution.distribution.lowercased()) || systems.contains(distribution.id.lowercased())
    }

    var heading: String {
        guard let category = script.category, !category.isEmpty else { return "Other" }
        if category == "desktop" { return "Desktops" }
        return category.prefix(1).uppercased() + category.dropFirst()
    }

    func matches(filter: String) -> Bool {
        let texts = [script.name, script.summary ?? "", heading, script.id]
        return filter.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            texts.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    struct Group: Identifiable {
        let title: String
        let scripts: [SetupScriptChoice]
        var id: String { title }
    }

    static func groups(of scripts: [Self], matching filter: String) -> [Group] {
        let groups = Dictionary(grouping: scripts, by: \.heading)
        func rank(_ title: String) -> Int {
            title == "Desktops" ? 0 : title == "Other" ? 2 : 1
        }
        return groups.keys.sorted { (rank($0), $0) < (rank($1), $1) }.compactMap { title in
            let matching = groups[title, default: []].filter { $0.matches(filter: filter) }
            guard !matching.isEmpty else { return nil }
            return Group(title: groups.count == 1 && title == "Other" ? "Scripts" : title, scripts: matching)
        }
    }
}

extension ControlRequest.CreateParameters {
    mutating func selectScripts(_ choices: [SetupScriptChoice]) {
        scripts = choices.map(\.reference)
        var sources: [String: String] = [:]
        for choice in choices where choice.file != nil {
            sources[choice.reference] = choice.source
        }
        scriptSources = sources.isEmpty ? nil : sources
    }
}
