import AppCore
import DesignSystem
import Sharing
import SwiftUI

/// Settings ▸ Sharing (PRD SH-1, SH-4): connects the owner's site with a
/// device token kept in the Keychain, and sets who can watch new shares.
struct SharingSettingsView: View {
    @Bindable private var center = ShareCenter.shared
    @State private var address = ""
    @State private var email = ""
    @State private var password = ""
    @State private var isWorking = false
    @State private var error: String?

    var body: some View {
        Form {
            if center.isConnected, let site = center.site {
                Section {
                    LabeledContent("Site") {
                        Link(site.host ?? site.absoluteString, destination: site)
                    }
                    LabeledContent("Published videos", value: "\(center.records.count)")
                    HStack {
                        Spacer()
                        Button("Disconnect") {
                            Task {
                                isWorking = true
                                await center.disconnect()
                                isWorking = false
                            }
                        }
                        .disabled(isWorking)
                    }
                } footer: {
                    Text("Disconnecting signs this Mac out of your site. Published videos stay online; manage them on the site.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    TextField("Site address", text: $address, prompt: Text("videos.example.com"))
                        .textContentType(.URL)
                    TextField("Email", text: $email)
                        .textContentType(.username)
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                    HStack {
                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.callout)
                                .foregroundStyle(.red)
                        }
                        Spacer()
                        if isWorking { ProgressView().controlSize(.small) }
                        Button("Connect", action: connect)
                            .disabled(isWorking || ShareCenter.siteURL(from: address) == nil || email.isEmpty || password.isEmpty)
                            .keyboardShortcut(.defaultAction)
                    }
                } header: {
                    Text("Your Sharing Site")
                } footer: {
                    Text("Export ▸ Publish to Site uploads to your own site, only when you choose it. This Mac keeps only a sign-in it can revoke, in the Keychain; your password isn't saved.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("Who can watch", selection: $center.defaults.access) {
                    Text("Anyone with the link").tag(VideoAccess.link)
                    Text("Invited people only").tag(VideoAccess.invited)
                }
                Toggle("Allow download", isOn: $center.defaults.allowDownload)
                Toggle("Allow comments", isOn: $center.defaults.allowComments)
                Picker("Highest version", selection: $center.defaults.highest) {
                    Text("2160p").tag(2160)
                    Text("1440p").tag(1440)
                    Text("1080p").tag(1080)
                }
            } header: {
                Text("New Shares")
            } footer: {
                Text("Each publish can change these. Versions are never bigger than the recording.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { if address.isEmpty { address = center.site?.host ?? "" } }
    }

    private func connect() {
        guard let site = ShareCenter.siteURL(from: address) else { return }
        isWorking = true
        error = nil
        Task {
            do {
                try await center.connect(site: site, email: email, password: password,
                                         deviceName: Host.current().localizedName ?? "Mac")
                password = ""
                center.resumeUploads()
            } catch {
                self.error = error.localizedDescription
            }
            isWorking = false
        }
    }
}
