import SwiftUI

struct ConversationResumePlaceholder: View {
    let paneId: UUID
    let reference: ExternalConversationReference
    @Bindable var sessionStore: SessionStore
    @State private var error: String?
    @State private var running = false
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath").font(.system(size: 24))
            Text(reference.id.provider.displayName).font(.headline)
            Text(L10n.shared.conversationPending).font(.caption).foregroundStyle(.secondary)
            Button(L10n.shared.conversationResume) {
                running = true
                task = Task {
                    error = await sessionStore.resumeExternalConversation(reference)
                    running = false
                    await sessionStore.externalSessions.clear()
                }
            }
            .disabled(running || !reference.isValid)
            if running { ProgressView().controlSize(.small) }
            if let message = error ?? sessionStore.conversationErrors[paneId] { Text(message).font(.caption).foregroundStyle(.red) }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDisappear { task?.cancel() }
    }
}

struct ExternalConversationView: View {
    @Bindable var sessionStore: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var provider: AgentProvider?
    @State private var onlyProject = false
    @State private var offset = 0
    @State private var page: ExternalSessionPage?
    @State private var selected: ExternalConversationID?
    @State private var loading = false
    @State private var resuming = false
    @State private var error: String?
    @State private var refreshTask: Task<Void, Never>?
    @State private var resumeTask: Task<Void, Never>?
    @State private var revision = UUID()

    private struct Filter: Equatable {
        let query: String
        let provider: AgentProvider?
        let project: String?
        let offset: Int
        let revision: UUID
    }

    private var filter: Filter {
        Filter(query: query, provider: provider,
               project: onlyProject ? sessionStore.activeSession?.projectPath : nil,
               offset: offset, revision: revision)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.shared.conversations).font(.headline)
            Text(L10n.shared.conversationPrivacy).font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField(L10n.shared.conversationSearch, text: $query).textFieldStyle(.roundedBorder)
                Picker(L10n.shared.agentProvider, selection: $provider) {
                    Text(L10n.shared.conversationAllProviders).tag(AgentProvider?.none)
                    ForEach(ExternalSessionIndex.supportedProviders, id: \.self) {
                        Text($0.displayName).tag(Optional($0))
                    }
                }.labelsHidden().frame(width: 145)
            }
            Toggle(L10n.shared.conversationCurrentProject, isOn: $onlyProject)
                .toggleStyle(.checkbox)
                .disabled(sessionStore.activeSession?.projectPath == nil)
            if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let page, !page.sessions.isEmpty {
                List(page.sessions, selection: $selected) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(item.title).lineLimit(1)
                            Spacer()
                            Text(item.id.provider.displayName).font(.caption).foregroundStyle(.secondary)
                        }
                        HStack {
                            Text(ShellSafety.sanitizeForDisplay(item.directory)).lineLimit(1)
                            Spacer()
                            Text(item.updatedAt, style: .date).environment(\.locale, L10n.shared.locale)
                        }.font(.caption).foregroundStyle(.secondary)
                        if !page.availableDirectories.contains(item.directory) {
                            Text(L10n.shared.conversationMissingDirectory).font(.caption).foregroundStyle(.orange)
                        }
                    }
                    .tag(item.id)
                }
                .listStyle(.inset)
            } else {
                Text(L10n.shared.conversationEmpty).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let page, page.truncated || !page.unavailableProviders.isEmpty {
                Text(L10n.shared.conversationLimited).font(.caption).foregroundStyle(.orange)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Button(L10n.shared.conversationPrevious) { offset = max(0, offset - 50) }.disabled(offset == 0)
                Button(L10n.shared.conversationNext) { if let next = page?.nextOffset { offset = next } }
                    .disabled(page?.nextOffset == nil)
                Spacer()
                Button(L10n.shared.conversationClear) {
                    refreshTask?.cancel()
                    Task { await sessionStore.externalSessions.clear(); revision = UUID() }
                    selected = nil
                }.disabled(loading || resuming)
                Button(L10n.shared.conversationRefresh) { startRefresh() }.disabled(loading || resuming)
                Button(L10n.shared.conversationResume) { startResume() }
                    .buttonStyle(.borderedProminent)
                    .disabled(loading || resuming || selected == nil ||
                              page?.sessions.contains(where: { $0.id == selected && page?.availableDirectories.contains($0.directory) == true }) != true)
            }
        }
        .padding(16)
        .frame(width: 650, height: 460)
        .task(id: filter) {
            let requested = filter
            let result = await sessionStore.externalSessions.page(provider: requested.provider, project: requested.project,
                                                                 query: requested.query, offset: requested.offset)
            guard !Task.isCancelled, requested == filter else { return }
            page = result
            if !result.sessions.contains(where: { $0.id == selected }) { selected = nil }
        }
        .onChange(of: query) { offset = 0 }
        .onChange(of: provider) { offset = 0 }
        .onChange(of: onlyProject) { offset = 0 }
        .onAppear { startRefresh() }
        .onDisappear {
            refreshTask?.cancel()
            resumeTask?.cancel()
            Task { await sessionStore.externalSessions.clear() }
        }
    }

    private func startRefresh() {
        refreshTask?.cancel()
        loading = true
        error = nil
        let home = FileManager.default.homeDirectoryForCurrentUser
        let environment = ProcessInfo.processInfo.environment
        refreshTask = Task {
            let roots = await Task.detached(priority: .utility) {
                ExternalSessionRoots(home: home, environment: environment)
            }.value
            do {
                try Task.checkCancellation()
                try await sessionStore.externalSessions.refresh(roots: roots)
                try Task.checkCancellation()
                offset = 0
                revision = UUID()
            } catch is CancellationError { return }
            catch { self.error = L10n.shared.conversationUnavailable }
            loading = false
        }
    }

    private func startResume() {
        guard let selected, let reference = page?.references[selected] else { return }
        resuming = true
        error = nil
        resumeTask = Task {
            error = await sessionStore.resumeExternalConversation(reference)
            resuming = false
            if error == nil && !Task.isCancelled { dismiss() }
        }
    }
}
