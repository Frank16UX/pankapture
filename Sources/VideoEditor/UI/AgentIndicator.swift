import DesignSystem
import SwiftUI

/// Shows on the preview while an agent edits this recording (PRD AG-3):
/// what it's doing, and Stop, which makes its later calls fail until
/// Resume. Each agent edit is one undo step, so ⌘Z takes any of them back.
struct AgentIndicator: View {
    @Bindable var model: VideoEditorModel

    var body: some View {
        ZStack(alignment: .top) {
            if model.isAgentPresent || model.isAgentStopped {
                content
                    .padding(.horizontal, PK.Spacing.m)
                    .padding(.vertical, PK.Spacing.s)
                    .pkSurface()
                    .padding(PK.Spacing.m)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(PK.Motion.emphasized, value: model.isAgentPresent || model.isAgentStopped)
    }

    private var content: some View {
        HStack(spacing: PK.Spacing.s) {
            Image(systemName: model.isAgentStopped ? "pause.circle.fill" : "sparkles")
                .foregroundStyle(model.isAgentStopped ? Color.secondary : Color.accentColor)
                .symbolEffect(.pulse, isActive: model.agentActivity != nil)
                .accessibilityHidden(true)
            Text(title)
                .font(.callout)
                .lineLimit(1)
                .contentTransition(.opacity)
            if model.isAgentStopped {
                Button("Resume") { model.resumeAgent() }
                    .controlSize(.small)
                    .help("Let the agent edit this recording again")
            } else {
                Button("Stop") { model.stopAgent() }
                    .controlSize(.small)
                    .help("Refuse the agent's next edits to this recording. ⌘Z undoes the ones it made.")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        if model.isAgentStopped { return "Agent edits stopped" }
        if let activity = model.agentActivity { return "Agent: \(activity)…" }
        return "An agent is editing"
    }
}
