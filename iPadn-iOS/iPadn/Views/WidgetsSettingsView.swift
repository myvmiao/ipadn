import SwiftUI

/// In-app configuration, live sync diagnostics, and Home / Lock Screen / Control Center
/// guide for iPadn widgets. Strictly avoids synchronous disk I/O in `body`.
@MainActor
struct WidgetsSettingsView: View {
    @State private var prefs: WidgetSharedSnapshot.Preferences = WidgetSnapshotBridge.shared.loadPreferences()
    @State private var diag: WidgetSnapshotBridge.Diagnostics?
    @State private var refreshing = false
    @State private var justRefreshed = false
    @State private var customCodesText = ""
    @State private var saveCodesTask: Task<Void, Never>?

    var body: some View {
        Group {
            statusSection
            preferencesSection
            customCodesSection
            catalogSection
        }
        .task {
            prefs = WidgetSnapshotBridge.shared.loadPreferences()
            customCodesText = prefs.tfCustomCodes
            diag = await WidgetSnapshotBridge.shared.readDiagnostics()
        }
        .onDisappear {
            saveCodesTask?.cancel()
            commitCustomCodesIfNeeded()
        }
    }

    // MARK: - Live Sync Status

    private var statusSection: some View {
        Section {
            if let diag {
                LabeledContent("数据通道") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(diag.hasAppGroup ? Color.green : Color.secondary)
                            .frame(width: 7, height: 7)
                        Text(diag.hasAppGroup ? "应用组直连" : "独立直连模式")
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent("桌面直加 TestFlight") {
                    Text(diag.tfDirectJoinReady ? "已就绪" : "需在账号页登录")
                        .foregroundStyle(diag.tfDirectJoinReady ? Color.green : Color.secondary)
                }
                if diag.hasAppGroup {
                    LabeledContent("缓存图标") {
                        Text("\(diag.cachedIconCount) 个")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    if let synced = diag.lastSyncedAt {
                        LabeledContent("最近同步") {
                            Text(synced, style: .relative)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在检查小组件同步状态…")
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                UX.tapLight()
                refreshing = true
                WidgetSnapshotBridge.shared.refreshAllWidgetsNow()
                Task {
                    try? await compatSleep(milliseconds: Double(450))
                    diag = await WidgetSnapshotBridge.shared.readDiagnostics()
                    refreshing = false
                    justRefreshed = true
                    UX.success()
                    try? await compatSleep(seconds: Double(1.8))
                    justRefreshed = false
                }
            } label: {
                HStack {
                    Label(
                        justRefreshed ? "已刷新全部小组件" : "立即刷新全部小组件",
                        systemImage: justRefreshed ? "checkmark.circle.fill" : "arrow.clockwise"
                    )
                    .foregroundStyle(justRefreshed ? Color.green : Color.accentColor)
                    Spacer()
                    if refreshing {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(refreshing)
            .accessibilityIdentifier("settings.widgets.refresh")
        } header: {
            Text("同步状态")
        } footer: {
            if diag?.hasAppGroup == false {
                Text("当前签名未授予共享应用组，小组件已自动切换为独立模式：公开 TestFlight 监测与商店排行榜仍可独立刷新。")
            } else {
                Text("应用内账号、下载进度、已装更新与关注应用会自动同步至桌面、锁屏及控制中心小组件。")
            }
        }
    }

    // MARK: - Appearance & Behavior Preferences

    private var preferencesSection: some View {
        Section {
            Picker("卡片外观", selection: $prefs.visualTheme) {
                Text("跟随系统").tag("system")
                Text("极夜纯黑").tag("midnight")
            }
            .accessibilityIdentifier("settings.widgets.theme")

            Picker("小号控制台模式", selection: $prefs.commandSmallMode) {
                Text("智能切换").tag("smart")
                Text("优先待更新").tag("updates")
                Text("优先回环控制").tag("loopback")
            }
            .accessibilityIdentifier("settings.widgets.small-mode")

            Picker("锁屏圆形主控", selection: $prefs.commandCircularMode) {
                Text("待更新数量").tag("updates")
                Text("回环状态").tag("loopback")
                Text("快速搜索").tag("search")
            }
            .accessibilityIdentifier("settings.widgets.circular-mode")
        } header: {
            Text("外观与偏好")
        } footer: {
            Text("「极夜纯黑」会在浅色模式下也保持 OLED 深黑背景，适合深色壁纸桌面。")
        }
        .compatibleOnChange(of: prefs.visualTheme) { _ in
            WidgetSnapshotBridge.shared.savePreferences(prefs)
            UX.tapLight()
        }
        .compatibleOnChange(of: prefs.commandSmallMode) { _ in
            WidgetSnapshotBridge.shared.savePreferences(prefs)
            UX.tapLight()
        }
        .compatibleOnChange(of: prefs.commandCircularMode) { _ in
            WidgetSnapshotBridge.shared.savePreferences(prefs)
            UX.tapLight()
        }
    }

    // MARK: - Optional Custom TestFlight Codes

    private var customCodesSection: some View {
        Section {
            CompatMultilineTextField(title: "例如：fZRiD1zt, 6jNjRJ9e", text: $customCodesText)
                .compatMultilineLineLimit(1...3)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())
                .onSubmit {
                    commitCustomCodesIfNeeded()
                }
                .compatibleOnChange(of: customCodesText) { _ in
                    saveCodesTask?.cancel()
                    saveCodesTask = Task {
                        try? await compatSleep(milliseconds: Double(700))
                        guard !Task.isCancelled else { return }
                        commitCustomCodesIfNeeded()
                    }
                }
                .accessibilityIdentifier("settings.widgets.tf-codes")
        } header: {
            Text("额外 TestFlight 监测码（可选）")
        } footer: {
            Text("用逗号或换行分隔公开邀请码或链接（最多 6 个），会与应用内监测列表一并显示在 TestFlight 空位雷达小组件中。")
        }
    }

    // MARK: - Available Widgets & Lock Screen / Control Center Guide

    private var catalogSection: some View {
        Section {
            catalogRow(
                symbol: "square.grid.2x2",
                title: "更新与控制台",
                detail: "待更新列表、本地包计数、一键搜索与 10.7.0.1 回环控制",
                surfaces: "桌面 小·中·大  ·  锁屏 圆·矩·行"
            )
            catalogRow(
                symbol: "dot.radiowaves.left.and.right",
                title: "TestFlight 空位雷达",
                detail: "实时监测公开名额，支持桌面免打开直接加入与原地翻页",
                surfaces: "桌面 小·中·大  ·  锁屏 圆·矩·行"
            )
            catalogRow(
                symbol: "chart.line.downtrend.xyaxis",
                title: "降价与关注雷达",
                detail: "价格走势折线图追踪降价与限免，支持桌面原地查价",
                surfaces: "桌面 小·中·大  ·  锁屏 圆·矩·行"
            )
            catalogRow(
                symbol: "chart.bar.xaxis",
                title: "商店排行榜",
                detail: "免登录查看实时 App Store 榜单，原地切换免费榜与付费榜",
                surfaces: "桌面 小·中·大"
            )
        } header: {
            Text("全部小组件与锁屏支持")
        } footer: {
            Text("长按主屏幕或锁定屏幕空白处点「自定 / 添加小组件」并搜索 iPadn 即可添加桌面与锁屏小组件。")
        }
    }

    private func catalogRow(symbol: String, title: LocalizedStringKey, detail: LocalizedStringKey, surfaces: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 30, height: 30)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(surfaces)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .padding(.top, 1)
            }
        }
        .padding(.vertical, 2)
    }

    private func commitCustomCodesIfNeeded() {
        let trimmed = customCodesText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != prefs.tfCustomCodes else { return }
        prefs.tfCustomCodes = trimmed
        WidgetSnapshotBridge.shared.savePreferences(prefs)
    }
}
