import SwiftUI

/// 接続情報を手で入れる・消す画面。ふだんはMacの scripts/push_connection.sh が送り込む。
struct DashboardConnectionView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var baseURL = ""
    @State private var clientId = ""
    @State private var clientSecret = ""
    @State private var failed = false
    @State private var confirmDelete = false

    var body: some View {
        Form {
            Section {
                TextField("https://…", text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                TextField("Client ID", text: $clientId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Client Secret", text: $clientSecret)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("dashboardの接続情報")
            } footer: {
                if failed {
                    Text("入力を確かめてください（URLは https で始まります）。").foregroundStyle(.red)
                } else {
                    Text("Cloudflare Accessのサービストークン（workout-log-ios）です。端末のKeychainだけに保存し、バックアップには含まれません。")
                }
            }
            Section {
                Button("保存") {
                    if DashboardSync.shared.saveConnection(baseURL: baseURL, clientId: clientId, clientSecret: clientSecret) {
                        failed = false
                        dismiss()
                        Task { await DashboardSync.shared.syncNow() }
                    } else {
                        failed = true
                    }
                }
                .disabled(baseURL.isEmpty || clientId.isEmpty || clientSecret.isEmpty)
            }
            if DashboardSync.shared.isConfigured {
                Section {
                    Button("接続情報を削除", role: .destructive) { confirmDelete = true }
                        .confirmationDialog("接続情報を削除します。記録は端末に残ります。", isPresented: $confirmDelete, titleVisibility: .visible) {
                            Button("削除", role: .destructive) {
                                DashboardSync.shared.clearConnection()
                                dismiss()
                            }
                        }
                }
            }
        }
        .navigationTitle("dashboardの接続")
        .navigationBarTitleDisplayMode(.inline)
    }
}
