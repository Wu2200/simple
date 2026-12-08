import Foundation

struct UserScriptMetadata {
    var name: String
    var match: String
    var hasExplicitMatchRules: Bool
    var runAt: String
    var version: String?
    var namespace: String?
    var updateURL: String?
    var downloadURL: String?
}

struct UserScript: Codable {
    var id: String
    var name: String
    var matchPattern: String
    var code: String
    var isEnabled: Bool
    var runAt: String?
    var version: String?
    var namespace: String?
    var updateURL: String?
    var downloadURL: String?
    var excludedHosts: [String]?
}

struct RegisteredMenuCommand {
    let scriptId: String
    let cmdId: Int
    let caption: String
}
