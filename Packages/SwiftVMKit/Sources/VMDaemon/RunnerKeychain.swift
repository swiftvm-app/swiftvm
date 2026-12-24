import Foundation
import Security
import SwiftVMProtocol

/// Keeps the GitHub tokens of the repositories that are served in the background. Tests have their own.
struct RunnerKeychain: Sendable {
    /// `nil` if there is none for this repository.
    var read: @Sendable (_ repository: String) async throws -> String?
    /// Saves a token, or with `nil` deletes the one that is there.
    var save: @Sendable (_ token: String?, _ repository: String) async throws -> Void

    /// The person's login keychain. The items belong to one data folder, as the daemon does.
    static func login(service: String = "\(DaemonService().label).runners") -> Self {
        Self(
            read: { repository in
                try await offMainActor {
                    var query = item(service, repository)
                    query[kSecReturnData] = true
                    var found: CFTypeRef?
                    let status = SecItemCopyMatching(query as CFDictionary, &found)
                    if status == errSecItemNotFound { return nil }
                    try check(status)
                    return (found as? Data).map { String(decoding: $0, as: UTF8.self) }
                }
            },
            save: { token, repository in
                try await offMainActor {
                    // A new item rather than a change to the old one: that one may have been made by a copy
                    // of SwiftVM with another signature, and macOS would ask the person about it.
                    let deletion = SecItemDelete(item(service, repository) as CFDictionary)
                    if deletion != errSecItemNotFound { try check(deletion) }
                    guard let token else { return }
                    var new = item(service, repository)
                    new[kSecAttrLabel] = "SwiftVM: GitHub token for \(repository)"
                    new[kSecValueData] = Data(token.utf8)
                    try check(SecItemAdd(new as CFDictionary, nil))
                }
            }
        )
    }

    private static func item(_ service: String, _ repository: String) -> [CFString: Any] {
        // GitHub doesn't tell upper from lower case in a name, and the keychain does.
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: repository.lowercased()]
    }

    private static func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        throw RunnerProblem("The keychain didn't allow it: \(reason)")
    }

    /// The keychain may ask the person to unlock it, and answers only once they have.
    private static func offMainActor<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(with: Result { try work() }) }
        }
    }
}
