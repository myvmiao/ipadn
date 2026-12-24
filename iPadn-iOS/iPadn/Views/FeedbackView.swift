import SwiftUI
import UIKit

/// Native in-app feedback form with transparent redacted diagnostics preview and direct HTTPS submission.
struct FeedbackView: View {
    @EnvironmentObject private var store: ToolStore
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var category: FeedbackCategory = .bug
    @State private var message = ""
    @State private var contact = ""
    @State private var includeSummary = true
    @State private var includeDiagnostics = false
    @State private var snapshot: FeedbackDiagnosticSnapshot?
    @State private var loadingSnapshot = false
    @State private var isSubmitting = false
    @State private var receipt: FeedbackSubmissionReceipt?
    @State private var errorMessage: String?

    @State private var copiedTicket = false
    @State private var copiedFeedback = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var activeSheet: ActiveSheet?
    @State private var exportedURL: URL?

    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case message
        case contact
    }

    private enum ActiveSheet: Identifiable {
        case preview
        case share(SharedFile)

        var id: String {
            switch self {
            case .preview: return "preview"
            case .share(let file): return "share-\(file.id.uuidString)"
            }
        }
    }

    private var trimmedMessageCount: Int {
        message.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    private var canSubmitDirectly: Bool {
        FeedbackService.isDirectSubmitConfigured
            && !isSubmitting
            && trimmedMessageCount >= FeedbackService.minMessageLength
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                categorySection
                messageSection
                contactSection
                diagnosticsSection
                submitSection
                alternativesSection
            }
            .compatibleOnChange(of: receipt) { latest in
                guard latest != nil else { return }
                withAnimation(UX.Motion.gentle(reduceMotion)) {
                    proxy.scrollTo("feedback.receipt", anchor: .center)
                }
            }
        }
        .toolPage()
        .dismissKeyboardOnBackgroundTap()
        .navigationTitle("问题反馈")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focusedField = nil }
                    .compatFontWeight(.semibold)
            }
        }
        .task {
            await loadSnapshotIfNeeded()
        }
        .onDisappear {
            copyResetTask?.cancel()
        }
        .sheet(item: $activeSheet, onDismiss: {
            if let url = exportedURL {
                exportedURL = nil
                TemporaryExportSweeper.scheduleDelayedRemoval(of: url)
            }
        }) { sheet in
            switch sheet {
            case .preview:
                FeedbackDiagnosticsPreviewSheet(
                    snapshot: snapshot,
                    includeSummary: includeSummary,
                    includeDiagnostics: includeDiagnostics,
                    loading: loadingSnapshot
                )
                .compatibleFormSheetSizing()
            case .share(let file):
                ShareSheet(items: [file.url])
            }
        }
    }

    // MARK: - Sections

    private func receiptCard(_ receipt: FeedbackSubmissionReceipt) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(UX.Semantic.positiveText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("反馈已提交")
                    .font(.subheadline.weight(.semibold))
                Text("感谢反馈，开发者已收到你的消息。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text("反馈编号")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: receipt.ticketID)
                        .font(.caption.monospaced().weight(.semibold))
                        .textSelection(.enabled)
                    Button {
                        copyTicket(receipt.ticketID)
                    } label: {
                        CopyFeedbackIcon(copied: copiedTicket, font: .caption, idleColor: .secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("复制编号"))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: UX.Radius.inset, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: UX.Radius.inset, style: .continuous)
                .strokeBorder(UX.Semantic.positiveText.opacity(0.28), lineWidth: 0.75)
        )
        .id("feedback.receipt")
        .accessibilityIdentifier("feedback.receipt")
    }

    private var categorySection: some View {
        Section {
            CompatChipFlow(spacing: 8) {
                ForEach(FeedbackCategory.allCases) { item in
                    let selected = category == item
                    Button {
                        guard category != item else { return }
                        UX.feedback()
                        withAnimation(UX.Motion.interactive(reduceMotion)) {
                            category = item
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: item.symbol)
                                .font(.caption.weight(.semibold))
                            Text(verbatim: item.title)
                                .font(.subheadline.weight(.medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(minHeight: 36)
                        .foregroundStyle(selected ? UX.onAccent : Color.primary)
                        .background(
                            selected ? UX.buttonTint : Color(.tertiarySystemFill),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(TactilePillButtonStyle())
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("feedback.category.\(item.rawValue)")
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("反馈类型")
        }
    }

    private var messageSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                CompatMultilineTextField(title: "请描述你遇到的问题、复现步骤或改进建议…", text: $message)
                    .compatMultilineLineLimit(5...10)
                .focused($focusedField, equals: .message)
                .compatibleOnChange(of: message) { updated in
                    if updated.count > FeedbackService.maxMessageLength {
                        message = String(updated.prefix(FeedbackService.maxMessageLength))
                    }
                    if errorMessage != nil { errorMessage = nil }
                }
                .accessibilityIdentifier("feedback.message")

                HStack {
                    if trimmedMessageCount > 0 && trimmedMessageCount < FeedbackService.minMessageLength {
                        Text("至少输入 4 个字")
                            .font(.caption)
                            .foregroundStyle(UX.Semantic.warningText)
                    }
                    Spacer()
                    Text(verbatim: "\(trimmedMessageCount) / \(FeedbackService.maxMessageLength)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(
                            trimmedMessageCount >= FeedbackService.maxMessageLength
                                ? UX.Semantic.warningText
                                : Color.secondary
                        )
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("问题描述")
        }
    }

    private var contactSection: some View {
        Section {
            TextField("Telegram @用户名或邮箱（选填）", text: $contact)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.emailAddress)
                .submitLabel(.done)
                .focused($focusedField, equals: .contact)
                .onSubmit { focusedField = nil }
                .compatibleOnChange(of: contact) { updated in
                    if updated.count > FeedbackService.maxContactLength {
                        contact = String(updated.prefix(FeedbackService.maxContactLength))
                    }
                }
                .accessibilityIdentifier("feedback.contact")
        } header: {
            Text("联系方式（选填）")
        } footer: {
            Text("如需跟进排查或答复，可留下 Telegram @用户名或邮箱。")
        }
    }

    private var diagnosticsSection: some View {
        Section {
            Toggle("附带脱敏环境摘要", isOn: $includeSummary)
                .accessibilityIdentifier("feedback.include-summary")
            Toggle("附带最近脱敏运行日志", isOn: $includeDiagnostics)
                .accessibilityIdentifier("feedback.include-diagnostics")

            if includeSummary || includeDiagnostics {
                Button {
                    UX.tapSoft()
                    focusedField = nil
                    activeSheet = .preview
                    if snapshot == nil {
                        Task { await loadSnapshotIfNeeded() }
                    }
                } label: {
                    HStack(spacing: 10) {
                        Label("预览将发送的脱敏内容", systemImage: "doc.text.magnifyingglass")
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        if loadingSnapshot {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            DisclosureChevron()
                        }
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("feedback.preview-diagnostics")
            }
        } header: {
            Text("诊断信息")
        } footer: {
            Text("仅在你主动点按「提交反馈」时发送所填内容与已勾选的脱敏信息，不含 Apple 账号、密码、Cookie 或个人凭证。")
        }
    }

    private var submitSection: some View {
        Section {
            if FeedbackService.isDirectSubmitConfigured {
                if let receipt {
                    receiptCard(receipt)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 8, trailing: 0))
                        .listRowBackground(Color.clear)
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                }

                Button {
                    submitFeedback()
                } label: {
                    HStack(spacing: 8) {
                        if isSubmitting {
                            ProgressView()
                                .tint(UX.onAccent)
                        }
                        Text(isSubmitting ? "正在提交…" : "提交反馈")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle(isLoading: isSubmitting))
                .disabled(!canSubmitDirectly)
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("feedback.submit")

                if let errorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(UX.Semantic.dangerText)
                            .accessibilityHidden(true)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(UX.Semantic.dangerText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
            } else {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.shield")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("当前构建未内置直连反馈地址，你可以复制内容或导出脱敏文件后发送给 @ipadnbug_bot。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var alternativesSection: some View {
        Section {
            Button {
                copyFeedback()
            } label: {
                Label {
                    Text(copiedFeedback ? "已复制反馈内容" : "复制反馈内容")
                        .foregroundStyle(.primary)
                        .compatContentTransitionOpacity()
                } icon: {
                    CopyFeedbackIcon(copied: copiedFeedback, font: .body, idleColor: .primary)
                }
            }
            .accessibilityIdentifier("feedback.copy")

            Button {
                exportFeedbackFile()
            } label: {
                Label("导出脱敏反馈文件", systemImage: "square.and.arrow.up")
                    .foregroundStyle(.primary)
            }
            .accessibilityIdentifier("feedback.export")

            Link(destination: SupportLinks.feedbackBot) {
                HStack {
                    Label("通过 @ipadnbug_bot 发送截图或留言", systemImage: "paperplane")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Image(systemName: "arrow.up.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityIdentifier("feedback.telegram-bot")
        } header: {
            Text("其他提交方式")
        }
    }

    // MARK: - Actions

    private func loadSnapshotIfNeeded() async {
        guard snapshot == nil, !loadingSnapshot else { return }
        loadingSnapshot = true
        let collected = await FeedbackService.collectSnapshot(store: store)
        snapshot = collected
        loadingSnapshot = false
    }

    private func submitFeedback() {
        focusedField = nil
        errorMessage = nil
        isSubmitting = true
        Task { @MainActor in
            if snapshot == nil {
                snapshot = await FeedbackService.collectSnapshot(store: store)
            }
            do {
                let submitted = try await FeedbackService.submit(
                    category: category,
                    message: message,
                    contact: contact,
                    includeSummary: includeSummary,
                    includeDiagnostics: includeDiagnostics,
                    snapshot: snapshot
                )
                UX.success()
                withAnimation(UX.Motion.gentle(reduceMotion)) {
                    receipt = submitted
                    message = ""
                    errorMessage = nil
                }
            } catch is CancellationError {
                // Ignore task cancellation.
            } catch {
                UX.error()
                withAnimation(UX.Motion.gentle(reduceMotion)) {
                    errorMessage = error.localizedDescription
                }
            }
            isSubmitting = false
        }
    }

    private func copyTicket(_ ticket: String) {
        UIPasteboard.general.string = ticket
        UX.feedback()
        copyResetTask?.cancel()
        withAnimation(UX.Motion.interactive(reduceMotion)) { copiedTicket = true }
        copyResetTask = Task { @MainActor in
            try? await compatSleep(milliseconds: Double(1400))
            guard !Task.isCancelled else { return }
            withAnimation(UX.Motion.interactive(reduceMotion)) { copiedTicket = false }
        }
    }

    private func copyFeedback() {
        focusedField = nil
        Task { @MainActor in
            if snapshot == nil && (includeSummary || includeDiagnostics) {
                snapshot = await FeedbackService.collectSnapshot(store: store)
            }
            let text = FeedbackService.formattedPlainText(
                category: category,
                message: message,
                contact: contact,
                includeSummary: includeSummary,
                includeDiagnostics: includeDiagnostics,
                snapshot: snapshot
            )
            UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: [.localOnly: true])
            UX.feedback()
            copyResetTask?.cancel()
            withAnimation(UX.Motion.interactive(reduceMotion)) { copiedFeedback = true }
            copyResetTask = Task { @MainActor in
                try? await compatSleep(milliseconds: Double(1400))
                guard !Task.isCancelled else { return }
                withAnimation(UX.Motion.interactive(reduceMotion)) { copiedFeedback = false }
            }
        }
    }

    private func exportFeedbackFile() {
        focusedField = nil
        Task { @MainActor in
            if snapshot == nil && (includeSummary || includeDiagnostics) {
                snapshot = await FeedbackService.collectSnapshot(store: store)
            }
            let text = FeedbackService.formattedPlainText(
                category: category,
                message: message,
                contact: contact,
                includeSummary: includeSummary,
                includeDiagnostics: includeDiagnostics,
                snapshot: snapshot
            )
            do {
                let url = try FeedbackService.exportTextFile(content: text)
                exportedURL = url
                activeSheet = .share(SharedFile(url: url))
            } catch {
                UX.error()
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Transparent in-app viewer showing the exact redacted environment summary & logs before submission.
private struct FeedbackDiagnosticsPreviewSheet: View {
    let snapshot: FeedbackDiagnosticSnapshot?
    let includeSummary: Bool
    let includeDiagnostics: Bool
    let loading: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    private var combinedPreview: String {
        guard let snapshot else { return "" }
        var parts: [String] = []
        if includeSummary {
            parts.append("=== 脱敏环境摘要 ===\n" + snapshot.environmentSummary)
        }
        if includeDiagnostics {
            parts.append("=== 最近脱敏运行日志 ===\n" + snapshot.diagnosticLog)
        }
        return parts.joined(separator: "\n\n")
    }

    var body: some View {
        CompatStack {
            Group {
                if loading && snapshot == nil {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在生成脱敏内容…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "lock.shield")
                                    .foregroundStyle(UX.Semantic.positiveText)
                                    .accessibilityHidden(true)
                                Text("以下内容已自动脱敏，移除 Apple 账号、密码、Cookie、登录令牌与下载链接。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: UX.Radius.inset, style: .continuous)
                            )

                            Text(verbatim: combinedPreview)
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(
                                    Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: UX.Radius.inset, style: .continuous)
                                )
                        }
                        .padding(16)
                    }
                    .background(Color(.systemGroupedBackground))
                }
            }
            .navigationTitle("脱敏内容预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatibleTopBarLeading) {
                    Button {
                        guard !combinedPreview.isEmpty else { return }
                        UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: combinedPreview]], options: [.localOnly: true])
                        UX.feedback()
                        resetTask?.cancel()
                        withAnimation(UX.Motion.interactive(reduceMotion)) { copied = true }
                        resetTask = Task { @MainActor in
                            try? await compatSleep(milliseconds: Double(1400))
                            guard !Task.isCancelled else { return }
                            withAnimation(UX.Motion.interactive(reduceMotion)) { copied = false }
                        }
                    } label: {
                        CopyFeedbackIcon(copied: copied, font: .body, idleColor: .primary)
                    }
                    .disabled(combinedPreview.isEmpty)
                    .accessibilityLabel(Text("复制"))
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onDisappear { resetTask?.cancel() }
        }
    }
}
