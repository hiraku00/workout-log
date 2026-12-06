import Foundation
import Security

/// dashboard への接続情報（Cloudflare Access の Service Token）。
struct DashboardCredentials: Codable, Equatable, Sendable {
    var baseURL: URL
    var clientId: String
    var clientSecret: String

    /// https のホストと、空でない client id / secret だけを受け付ける
    init?(baseURL: String, clientId: String, clientSecret: String) {
        let trim = { (text: String) in text.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let url = URL(string: trim(baseURL)), url.scheme == "https", url.host() != nil,
              !trim(clientId).isEmpty, !trim(clientSecret).isEmpty else { return nil }
        self.baseURL = url
        self.clientId = trim(clientId)
        self.clientSecret = trim(clientSecret)
    }
}

/// 接続情報はKeychainだけに置く（この端末限り。バックアップで他の端末に移らない）。
struct DashboardCredentialStore {
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.hiraku.WorkoutLog.dashboard",
         kSecAttrAccount as String: "default"]
    }

    func load() -> DashboardCredentials? {
        var result: CFTypeRef?
        let search = query.merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(DashboardCredentials.self, from: data)
    }

    func save(_ credentials: DashboardCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        SecItemDelete(query as CFDictionary)
        let attributes = query.merging([
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 }
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

/// Macの scripts/push_connection.sh が Documents に置いた接続情報を Keychain へ移し、ファイルを消す。
enum DashboardConnectionImporter {
    static let fileName = "workoutlog_connection.json"

    private struct File: Decodable {
        var baseURL: String
        var clientId: String
        var clientSecret: String
    }

    static func parse(_ data: Data) -> DashboardCredentials? {
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { return nil }
        return DashboardCredentials(baseURL: file.baseURL, clientId: file.clientId, clientSecret: file.clientSecret)
    }

    @discardableResult
    static func importPending(into store: DashboardCredentialStore, directory: URL = .documentsDirectory) -> DashboardCredentials? {
        let url = directory.appending(path: fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        // 読めない中身でも、secret を端末のファイルに残さない
        guard let credentials = parse(data) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        // Keychain に入らなかったときは、次に開いたときにやり直せるよう残す
        guard (try? store.save(credentials)) != nil else { return nil }
        try? FileManager.default.removeItem(at: url)
        return credentials
    }
}
