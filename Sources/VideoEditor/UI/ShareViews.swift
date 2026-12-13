import DesignSystem
import Sharing
import SwiftUI

/// Where the Export sheet sends the video. Publishing happens only when the
/// person picks it here (PRD SH-2).
enum ExportTarget: String, CaseIterable, Identifiable {
    case file, site
    var id: Self { self }
    var title: String {
        switch self {
        case .file: "Save to File"
        case .site: "Publish to Site"
        }
    }
}

/// The Export sheet's Publish to Site pane (PRD SH-2, SH-4): who can watch,
/// then Publish. Publishing again replaces the video at the same link (SH-5).
struct PublishPane: View {
    @Bindable var model: VideoEditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var settings = ShareSettings(title: "")
    @State private var hasPassword = false
    @State private var expires = false

    private var center: ShareCenter { model.shareCenter }
    private var isUpdate: Bool { model.shareRecord != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if center.isConnected {
                form
            } else {
                notConnected
            }
            HStack {
                if let record = model.shareRecord {
                    Button("Copy Link") { model.copyShareLink() }
                    Link("Open on Site", destination: record.url)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isUpdate ? "Update" : "Publish") {
                    var settings = settings
                    if !hasPassword {
                        settings.password = nil
                        settings.removesPassword = model.shareRecord?.hasPassword == true
                    }
                    if !expires { settings.expiresAt = nil }
                    model.shareOnline(settings)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!center.isConnected || model.media == nil || model.isSharing
                    || settings.title.trimmingCharacters(in: .whitespaces).isEmpty
                    || (hasPassword && model.shareRecord?.hasPassword != true && (settings.password ?? "").count < 4))
            }
            .padding([.horizontal, .bottom], PK.Spacing.l)
        }
        .onAppear {
            settings = model.shareSettingsDraft()
            hasPassword = model.shareRecord?.hasPassword == true
            expires = settings.expiresAt != nil
        }
    }

    private var form: some View {
        Form {
            Section {
                TextField("Title", text: $settings.title)
                TextField("Summary", text: $settings.summary, axis: .vertical)
                    .lineLimit(2...5)
            } footer: {
                if let record = model.shareRecord {
                    Text("Updating replaces the video at \(record.url.absoluteString). Its comments stay.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Who Can Watch") {
                Picker("Access", selection: $settings.access) {
                    Text("Anyone with the link").tag(VideoAccess.link)
                    Text("Invited people only").tag(VideoAccess.invited)
                }
                Toggle("Password", isOn: $hasPassword)
                if hasPassword {
                    SecureField(model.shareRecord?.hasPassword == true ? "Keep the current password" : "At least 4 characters",
                                text: Binding(get: { settings.password ?? "" }, set: { settings.password = $0.isEmpty ? nil : $0 }))
                }
                Toggle("Link expires", isOn: $expires)
                if expires {
                    DatePicker("Expires", selection: Binding(
                        get: { settings.expiresAt ?? .now.addingTimeInterval(7 * 24 * 3600) },
                        set: { settings.expiresAt = $0 }
                    ), in: Date.now..., displayedComponents: [.date])
                }
                Toggle("Allow download", isOn: $settings.allowDownload)
                Toggle("Allow comments", isOn: $settings.allowComments)
            }

            Section {
                Picker("Highest version", selection: $settings.highest) {
                    Text("2160p").tag(2160)
                    Text("1440p").tag(1440)
                    Text("1080p").tag(1080)
                }
            } footer: {
                Text("Every smaller version is made too, and 1080p goes up first. The link is copied as soon as publishing starts; the page says the video is processing until it can play.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: expires) { _, on in
            if on, settings.expiresAt == nil { settings.expiresAt = .now.addingTimeInterval(7 * 24 * 3600) }
        }
    }

    private var notConnected: some View {
        VStack(alignment: .leading, spacing: PK.Spacing.m) {
            Label("Connect your sharing site first", systemImage: "link.badge.plus")
                .font(.headline)
            Text("Settings ▸ Sharing takes your site's address and your owner email and password. This Mac keeps only a sign-in it can revoke.")
                .foregroundStyle(.secondary)
            SettingsLink { Text("Open Settings…") }
        }
        .padding(PK.Spacing.l)
    }
}

/// Bottom status over the preview while a share runs, and when it ends (SH-3).
struct ShareStatusView: View {
    @Bindable var model: VideoEditorModel

    var body: some View {
        ZStack(alignment: .bottom) {
            if let job = model.shareJob, model.exportState == .idle {
                content(job)
                    .padding(PK.Spacing.l)
                    .frame(maxWidth: 620)
                    .pkSheetSurface()
                    .padding(PK.Spacing.m)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(PK.Motion.emphasized, value: model.shareJob == nil)
    }

    @ViewBuilder private func content(_ job: ShareCenter.Job) -> some View {
        HStack(alignment: .center, spacing: PK.Spacing.m) {
            Image(systemName: icon(job.phase))
                .font(.title2)
                .foregroundStyle(tint(job.phase))
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: PK.Spacing.xs) {
                Text(headline(job))
                    .font(.headline)
                if job.phase.isRunning {
                    ProgressView(value: job.phase.fraction)
                        .accessibilityLabel("Publishing progress")
                }
                Text(detail(job))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: PK.Spacing.m)
            HStack(spacing: PK.Spacing.s) {
                if model.shareRecord != nil {
                    Button("Copy Link") { model.copyShareLink() }
                }
                if job.phase.isRunning {
                    Button("Cancel") { model.cancelSharing() }
                } else {
                    if case .finished = job.phase { Button("Open") { model.openShareLink() } }
                    Button("Dismiss") { model.dismissShareStatus() }
                }
            }
        }
    }

    private func headline(_ job: ShareCenter.Job) -> String {
        switch job.phase {
        case .failed: "Publishing Failed"
        case .finished: "Published"
        default: job.isPlayable ? "Viewers can watch now" : "Publishing “\(job.title)”"
        }
    }

    private func detail(_ job: ShareCenter.Job) -> String {
        switch job.phase {
        case .starting: "Creating the video on your site…"
        case .encoding: "Making each version on this Mac. The link is already copied."
        case .uploading: job.isPlayable ? "Uploading the other versions…" : "Uploading 1080p first…"
        case .finished: model.shareRecord?.url.absoluteString ?? "Every version is up."
        case .failed(let message): message
        }
    }

    private func icon(_ phase: ShareCenter.Phase) -> String {
        switch phase {
        case .failed: "exclamationmark.triangle.fill"
        case .finished: "checkmark.circle.fill"
        default: "icloud.and.arrow.up"
        }
    }

    private func tint(_ phase: ShareCenter.Phase) -> Color {
        switch phase {
        case .failed: .red
        case .finished: .green
        default: .accentColor
        }
    }
}
