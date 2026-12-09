import SwiftUI

struct AzureSettingsView: View {
    var onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var resource = ""
    @State private var key = ""
    @State private var saveFailed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Resource name", text: $resource)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Key", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Azure Speech")
                } footer: {
                    if saveFailed {
                        Text("Couldn't store the key in the Keychain.").foregroundStyle(.red)
                    }
                    Text("Used to generate subtitles. The resource name is the first part of https://<name>.cognitiveservices.azure.com (pasting the whole address works too). The key is stored in the Keychain on this device. When you generate subtitles, the current audio file is uploaded to Azure.")
                }
                if AzureCredentialStore.load() != nil {
                    Section {
                        Button("Remove saved credentials", role: .destructive) {
                            AzureCredentialStore.clear()
                            resource = ""
                            key = ""
                        }
                    }
                }
            }
            .navigationTitle("Azure")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let r = AzureCredentialStore.normalizedResource(resource)
                        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !r.isEmpty, !k.isEmpty else { return }
                        guard AzureCredentialStore.save(AzureCredentials(key: k, resource: r)) else {
                            saveFailed = true
                            return
                        }
                        dismiss()
                        onSaved()
                    }
                    .disabled(resource.trimmingCharacters(in: .whitespaces).isEmpty
                              || key.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            if let c = AzureCredentialStore.load() { resource = c.resource; key = c.key }
        }
    }
}
