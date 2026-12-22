import AppKit
import SwiftUI

struct MenuGlassContainer<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject var state: QuotaState
    let commands: [StatusMenuCommand]
    let onCommand: (StatusMenuCommand) -> Void
    let content: Content

    init(state: QuotaState, commands: [StatusMenuCommand], onCommand: @escaping (StatusMenuCommand) -> Void, @ViewBuilder content: () -> Content) {
        self.state = state
        self.commands = commands
        self.onCommand = onCommand
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 2) {
            content

            VStack(spacing: 0) {
                Divider().padding(.bottom, 4)

                ForEach(commands, id: \.title) { command in
                    Button {
                        onCommand(command)
                    } label: {
                        HStack(spacing: 8) {
                            ZStack {
                                Image(systemName: command.symbol)
                                    .opacity(command.keepsMenuOpen && state.isRefreshingQuota ? 0 : 1)
                                if command.keepsMenuOpen && state.isRefreshingQuota {
                                    ProgressView().controlSize(.small)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(width: 16, height: 16)
                            Text(command.keepsMenuOpen && state.isRefreshingQuota ? "Đang làm mới…" : command.title)
                            Spacer(minLength: 8)
                            if !command.key.isEmpty {
                                Text("⌘\(command.key.uppercased())")
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                        .font(.system(size: 13))
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(command.keepsMenuOpen && state.isRefreshingQuota)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 4)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(colorScheme == .light ? Color.white.opacity(reduceTransparency ? 1 : 0.80) : Color(white: 0.13, opacity: reduceTransparency ? 1 : 0.86))
    }
}

struct StatusMenuCommand {
    let title: String
    let symbol: String
    let key: String
    let action: Selector
    var keepsMenuOpen = false
}

// MARK: - CodexBar Reset Time & Timestamp Formatter
func formatResetWithEst(raw: String) -> String {
    var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty, cleaned != "-" else { return "" }
    
    // Clean redundant prefixes if already present
    cleaned = cleaned.replacingOccurrences(of: "Đặt lại sau ", with: "")
    cleaned = cleaned.replacingOccurrences(of: "Đặt lại ", with: "")
    cleaned = cleaned.replacingOccurrences(of: "Đặt lại: ", with: "")
    cleaned = cleaned.replacingOccurrences(of: "Resets in ", with: "")
    cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty, cleaned != "-" else { return "" }
    
    var totalSeconds: Double = 0
    let parts = cleaned.components(separatedBy: " ")
    for part in parts {
        let p = part.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasSuffix("d"), let num = Double(p.dropLast()) {
            totalSeconds += num * 86400
        } else if p.hasSuffix("h"), let num = Double(p.dropLast()) {
            totalSeconds += num * 3600
        } else if p.hasSuffix("m"), let num = Double(p.dropLast()) {
            totalSeconds += num * 60
        } else if p.hasSuffix("s"), let num = Double(p.dropLast()) {
            totalSeconds += num
        }
    }
    
    if totalSeconds <= 0 {
        return "Hồi: " + cleaned
    }
    
    let target = Date().addingTimeInterval(totalSeconds)
    let calendar = Calendar.current
    let timeFormatter = DateFormatter()
    timeFormatter.dateFormat = "HH:mm"
    let timeStr = timeFormatter.string(from: target)
    
    if totalSeconds < 86400 && calendar.isDateInToday(target) {
        return "Hồi sau " + cleaned + " · " + timeStr
    } else if calendar.isDateInTomorrow(target) {
        return "Hồi sau " + cleaned + " · Mai " + timeStr
    } else {
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "dd/MM HH:mm"
        return "Hồi sau " + cleaned + " · " + dayFormatter.string(from: target)
    }
}


func parseResetSeconds(raw: String) -> Double? {
    var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty, cleaned != "-" else { return nil }
    cleaned = cleaned.replacingOccurrences(of: "Đặt lại sau ", with: "")
    cleaned = cleaned.replacingOccurrences(of: "Đặt lại ", with: "")
    cleaned = cleaned.replacingOccurrences(of: "Đặt lại: ", with: "")
    cleaned = cleaned.replacingOccurrences(of: "Resets in ", with: "")
    cleaned = cleaned.replacingOccurrences(of: "Hồi sau ", with: "")
    cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty, cleaned != "-" else { return nil }
    var totalSeconds: Double = 0
    for part in cleaned.components(separatedBy: " ") {
        let p = part.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasSuffix("d"), let num = Double(p.dropLast()) {
            totalSeconds += num * 86400
        } else if p.hasSuffix("h"), let num = Double(p.dropLast()) {
            totalSeconds += num * 3600
        } else if p.hasSuffix("m"), let num = Double(p.dropLast()) {
            totalSeconds += num * 60
        } else if p.hasSuffix("s"), let num = Double(p.dropLast()) {
            totalSeconds += num
        }
    }
    return totalSeconds > 0 ? totalSeconds : nil
}

struct WindowPaceInfo {
    let markerPercent: Double
    let isOverPace: Bool
    let summaryText: String
}

func computeWindowPace(usedPercent: Int, resetRaw: String, windowSeconds: Double, isUsedMode: Bool) -> WindowPaceInfo? {
    guard windowSeconds > 0, let remainingSec = parseResetSeconds(raw: resetRaw) else { return nil }
    let elapsedSec = max(0, min(windowSeconds, windowSeconds - remainingSec))
    let expectedUsed = (elapsedSec / windowSeconds) * 100.0
    guard expectedUsed >= 2.0 && expectedUsed <= 99.0 else { return nil }
    let diff = Double(usedPercent) - expectedUsed
    let isOver = diff > 3.0
    let deltaInt = Int(abs(diff).rounded())
    let summary: String
    if usedPercent >= 100 {
        summary = "Đã chạm giới hạn chu kỳ"
    } else if isOver {
        summary = "Đốt nhanh hơn nhịp +\(deltaInt)% · dự kiến \(Int(expectedUsed.rounded()))%"
    } else if diff < -3.0 {
        summary = "Dư \(deltaInt)% so với tiến độ · dự kiến \(Int(expectedUsed.rounded()))%"
    } else {
        summary = "Đúng nhịp sử dụng · mốc \(Int(expectedUsed.rounded()))%"
    }
    let marker = isUsedMode ? expectedUsed : max(0, 100.0 - expectedUsed)
    return WindowPaceInfo(markerPercent: marker, isOverPace: isOver, summaryText: summary)
}

struct ResetCreditsInfo: Equatable {
    let availableCount: Int
    let usableNow: Bool
    let program: String
    let nextExpiresAt: String
    let nextExpiresText: String
    let firstCreditId: String
    let label: String

    static func parse(_ dict: [String: Any]?) -> ResetCreditsInfo? {
        guard let d = dict else { return nil }
        let count = d["available_count"] as? Int ?? 0
        guard count > 0 else { return nil }
        let items = d["items"] as? [[String: Any]] ?? []
        let first = items.first
        return ResetCreditsInfo(
            availableCount: count,
            usableNow: d["usable_now"] as? Bool ?? true,
            program: d["program"] as? String ?? (first?["program"] as? String ?? ""),
            nextExpiresAt: d["next_expires_at"] as? String ?? "",
            nextExpiresText: d["next_expires_text"] as? String ?? "",
            firstCreditId: first?["id"] as? String ?? "",
            label: first?["label"] as? String ?? "Reset giới hạn"
        )
    }

    var programDisplayName: String {
        switch program {
        case "codex": return "Codex Limit Reset Credit"
        case "cedar_ember": return "Claude Limit Reset Credit (cedar_ember)"
        case "juniper_tide": return "Claude Reset phiên 5h (juniper_tide)"
        default: return label
        }
    }

    var expirySummary: String {
        if nextExpiresText.isEmpty { return "Không hạn dùng" }
        return "Hết hạn sau \(nextExpiresText)"
    }
}

struct LimitResetCreditsRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let credits: ResetCreditsInfo
    let tint: Color
    let onUse: () -> Void

    private var buttonBg: Color {
        self.colorScheme == .light
            ? Color(red: 196/255, green: 79/255, blue: 42/255)
            : self.tint
    }

    private var cardBg: Color {
        self.colorScheme == .light
            ? Color(red: 196/255, green: 79/255, blue: 42/255).opacity(0.08)
            : Color.white.opacity(0.08)
    }

    private var cardBorder: Color {
        self.colorScheme == .light
            ? Color(red: 196/255, green: 79/255, blue: 42/255).opacity(0.24)
            : Color.white.opacity(0.16)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.counterclockwise.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(self.buttonBg)
                    Text("Limit Reset Credits")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                HStack(spacing: 6) {
                    Text("\(self.credits.availableCount) khả dụng")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 3) {
                        Image(systemName: "clock")
                            .font(.system(size: 9))
                        Text(self.credits.expirySummary)
                            .font(.caption.monospacedDigit())
                    }
                    .foregroundStyle(self.colorScheme == .light ? Color.black.opacity(0.68) : Color.secondary)
                    .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Button(action: self.onUse) {
                Text("Dùng Reset")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(self.buttonBg))
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(self.cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(self.cardBorder, lineWidth: 0.75)
                )
        )
    }
}

// MARK: - Exact Progress Bar from CodexBar (UsageProgressBar.swift)
struct UsageProgressBar: View {
    @Environment(\.colorScheme) private var colorScheme
    let percent: Double
    let tint: Color
    var warningMarkerPercents: [Double] = [33.33, 66.66]
    var accentPaceMarker: Double? = nil
    var paceIsOver: Bool = false
    var height: CGFloat = 6
    
    var body: some View {
        let isLight = self.colorScheme == .light
        Canvas { context, size in
            let cornerRadius = size.height / 2
            let cornerSize = CGSize(width: cornerRadius, height: cornerRadius)
            let rect = CGRect(origin: .zero, size: size)
            
            context.clip(to: Path(rect))
            
            // 1. Background Track
            let trackPath = Path { p in p.addRoundedRect(in: rect, cornerSize: cornerSize) }
            let trackColor = isLight ? Color.black.opacity(0.14) : Color(white: 0.28, opacity: 0.6)
            context.fill(trackPath, with: .color(trackColor))
            
            // 2. Main Fill
            let clamped = max(0.0, min(100.0, self.percent))
            let fillWidth = size.width * CGFloat(clamped / 100.0)
            if fillWidth > 0 {
                let fillRect = CGRect(x: 0, y: 0, width: max(fillWidth, cornerRadius * 2), height: size.height)
                let fillPath = Path { p in p.addRoundedRect(in: fillRect, cornerSize: cornerSize) }
                context.fill(fillPath, with: .color(self.tint))
            }
            
            // 3. Hairline Punch Dividers (2px subtle tick cuts)
            let punchColor = isLight ? Color.white.opacity(0.75) : Color(white: 0.12, opacity: 0.95)
            for markerPct in self.warningMarkerPercents {
                let mx = (size.width * CGFloat(markerPct / 100.0)).rounded()
                let punchRect = CGRect(x: mx - 1.0, y: 0, width: 2.0, height: size.height)
                context.fill(Path(punchRect), with: .color(punchColor))
            }
            
            // 4. Pace indicator tick (green hairline marker)
            if let pacePct = self.accentPaceMarker {
                let clampedPace = max(0.0, min(100.0, pacePct))
                let px = (size.width * CGFloat(clampedPace / 100.0)).rounded()
                let paceRect = CGRect(x: px - 1.0, y: 0, width: 2.5, height: size.height)
                let paceColor = self.paceIsOver
                    ? Color(red: 220/255, green: 38/255, blue: 38/255)
                    : Color(red: 22/255, green: 163/255, blue: 74/255)
                context.fill(Path(paceRect), with: .color(paceColor))
            }
        }
        .frame(height: self.height)
    }
}

// MARK: - Metric Row Component (MenuCardMetricRow.swift)
struct MetricRow: View {
    let title: String
    let percent: Double
    let resetText: String?
    let tint: Color
    var paceText: String? = nil
    var paceMarker: Double? = nil
    var paceIsOver: Bool = false
    
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let resetText = self.resetText, !resetText.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(self.title)
                            .font(.body.weight(.medium).monospacedDigit())
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 8)
                        Text(resetText)
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(self.title)
                            .font(.body.weight(.medium).monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(resetText)
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            } else {
                Text(self.title)
                    .font(.body.weight(.medium).monospacedDigit())
                    .foregroundStyle(.primary)
            }
            UsageProgressBar(
                percent: self.percent,
                tint: self.tint,
                accentPaceMarker: self.paceMarker,
                paceIsOver: self.paceIsOver
            )
            if let pace = self.paceText, !pace.isEmpty {
                Text(pace)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(self.paceIsOver ? Color(nsColor: .systemOrange) : Color.secondary)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - Minimal Sleek Account Row (Exact CodexBar Native Row Style)
struct BackupModelItem: Identifiable {
    let key: String
    let label: String
    let usable: Bool
    let selected: Bool
    var id: String { key }
}

struct BackupInfo {
    let online: Bool
    let latencyMs: Int
    let enabled: Bool
    let models: [BackupModelItem]

    var selected: BackupModelItem? { models.first { $0.selected } }
    var anyUsable: Bool { models.contains { $0.usable } }

    var statusText: String {
        if !online { return "Ngoại tuyến" }
        let sec = String(format: "%.1fs", Double(latencyMs) / 1000.0)
        return anyUsable ? "Có thể dùng · \(sec)" : "Model không khả dụng"
    }
}

struct BackupSectionView: View {
    let info: BackupInfo
    let onToggle: () -> Void
    let onSelect: (String) -> Void
    private let brand = Color(red: 218/255, green: 119/255, blue: 86/255)

    private var statusColor: Color {
        info.online && info.anyUsable ? Color(nsColor: .systemGreen) : Color(nsColor: .systemRed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Dự phòng")
                    .font(.footnote)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 4) {
                    Circle().fill(statusColor).frame(width: 6, height: 6)
                    Text(info.statusText)
                        .font(.footnote)
                        .foregroundStyle(statusColor)
                }
            }

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Aperture")
                            .font(.system(size: 11.5, weight: info.enabled ? .semibold : .regular))
                            .foregroundStyle(Color.primary)
                        Text("Tailscale")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.white.opacity(0.10)))
                            .fixedSize()
                    }
                    Text(info.enabled
                        ? "Hết quota Claude và capi → tự chuyển sang \(info.selected?.label ?? "model dự phòng")"
                        : "Đang tắt · chỉ dùng khi gọi đích danh aperture/…")
                        .font(.footnote)
                        .foregroundStyle(info.enabled ? brand : Color.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(get: { info.enabled }, set: { _ in onToggle() }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(brand)
                    .scaleEffect(0.65)
                    .frame(width: 30, height: 18)
                    .disabled(!info.enabled && !(info.online && info.anyUsable))
                    .help(info.enabled ? "Đang bật · tắt để không tự chuyển" : "Bật để tự chuyển sang Aperture khi hết quota")
            }

            HStack(alignment: .top, spacing: 14) {
                ForEach(info.models) { model in
                    Button(action: { onSelect(model.key) }) {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: model.selected ? "largecircle.fill.circle" : "circle")
                                .font(.system(size: 11))
                                .foregroundStyle(model.selected ? brand : Color.secondary.opacity(0.7))
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(model.label)
                                    .font(.footnote.weight(model.selected ? .semibold : .regular))
                                    .foregroundStyle(model.selected ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                Text(model.usable ? "Sẵn sàng" : "Không khả dụng")
                                    .font(.caption2)
                                    .foregroundStyle(model.usable ? Color(nsColor: .systemGreen) : Color(nsColor: .systemRed))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(model.selected ? "Model dự phòng đang chọn" : "Chọn làm model dự phòng")
                    .accessibilityLabel("\(model.label), \(model.usable ? "sẵn sàng" : "không khả dụng"), \(model.selected ? "đang chọn" : "chưa chọn")")
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct ConsoleKeyItem: Identifiable {
    let id: String
    let org: String
    let state: String
    let enabled: Bool

    var isUsable: Bool { enabled && (state == "ok" || state == "rate_limited" || state == "unknown" || state == "error") }

    var stateLabel: String {
        switch state {
        case "ok": return "Còn credit"
        case "no_credit": return "Hết credit"
        case "invalid": return "Key không hợp lệ"
        case "rate_limited": return "Đang bị giới hạn"
        case "disabled": return "Đang tắt"
        case "unknown": return "Đang kiểm tra"
        default: return "Chưa kiểm tra được"
        }
    }

    var detailText: String {
        switch state {
        case "no_credit": return "Cần nạp thêm tại Console"
        case "ok": return "Không xem được số dư"
        case "rate_limited": return "Đang bị giới hạn tốc độ"
        case "invalid": return "Key bị từ chối (401/403)"
        case "disabled": return "Đang tắt"
        case "unknown": return "Đang kiểm tra..."
        default: return "Chưa kiểm tra được"
        }
    }

    var displayName: String { org.isEmpty ? id : org }
}

struct AgyAccountItem: Identifiable {
    var id: String { email }
    let email: String
    let file: String
    let projectId: String
    let disabled: Bool
    let isPaused: Bool
    var tier: String = "Pro"
    var modelTags: [String] = []
    var quotaLoaded: Bool = false
    var isAvailable: Bool = true
    var isProbeError: Bool = false
    var errorHint: String = ""
    var inCooldown: Bool = false
    var cooldownRemaining: String = ""
    var cooldownSummary: String = ""
    var authIndex: String = ""
    var gemini5hRemaining: Int = 100
    var gemini5hUsed: Int = 0
    var gemini5hReset: String = ""
    var geminiWeeklyRemaining: Int = 100
    var geminiWeeklyUsed: Int = 0
    var geminiWeeklyReset: String = ""

    func quotaCells(isUsedMode: Bool) -> [QuotaCell] {
        guard !isPaused && !disabled && quotaLoaded else { return [] }
        return [
            QuotaCell.make(label: "5h", used: gemini5hUsed, remaining: gemini5hRemaining, reset: gemini5hReset, emptyReset: "Chưa bắt đầu", isUsedMode: isUsedMode),
            QuotaCell.make(label: "Tuần", used: geminiWeeklyUsed, remaining: geminiWeeklyRemaining, reset: geminiWeeklyReset, emptyReset: "Chưa có mốc", isUsedMode: isUsedMode)
        ]
    }
}

struct CodexAccountItem: Identifiable {
    var id: String { email }
    let email: String
    let file: String
    let plan: String
    let disabled: Bool
    let isPaused: Bool
    var isUsable: Bool = true
    var isAvailable: Bool = true
    var quotaLoaded: Bool = false
    var isProbeError: Bool = false
    var errorHint: String = ""
    var inCooldown: Bool = false
    var cooldownRemaining: String = ""
    var cooldownSummary: String = ""
    var authIndex: String = ""
    var used5h: Int = 0
    var remaining5h: Int = 100
    var reset5h: String = ""
    var usedWeekly: Int = 0
    var remainingWeekly: Int = 100
    var resetWeekly: String = ""
    var resetCredits: ResetCreditsInfo? = nil

    func quotaCells(isUsedMode: Bool) -> [QuotaCell] {
        guard !isPaused && !disabled && quotaLoaded else { return [] }
        return [
            QuotaCell.make(label: "5h", used: used5h, remaining: remaining5h, reset: reset5h, emptyReset: "Chưa bắt đầu", isUsedMode: isUsedMode),
            QuotaCell.make(label: "Tuần", used: usedWeekly, remaining: remainingWeekly, reset: resetWeekly, emptyReset: "Chưa có mốc", isUsedMode: isUsedMode)
        ]
    }
}

struct RouteRow: Identifiable {
    let id: String
    let subDetails: String
    var cells: [QuotaCell] = []
    let isAvailable: Bool
    var isProbeError: Bool = false
    var isDisabled: Bool = false
    var isPaused: Bool = false
    var isConsole: Bool = false
    var unavailableLabel: String = "Hết hạn"
    var probeErrorLabel: String = "429"
    var cooldownLabel: String? = nil
    var cooldownSummary: String = ""
    var authIndex: String = ""
    var resetCredits: ResetCreditsInfo? = nil
    var isBestBackup: Bool = false
    var statusText: String? = nil
    var title: String? = nil
    var badge: String? = nil
    var helpText: String? = nil
    var accentTint: Color = Color(red: 218/255, green: 119/255, blue: 86/255)
}

struct CompactAccountRowView: View {
    let email: String
    let index: Int
    let totalCount: Int
    let subDetails: String
    var cells: [QuotaCell] = []
    let isAvailable: Bool
    let isCurrent: Bool
    var isProbeError: Bool = false
    var isDisabled: Bool = false
    var onMoveUp: (() -> Void)? = nil
    var onMoveDown: (() -> Void)? = nil
    let onSwitch: () -> Void
    var onToggleEnabled: (() -> Void)? = nil
    var onUpdateSetupToken: (() -> Void)? = nil
    var onReauthOAuth: (() -> Void)? = nil
    var onResetCooldown: (() -> Void)? = nil
    var onUseResetCredit: (() -> Void)? = nil
    var extraMenuTitle: String? = nil
    var onExtraMenu: (() -> Void)? = nil
    var unavailableLabel: String = "Hết hạn"
    var probeErrorLabel: String = "429"
    var cooldownLabel: String? = nil
    var resetCredits: ResetCreditsInfo? = nil
    var isBestBackup: Bool = false
    var statusText: String? = nil
    var title: String? = nil
    var badge: String? = nil
    var helpText: String? = nil
    var readingCaption: String? = nil
    var credentialReading: AccountQuotaReading? = nil
    var allowsIdentityCopy = true
    var accentTint: Color = Color(red: 218/255, green: 119/255, blue: 86/255)

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered: Bool = false

    private var isLight: Bool { self.colorScheme == .light }
    private var badgeFg: Color { self.isLight ? Color.black.opacity(0.70) : Color.secondary }
    private var badgeBg: Color { self.isLight ? Color.black.opacity(0.08) : Color.white.opacity(0.12) }
    private var warningFg: Color { self.isLight ? Color(red: 180/255, green: 72/255, blue: 0/255) : Color(nsColor: .systemOrange) }
    private var unavailableFg: Color { self.isLight ? Color(red: 185/255, green: 28/255, blue: 28/255) : Color(nsColor: .systemRed) }
    private var readyFg: Color { self.isLight ? Color(red: 21/255, green: 128/255, blue: 61/255) : Color(nsColor: .systemGreen) }
    private var resetBtnFill: Color { self.isLight ? Color(red: 196/255, green: 79/255, blue: 42/255) : self.accentTint }
    private var cooldownBtnFill: Color { self.isLight ? Color.white.opacity(0.92) : Color.white.opacity(0.12) }
    private var cooldownBtnBorder: Color { self.isLight ? Color.black.opacity(0.22) : Color.white.opacity(0.22) }
    private var rowCardFill: Color {
        self.isLight
            ? (self.isCurrent ? Color.black.opacity(0.055) : Color.clear)
            : (self.isCurrent ? Color.white.opacity(0.09) : Color.clear)
    }
    private var rowCardBorder: Color {
        self.isLight
            ? (self.isCurrent ? Color.black.opacity(0.10) : Color.clear)
            : (self.isCurrent ? Color.white.opacity(0.14) : Color.clear)
    }

    static func shortIdentity(_ value: String) -> String {
        guard let at = value.firstIndex(of: "@") else { return value }
        return String(value[..<at])
    }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            rowContent
                .help(self.helpText ?? self.email)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(self.title ?? Self.shortIdentity(self.email)) \(self.badge ?? ""), \(self.statusText ?? (self.isAvailable ? "" : self.unavailableLabel)), \(self.cells.isEmpty ? self.subDetails : self.cells.map { "\($0.label) \($0.value), \($0.recovery)" }.joined(separator: "; "))")
            if let onToggleEnabled = onToggleEnabled {
                Toggle("", isOn: Binding(get: { !self.isDisabled }, set: { _ in onToggleEnabled() }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(self.accentTint)
                    .scaleEffect(0.65)
                    .frame(width: 30, height: 18)
                    .help(self.isDisabled ? "Đang tắt · bật để dùng lại" : "Đang bật · tắt để tạm ngưng")
                    .accessibilityLabel(self.isDisabled ? "Bật \(self.title ?? self.email)" : "Tắt \(self.title ?? self.email)")
            }
        }
        .opacity(self.isDisabled ? 0.55 : 1)
        .contextMenu {
            if let onToggleEnabled = onToggleEnabled {
                Button(self.isDisabled ? "Bật account" : "Tắt account", action: onToggleEnabled)
            }
            if !self.isDisabled {
                Button("Đặt làm #1", action: onSwitch)
            }
            if let onUpdateSetupToken = onUpdateSetupToken {
                Divider()
                Button("Cập nhật setup-token…", action: onUpdateSetupToken)
            }
            if let onReauthOAuth = onReauthOAuth {
                if onUpdateSetupToken == nil { Divider() }
                Button("Đăng nhập lại OAuth…", action: onReauthOAuth)
            }
            if let onResetCooldown = onResetCooldown {
                Divider()
                Button("Xóa cooldown trên node", action: onResetCooldown)
            }
            if let onUseResetCredit = onUseResetCredit, let rc = resetCredits {
                Divider()
                Button("Dùng Limit Reset Credit (\(rc.availableCount))…", action: onUseResetCredit)
            }
            if let extraTitle = extraMenuTitle, let onExtra = onExtraMenu {
                if onUpdateSetupToken == nil && onReauthOAuth == nil { Divider() }
                Button(extraTitle, action: onExtra)
            }
            if allowsIdentityCopy {
                Divider()
                Button("Copy email") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(self.email, forType: .string)
                }
            }
        }
    }

    private var rowContent: some View {
        HStack(alignment: .center, spacing: 6) {
            // 1. Subtle Inline Order & Priority Arrows
            if let onMoveUp = onMoveUp, let onMoveDown = onMoveDown {
                HStack(spacing: 1) {
                    Text("#\(index + 1)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(self.isCurrent ? Color.accentColor : Color.secondary.opacity(0.6))
                        .frame(width: 18, alignment: .leading)
                    
                    VStack(spacing: 0) {
                        Button(action: onMoveUp) {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 6.5, weight: .bold))
                                .foregroundStyle(index > 0 ? Color.secondary : Color.clear)
                                .frame(width: 12, height: 9)
                        }
                        .buttonStyle(.plain)
                        .disabled(index == 0)
                        
                        Button(action: onMoveDown) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 6.5, weight: .bold))
                                .foregroundStyle(index < totalCount - 1 ? Color.secondary : Color.clear)
                                .frame(width: 12, height: 9)
                        }
                        .buttonStyle(.plain)
                        .disabled(index >= totalCount - 1)
                    }
                }
            }
            
            VStack(alignment: .leading, spacing: 2) {
                Button(action: onSwitch) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(self.title ?? Self.shortIdentity(self.email))
                                .font(.system(size: 11.5, weight: self.isCurrent ? .semibold : .medium))
                                .foregroundStyle(self.isDisabled ? Color.secondary : Color.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            if self.isBestBackup && !self.isCurrent {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 8.5))
                                    .foregroundStyle(Color(red: 202/255, green: 138/255, blue: 4/255))
                            }

                            if let badge = self.badge, !badge.isEmpty {
                                Text(badge)
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(self.badgeFg)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(self.badgeBg))
                                    .lineLimit(1)
                                    .fixedSize()
                            }

                            Spacer(minLength: 6)

                            if self.isProbeError {
                                HStack(spacing: 2) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 8))
                                    Text(self.probeErrorLabel)
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                }
                                .foregroundStyle(self.warningFg)
                                .lineLimit(1)
                                .fixedSize()
                            } else if let cooldown = self.cooldownLabel, !cooldown.isEmpty {
                                HStack(spacing: 3) {
                                    Image(systemName: "clock.badge.exclamationmark")
                                        .font(.system(size: 8.5, weight: .semibold))
                                    Text(cooldown)
                                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                }
                                .foregroundStyle(self.warningFg)
                                .lineLimit(1)
                                .fixedSize()
                            } else if !self.isAvailable {
                                Text(self.unavailableLabel)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(self.unavailableFg)
                                    .lineLimit(1)
                                    .fixedSize()
                            } else if let statusText = self.statusText {
                                Text(statusText)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(self.isCurrent ? Color.accentColor : self.readyFg)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }

                        if !self.cells.isEmpty {
                            QuotaCellsView(cells: self.cells, brand: self.accentTint)
                                .padding(.top, 3)
                        } else {
                            Text(self.subDetails)
                                .font(.footnote)
                                .foregroundStyle(self.isProbeError ? self.warningFg : self.badgeFg)
                                .lineLimit(1)
                        }
                        if let readingCaption {
                            Text(readingCaption)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let credentialReading {
                            AccountCredentialStatus(reading: credentialReading)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                self.actionBar
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(self.rowCardFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(self.rowCardBorder, lineWidth: 0.75)
                    )
            )
        }
        .padding(.vertical, 1)
    }

    @ViewBuilder
    private var actionBar: some View {
        if self.onResetCooldown != nil || (self.resetCredits != nil && self.onUseResetCredit != nil) {
            HStack(spacing: 6) {
                if let rc = self.resetCredits, let onUseResetCredit = self.onUseResetCredit {
                    Button(action: onUseResetCredit) {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 8.5, weight: .bold))
                            Text("Dùng Reset ×\(rc.availableCount)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(self.resetBtnFill))
                    }
                    .buttonStyle(.plain)
                    .lineLimit(1)
                    .fixedSize()
                }

                if let onResetCooldown = self.onResetCooldown {
                    Button(action: onResetCooldown) {
                        HStack(spacing: 3) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(self.warningFg)
                            Text("Xóa cooldown")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule()
                                .fill(self.cooldownBtnFill)
                                .overlay(
                                    Capsule()
                                        .strokeBorder(self.cooldownBtnBorder, lineWidth: 0.75)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .lineLimit(1)
                    .fixedSize()
                }

                Spacer(minLength: 0)
            }
            .padding(.top, 5)
        }
    }
}

// MARK: - Navigation Action Row
struct MenuActionRow: View {
    let iconName: String?
    let title: String
    let value: String?
    let hasChevron: Bool
    var action: (() -> Void)? = nil
    
    var body: some View {
        Button(action: { self.action?() }) {
            HStack(spacing: 8) {
                if let ic = self.iconName {
                    Image(systemName: ic)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, alignment: .center)
                }
                Text(self.title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer()
                if let val = self.value {
                    Text(val)
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                if self.hasChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// Account Data Model
struct ScopedQuota: Identifiable {
    var id: String { model }
    let model: String
    let used: Int
    let resetText: String
}

struct PoolAccountItem: Identifiable {
    var id: String { email }
    let email: String
    let name: String
    let plan: String
    let isAvailable: Bool
    var isProbeError: Bool = false
    var errorHint: String = ""
    let remaining5h: Int
    let used5h: Int
    let reset5h: String
    let remainingWeekly: Int
    let usedWeekly: Int
    let resetWeekly: String
    var isDisabled: Bool = false
    var isPaused: Bool = false
    var scoped: [ScopedQuota] = []
    var has5hLimit: Bool = true
    var inCooldown: Bool = false
    var cooldownRemaining: String = ""
    var cooldownSummary: String = ""
    var authIndex: String = ""
    var resetCredits: ResetCreditsInfo? = nil

    var scopedSummary: String {
        scoped.isEmpty ? "" : " · " + scoped.map { "\($0.model): \($0.used)%" }.joined(separator: " · ")
    }

    var statusLine: String {
        isPaused ? "Đã cách ly · \(errorHint.isEmpty ? "Cần đăng nhập lại" : errorHint)" : ""
    }

    func quotaCells(isUsedMode: Bool) -> [QuotaCell] {
        guard !isPaused else { return [] }
        let weekly = QuotaCell.make(label: "Tuần", used: usedWeekly, remaining: remainingWeekly, reset: resetWeekly, emptyReset: "Chưa có mốc", isUsedMode: isUsedMode)
        guard has5hLimit else { return [weekly] }
        return [
            QuotaCell.make(label: "5h", used: used5h, remaining: remaining5h, reset: reset5h, emptyReset: "Chưa bắt đầu", isUsedMode: isUsedMode),
            weekly
        ]
    }
}

struct QuotaCell: Identifiable {
    let label: String
    let value: String
    let percent: Double
    let level: Int
    let recovery: String
    var id: String { label }

    static func make(label: String, used: Int, remaining: Int, reset: String, emptyReset: String, isUsedMode: Bool) -> QuotaCell {
        let est = formatResetWithEst(raw: reset).replacingOccurrences(of: "Hồi sau ", with: "Hồi ")
        return QuotaCell(
            label: label,
            value: isUsedMode ? "\(used)% dùng" : "\(remaining)% còn",
            percent: Double(isUsedMode ? used : remaining),
            level: used >= 100 ? 2 : (used >= 80 ? 1 : 0),
            recovery: est.isEmpty ? emptyReset : est
        )
    }
}

struct QuotaCellsView: View {
    let cells: [QuotaCell]
    var brand: Color = Color(red: 218/255, green: 119/255, blue: 86/255)

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ForEach(cells) { cell in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(cell.label)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text(cell.value)
                            .font(.footnote.weight(.medium).monospacedDigit())
                            .foregroundStyle(cell.level == 2 ? Color(nsColor: .systemRed) : Color.primary)
                    }
                    UsageProgressBar(
                        percent: cell.percent,
                        tint: cell.level == 2 ? Color(nsColor: .systemRed) : brand,
                        warningMarkerPercents: [],
                        height: 4
                    )
                    Text(cell.recovery)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// Gateway Command Data Model
struct GatewayCommandItem: Identifiable {
    let id = UUID()
    let title: String
    let description: String
    let command: String
}

// MARK: - System Telemetry Data Models
struct HostMetricInfo {
    var cpuPercent: Double = 0.0
    var cpuCount: Int = 0
    var loadAvg: [Double] = [0.0, 0.0, 0.0]
    var ramTotalGb: Double = 0.0
    var ramUsedGb: Double = 0.0
    var ramPercent: Double = 0.0
    var diskTotalGb: Double = 0.0
    var diskUsedGb: Double = 0.0
    var diskFreeGb: Double = 0.0
    var diskPercent: Double = 0.0
    var diskFreePercent: Double = 0.0
    var uptime: String = "-"
}

struct PortInfo: Identifiable {
    var id: String { "\(host):\(port)-\(pid ?? 0)" }
    let port: Int
    let host: String
    let pid: Int?
    let process: String
    let command: String
    let cwd: String
    let user: String
    let isDocker: Bool
    let project: String
    let isInternal: Bool
    
    // Explicit raw integer string to prevent locale thousands separator (avoid 30.071)
    var displayPort: String {
        return String(format: "%d", port)
    }
}

struct ServiceInfo: Identifiable {
    var id: String { name }
    let name: String
    let unit: String
    let active: Bool
    let version: String
    let port: Int?
    let canRestart: Bool
    let canUpdate: Bool
}

struct DockerContainerInfo: Identifiable {
    let id: String
    let name: String
    let status: String
    let image: String
    let ports: String
}

struct TunnelInfo: Identifiable {
    let id: String
    let type: String
    let target: String
    let url: String
    let isActive: Bool
    let isQuick: Bool
    let port: Int?
    let startedAt: String?
}

// MARK: - Claude Full Card View
struct ClaudeFullCardView: View {
    @ObservedObject var state: QuotaState
    
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // 1. Header (Active Account) - Exact CodexBar 1:1 Layout & Subtitle
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    HStack(alignment: .center, spacing: 6) {
                        if let nsImg = loadTemplateIcon(name: "claude") {
                            Image(nsImage: nsImg)
                                .renderingMode(.template)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 14, height: 14)
                                .foregroundStyle(Color(red: 218/255, green: 119/255, blue: 86/255))
                        }
                        Text("Claude")
                            .font(.headline)
                            .fontWeight(.semibold)
                    }
                    Spacer()
                    Text(self.state.displayAccount(self.state.claudeEmail, provider: .claude))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(alignment: .firstTextBaseline) {
                    if !self.state.switchingMessage.isEmpty {
                        Text(self.state.switchingMessage)
                            .font(.footnote)
                            .foregroundColor(Color.blue)
                    } else {
                        Text(self.state.quotaCaption(.claude, account: self.state.claudeEmail))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("Gói \(self.state.claudePlan)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            
            Divider()
            
            // 2. Active Account Quota Metrics
            VStack(alignment: .leading, spacing: 11) {
                let isUsedMode = self.state.quotaDisplayMode == "used"
                let claudeBrand = Color(red: 218/255, green: 119/255, blue: 86/255)
                if self.state.claudeHas5h {
                    let c5hVal = isUsedMode ? self.state.claude5h : max(0, 100 - self.state.claude5h)
                    let c5hTitle = isUsedMode ? "Phiên 5h: \(c5hVal)% đã dùng" : "Phiên 5h: \(c5hVal)% còn lại"
                    let c5hPaceInfo = computeWindowPace(usedPercent: self.state.claude5h, resetRaw: self.state.claude5hReset, windowSeconds: 18_000, isUsedMode: isUsedMode)
                    let c5hPace = c5hPaceInfo?.summaryText ?? (isUsedMode ? "Còn \(self.state.claudePaceReserve)% trong phiên này" : "Đã dùng \(self.state.claude5h)%")

                    MetricRow(
                        title: c5hTitle,
                        percent: Double(c5hVal),
                        resetText: formatResetWithEst(raw: self.state.claude5hReset),
                        tint: claudeBrand,
                        paceText: c5hPace,
                        paceMarker: c5hPaceInfo?.markerPercent,
                        paceIsOver: c5hPaceInfo?.isOverPace ?? false
                    )
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Phiên 5h")
                            .font(.body)
                            .fontWeight(.medium)
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("Không giới hạn")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                
                let c7dVal = isUsedMode ? self.state.claude7d : max(0, 100 - self.state.claude7d)
                let c7dTitle = isUsedMode ? "Hàng tuần: \(c7dVal)% đã dùng" : "Hàng tuần: \(c7dVal)% còn lại"
                let c7dPaceInfo = computeWindowPace(usedPercent: self.state.claude7d, resetRaw: self.state.claude7dReset, windowSeconds: 604_800, isUsedMode: isUsedMode)
                
                MetricRow(
                    title: c7dTitle,
                    percent: Double(c7dVal),
                    resetText: formatResetWithEst(raw: self.state.claude7dReset),
                    tint: claudeBrand,
                    paceText: c7dPaceInfo?.summaryText,
                    paceMarker: c7dPaceInfo?.markerPercent,
                    paceIsOver: c7dPaceInfo?.isOverPace ?? false
                )
                
                ForEach(self.state.claudeScoped) { scoped in
                    let sVal = isUsedMode ? scoped.used : max(0, 100 - scoped.used)
                    MetricRow(
                        title: isUsedMode ? "\(scoped.model) tuần: \(sVal)% đã dùng" : "\(scoped.model) tuần: \(sVal)% còn lại",
                        percent: Double(sVal),
                        resetText: formatResetWithEst(raw: scoped.resetText),
                        tint: claudeBrand
                    )
                }

                if let rc = self.state.claudeResetCredits, !self.state.claudeEmail.isEmpty {
                    LimitResetCreditsRow(credits: rc, tint: claudeBrand) {
                        AppDelegate.shared?.confirmConsumeResetCredit(provider: "claude", email: self.state.claudeEmail, credits: rc)
                    }
                }
            }
            
            ProviderIncidentRow(health: self.state.providerHealth, provider: .claude)
            QuotaRunwayView(state: self.state, provider: .claude, account: self.state.claudeEmail)

            Divider()
            
            // 3. Pool Account List (Minimal Card-based with Instant Reordering)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Thứ tự sử dụng")
                        .font(.footnote)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(action: { AppDelegate.shared?.openAccountAuth(provider: .claude) }) {
                        Label("Thêm / Token", systemImage: "plus.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(red: 218/255, green: 119/255, blue: 86/255))
                }
                
                let rows = self.state.routeRows
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    CompactAccountRowView(
                        email: row.id,
                        index: index,
                        totalCount: rows.count,
                        subDetails: self.state.maskEmails(row.subDetails, provider: .claude),
                        cells: row.cells,
                        isAvailable: row.isAvailable,
                        isCurrent: self.state.activeRouteId == row.id,
                        isProbeError: row.isProbeError,
                        isDisabled: row.isDisabled,
                        onMoveUp: { self.state.moveRoute(fromIndex: index, toIndex: index - 1) },
                        onMoveDown: { self.state.moveRoute(fromIndex: index, toIndex: index + 1) },
                        onSwitch: { AppDelegate.shared?.confirmSwitch(to: row.id) },
                        onToggleEnabled: row.isPaused ? nil : { AppDelegate.shared?.confirmToggleEnabled(email: row.id, enable: row.isDisabled) },
                        onUpdateSetupToken: row.isConsole ? nil : { AppDelegate.shared?.openAccountAuth(provider: .claude, email: row.id, initialTab: .setupToken) },
                        onReauthOAuth: row.isConsole ? nil : { AppDelegate.shared?.openAccountAuth(provider: .claude, email: row.id, initialTab: .oauth) },
                        onResetCooldown: (row.isConsole || row.isPaused || (row.cooldownLabel ?? "").isEmpty) ? nil : { AppDelegate.shared?.confirmResetCooldown(email: row.id, provider: "claude", authIndex: row.authIndex, summary: row.cooldownSummary) },
                        onUseResetCredit: (!row.isConsole && !row.isPaused && row.resetCredits != nil) ? {
                            if let rc = row.resetCredits {
                                AppDelegate.shared?.confirmConsumeResetCredit(provider: "claude", email: row.id, credits: rc)
                            }
                        } : nil,
                        extraMenuTitle: row.isConsole ? "Cập nhật Console API key…" : nil,
                        onExtraMenu: row.isConsole ? { AppDelegate.shared?.openAccountAuth(provider: .claude, initialTab: .consoleKey, consoleKeyId: row.id) } : nil,
                        unavailableLabel: self.state.reading(.claude, row.id)?.setupTokenRejected == true ? "Lỗi setup-token" : row.unavailableLabel,
                        cooldownLabel: row.cooldownLabel,
                        resetCredits: row.resetCredits,
                        isBestBackup: row.isBestBackup,
                        statusText: row.statusText,
                        title: row.isConsole ? row.title.map { self.state.maskEmails($0, provider: .claude) } : (self.state.hideAccountEmails ? self.state.displayAccount(row.id, provider: .claude) : row.title),
                        badge: row.badge.map { self.state.maskEmails($0, provider: .claude) },
                        helpText: self.state.maskEmails(row.helpText ?? row.id, provider: .claude),
                        readingCaption: row.isConsole ? nil : self.state.quotaAccountCaption(.claude, account: row.id),
                        credentialReading: row.isConsole ? nil : self.state.reading(.claude, row.id),
                        allowsIdentityCopy: !self.state.hideAccountEmails
                    )
                }
            }
            
            if let backup = self.state.backup {
                Divider()
                BackupSectionView(
                    info: backup,
                    onToggle: { AppDelegate.shared?.confirmBackupToggle(enable: !backup.enabled) },
                    onSelect: { key in
                        guard backup.selected?.key != key else { return }
                        self.state.setBackup(enabled: nil, model: key, onError: { AppDelegate.shared?.showBackupError($0) })
                    }
                )
            }

        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .frame(width: 365, alignment: .topLeading)
    }
}

// MARK: - Model Quota Row in AGY
struct AgyModelRowView: View {
    let name: String
    let used: Int
    let remaining: Int
    let reset: String
    let tint: Color
    
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(self.name)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .foregroundStyle(.primary)
                Spacer()
                Text("\(self.used)% đã dùng")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            UsageProgressBar(percent: Double(self.used), tint: self.tint)
            HStack(alignment: .firstTextBaseline) {
                Text("Còn lại \(self.remaining)%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(self.reset.isEmpty ? "Hồi: Sẵn sàng" : (self.reset.hasPrefix("Hồi") ? self.reset : "Hồi: \(self.reset)"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Antigravity Full Card View (100% Consistent with ClaudeFullCardView & CodexBar Design)
struct AntigravityFullCardView: View {
    @ObservedObject var state: QuotaState
    
    // Consistent colors with CodexBar design system
    let geminiTint = Color(red: 66/255, green: 133/255, blue: 244/255) // Google Blue
    let claudeGptTint = Color(red: 139/255, green: 92/255, blue: 246/255) // Purple
    
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 1. Header (Active Account Identifier & Tier) - Exact CodexBar 1:1 Layout & Subtitle
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    HStack(alignment: .center, spacing: 6) {
                        if let nsImg = loadTemplateIcon(name: "antigravity") {
                            Image(nsImage: nsImg)
                                .renderingMode(.template)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 14, height: 14)
                                .foregroundStyle(Color(red: 0/255, green: 195/255, blue: 137/255))
                        }
                        Text("Antigravity")
                            .font(.headline)
                            .fontWeight(.semibold)
                    }
                    Spacer()
                    Text(self.state.displayAccount(self.state.agyEmail, provider: .antigravity))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(alignment: .firstTextBaseline) {
                    if !self.state.switchingMessage.isEmpty {
                        Text(self.state.switchingMessage)
                            .font(.footnote)
                            .foregroundColor(Color.blue)
                    } else {
                        Text(self.state.quotaCaption(.antigravity, account: self.state.agyEmail))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("Gói \(self.state.agyTier)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            
            Divider()
            
            // 2. Models Breakdown (All 4 Quota Bars using standard MetricRow)
            VStack(alignment: .leading, spacing: 12) {
                let isUsedMode = self.state.quotaDisplayMode == "used"
                
                // Group 1: Gemini Models
                VStack(alignment: .leading, spacing: 6) {
                    Text("GEMINI MODELS (Flash, Pro)")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                    
                    let g5hVal = isUsedMode ? (100 - self.state.agyGemini5hRemaining) : self.state.agyGemini5hRemaining
                    let g5hTitle = isUsedMode ? "Giới hạn 5h: \(g5hVal)% đã dùng" : "Giới hạn 5h còn lại: \(g5hVal)%"
                    let g5hPace = isUsedMode ? "\(self.state.agyGemini5hRemaining)% còn lại" : "Đã dùng \(100 - self.state.agyGemini5hRemaining)%"
                    
                    MetricRow(
                        title: g5hTitle,
                        percent: Double(g5hVal),
                        resetText: formatResetWithEst(raw: self.state.agyGemini5hRefresh),
                        tint: Color(red: 0/255, green: 195/255, blue: 137/255), // Teal Green (Antigravity)
                        paceText: g5hPace,
                        paceMarker: nil
                    )
                    
                    let gWkVal = isUsedMode ? (100 - self.state.agyGeminiWeeklyRemaining) : self.state.agyGeminiWeeklyRemaining
                    let gWkTitle = isUsedMode ? "Giới hạn tuần: \(gWkVal)% đã dùng" : "Giới hạn tuần còn lại: \(gWkVal)%"
                    let gWkPace = isUsedMode ? "\(self.state.agyGeminiWeeklyRemaining)% còn lại" : "Đã dùng \(100 - self.state.agyGeminiWeeklyRemaining)%"
                    
                    MetricRow(
                        title: gWkTitle,
                        percent: Double(gWkVal),
                        resetText: formatResetWithEst(raw: self.state.agyGeminiWeeklyRefresh),
                        tint: Color(red: 245/255, green: 197/255, blue: 66/255), // Amber Yellow (Antigravity)
                        paceText: gWkPace,
                        paceMarker: nil
                    )
                }
                
                Divider()
                
                // Group 2: Claude & GPT Models
                VStack(alignment: .leading, spacing: 6) {
                    Text("CLAUDE & GPT MODELS (Opus, Sonnet, GPT-OSS)")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                    
                    let cg5hVal = isUsedMode ? (100 - self.state.agyClaudeGpt5hRemaining) : self.state.agyClaudeGpt5hRemaining
                    let cg5hTitle = isUsedMode ? "Giới hạn 5h: \(cg5hVal)% đã dùng" : "Giới hạn 5h còn lại: \(self.state.agyClaudeGpt5hText)"
                    let cg5hPace = isUsedMode ? "\(self.state.agyClaudeGpt5hRemaining)% còn lại" : "100% khả dụng"
                    
                    MetricRow(
                        title: cg5hTitle,
                        percent: Double(cg5hVal),
                        resetText: formatResetWithEst(raw: self.state.agyClaudeGpt5hRefresh),
                        tint: Color(red: 0/255, green: 195/255, blue: 137/255), // Teal Green (Antigravity)
                        paceText: cg5hPace,
                        paceMarker: nil
                    )
                    
                    let cgWkVal = isUsedMode ? (100 - self.state.agyClaudeGptWeeklyRemaining) : self.state.agyClaudeGptWeeklyRemaining
                    let cgWkTitle = isUsedMode ? "Giới hạn tuần: \(cgWkVal)% đã dùng" : "Giới hạn tuần còn lại: \(cgWkVal)%"
                    let cgWkPace = isUsedMode ? "\(self.state.agyClaudeGptWeeklyRemaining)% còn lại" : "Đã dùng \(100 - self.state.agyClaudeGptWeeklyRemaining)%"
                    
                    MetricRow(
                        title: cgWkTitle,
                        percent: Double(cgWkVal),
                        resetText: formatResetWithEst(raw: self.state.agyClaudeGptWeeklyRefresh),
                        tint: Color(red: 245/255, green: 197/255, blue: 66/255), // Amber Yellow (Antigravity)
                        paceText: cgWkPace,
                        paceMarker: nil
                    )
                }
            }
            
            ProviderIncidentRow(health: self.state.providerHealth, provider: .antigravity)
            QuotaRunwayView(state: self.state, provider: .antigravity, account: self.state.agyEmail)

            Divider()
            
            VStack(alignment: .leading, spacing: 4) {
                let agyBrand = Color(red: 0/255, green: 195/255, blue: 137/255)
                let isUsedMode = self.state.quotaDisplayMode == "used"

                HStack {
                    Text("Thứ tự sử dụng")
                        .font(.footnote)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(action: { AppDelegate.shared?.openAccountAuth(provider: .antigravity) }) {
                        Label("Thêm tài khoản", systemImage: "plus.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(agyBrand)
                }

                let agyList: [AgyAccountItem] = self.state.agyAccounts.isEmpty
                    ? [AgyAccountItem(
                        email: self.state.agyEmail,
                        file: "",
                        projectId: self.state.agyProject,
                        disabled: false,
                        isPaused: false,
                        tier: self.state.agyTier,
                        quotaLoaded: true,
                        isAvailable: self.state.agyGemini5hRemaining > 0 && self.state.agyGeminiWeeklyRemaining > 0,
                        gemini5hRemaining: self.state.agyGemini5hRemaining,
                        gemini5hUsed: max(0, 100 - self.state.agyGemini5hRemaining),
                        gemini5hReset: self.state.agyGemini5hRefresh,
                        geminiWeeklyRemaining: self.state.agyGeminiWeeklyRemaining,
                        geminiWeeklyUsed: max(0, 100 - self.state.agyGeminiWeeklyRemaining),
                        geminiWeeklyReset: self.state.agyGeminiWeeklyRefresh
                    )]
                    : self.state.agyAccounts
                let activeEmail = (agyList.first { !$0.isPaused && !$0.disabled && $0.isAvailable && !$0.inCooldown }
                    ?? agyList.first { !$0.isPaused && !$0.disabled && $0.isAvailable }
                    ?? agyList.first { !$0.isPaused && !$0.disabled })?.email ?? self.state.agyEmail

                ForEach(Array(agyList.enumerated()), id: \.element.id) { idx, acc in
                    let isCur = acc.email.lowercased() == activeEmail.lowercased()
                    let isRowAvailable = !acc.isPaused && !acc.disabled && acc.isAvailable
                    let rowSubDetails: String = {
                        if acc.isPaused { return "Đã cách ly · bấm chuột phải để đăng nhập lại" }
                        if acc.disabled { return "Đang tắt" }
                        if acc.isProbeError {
                            return acc.errorHint.isEmpty ? "Không đọc được quota Gemini" : "Lỗi kiểm tra: \(acc.errorHint)"
                        }
                        if acc.inCooldown && !acc.cooldownSummary.isEmpty {
                            return "CLIProxy cooldown: \(acc.cooldownSummary)"
                        }
                        return "Google CloudCode · Project: \(acc.projectId.isEmpty ? self.state.agyProject : acc.projectId)"
                    }()
                    let rowStatusText: String? = isRowAvailable ? (isCur ? "Đang dùng" : "Sẵn sàng") : nil
                    let rowUnavailableLabel = acc.isPaused ? "Cách ly" : (acc.disabled ? "Đang tắt" : "Hết hạn")
                    let rowProbeErrorLabel: String = {
                        let h = acc.errorHint
                        if h.contains("403") { return "403" }
                        if h.contains("401") { return "401" }
                        if h.contains("429") { return "429" }
                        if h.contains("500") || h.contains("502") || h.contains("503") { return "5xx" }
                        return "Lỗi"
                    }()
                    let baseHelp = acc.modelTags.isEmpty ? acc.email : "\(acc.email) · Models: \(acc.modelTags.joined(separator: ", "))"
                    let rowHelpText = acc.inCooldown && !acc.cooldownSummary.isEmpty ? "\(baseHelp)\nCLIProxy cooldown: \(acc.cooldownSummary)" : baseHelp

                    CompactAccountRowView(
                        email: acc.email,
                        index: idx,
                        totalCount: agyList.count,
                        subDetails: self.state.maskEmails(rowSubDetails, provider: .antigravity),
                        cells: acc.quotaCells(isUsedMode: isUsedMode),
                        isAvailable: isRowAvailable,
                        isCurrent: isCur,
                        isProbeError: acc.isProbeError,
                        isDisabled: acc.disabled,
                        onMoveUp: { self.state.moveAgyAccount(fromIndex: idx, toIndex: idx - 1) },
                        onMoveDown: { self.state.moveAgyAccount(fromIndex: idx, toIndex: idx + 1) },
                        onSwitch: {
                            if agyList.count > 1 && !acc.isPaused && !acc.disabled && !isCur {
                                AppDelegate.shared?.confirmAgySwitch(to: acc.email)
                            } else {
                                AppDelegate.shared?.openAccountAuth(provider: .antigravity, email: acc.email, initialTab: .oauth, projectId: acc.projectId)
                            }
                        },
                        onToggleEnabled: acc.isPaused || agyList.count <= 1 ? nil : { AppDelegate.shared?.confirmAgyToggleEnabled(email: acc.email, enable: acc.disabled) },
                        onReauthOAuth: { AppDelegate.shared?.openAccountAuth(provider: .antigravity, email: acc.email, initialTab: .oauth, projectId: acc.projectId) },
                        onResetCooldown: acc.inCooldown && !acc.isPaused ? { AppDelegate.shared?.confirmResetCooldown(email: acc.email, provider: "antigravity", authIndex: acc.authIndex, summary: acc.cooldownSummary) } : nil,
                        extraMenuTitle: acc.isPaused ? nil : "Sửa GCP Project ID…",
                        onExtraMenu: acc.isPaused ? nil : { AppDelegate.shared?.openAccountAuth(provider: .antigravity, email: acc.email, initialTab: .projectId, projectId: acc.projectId) },
                        unavailableLabel: rowUnavailableLabel,
                        probeErrorLabel: rowProbeErrorLabel,
                        cooldownLabel: acc.inCooldown ? (acc.cooldownRemaining.isEmpty ? "Đang khóa" : acc.cooldownRemaining) : nil,
                        statusText: rowStatusText,
                        title: self.state.hideAccountEmails ? self.state.displayAccount(acc.email, provider: .antigravity) : nil,
                        badge: acc.tier,
                        helpText: self.state.maskEmails(rowHelpText, provider: .antigravity),
                        readingCaption: self.state.quotaAccountCaption(.antigravity, account: acc.email),
                        allowsIdentityCopy: !self.state.hideAccountEmails,
                        accentTint: agyBrand
                    )
                }
            }
            
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .frame(width: 365, alignment: .topLeading)
    }
}

struct CodexFullCardView: View {
    @ObservedObject var state: QuotaState

    var body: some View {
        let codexBrand = Color(red: 16/255, green: 163/255, blue: 127/255)
        let isUsedMode = self.state.quotaDisplayMode == "used"

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        if let nsImg = loadTemplateIcon(name: "codex") {
                            Image(nsImage: nsImg)
                                .renderingMode(.template)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 14, height: 14)
                                .foregroundStyle(codexBrand)
                        }
                        Text("Codex")
                            .font(.headline)
                            .fontWeight(.bold)
                    }
                    if !self.state.switchingMessage.isEmpty {
                        Text(self.state.switchingMessage)
                            .font(.footnote)
                            .foregroundColor(Color.blue)
                    } else {
                        Text(self.state.quotaCaption(.codex, account: self.state.codexEmail))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(self.state.codexEmail.isEmpty ? "Chưa có tài khoản" : self.state.displayAccount(self.state.codexEmail, provider: .codex))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("Gói \(self.state.codexPlan)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                let c5hVal = isUsedMode ? self.state.codexUsed5h : self.state.codexRemaining5h
                let c5hTitle = isUsedMode ? "Phiên 5h: \(c5hVal)% đã dùng" : "Phiên 5h còn lại: \(c5hVal)%"
                let c5hPaceInfo = computeWindowPace(usedPercent: self.state.codexUsed5h, resetRaw: self.state.codexReset5h, windowSeconds: 18_000, isUsedMode: isUsedMode)
                let c5hPace = c5hPaceInfo?.summaryText ?? (isUsedMode ? "\(self.state.codexRemaining5h)% còn lại" : "Đã dùng \(self.state.codexUsed5h)%")

                MetricRow(
                    title: c5hTitle,
                    percent: Double(c5hVal),
                    resetText: formatResetWithEst(raw: self.state.codexReset5h),
                    tint: codexBrand,
                    paceText: c5hPace,
                    paceMarker: c5hPaceInfo?.markerPercent,
                    paceIsOver: c5hPaceInfo?.isOverPace ?? false
                )

                let cWkVal = isUsedMode ? self.state.codexUsedWeekly : self.state.codexRemainingWeekly
                let cWkTitle = isUsedMode ? "Hàng tuần: \(cWkVal)% đã dùng" : "Hàng tuần còn lại: \(cWkVal)%"
                let cWkPaceInfo = computeWindowPace(usedPercent: self.state.codexUsedWeekly, resetRaw: self.state.codexResetWeekly, windowSeconds: 604_800, isUsedMode: isUsedMode)
                let cWkPace = cWkPaceInfo?.summaryText ?? (isUsedMode ? "\(self.state.codexRemainingWeekly)% còn lại" : "Đã dùng \(self.state.codexUsedWeekly)%")

                MetricRow(
                    title: cWkTitle,
                    percent: Double(cWkVal),
                    resetText: formatResetWithEst(raw: self.state.codexResetWeekly),
                    tint: Color(red: 245/255, green: 197/255, blue: 66/255),
                    paceText: cWkPace,
                    paceMarker: cWkPaceInfo?.markerPercent,
                    paceIsOver: cWkPaceInfo?.isOverPace ?? false
                )

                if let rc = self.state.codexResetCredits, !self.state.codexEmail.isEmpty {
                    LimitResetCreditsRow(credits: rc, tint: codexBrand) {
                        AppDelegate.shared?.confirmConsumeResetCredit(provider: "codex", email: self.state.codexEmail, credits: rc)
                    }
                }
            }

            ProviderIncidentRow(health: self.state.providerHealth, provider: .codex)
            QuotaRunwayView(state: self.state, provider: .codex, account: self.state.codexEmail)

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Thứ tự sử dụng")
                        .font(.footnote)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(self.state.codexUsableCount)/\(self.state.codexAccounts.count) khả dụng")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                let activeEmail = (self.state.codexAccounts.first { !$0.isPaused && !$0.disabled && $0.isAvailable && !$0.inCooldown }
                    ?? self.state.codexAccounts.first { !$0.isPaused && !$0.disabled && $0.isAvailable }
                    ?? self.state.codexAccounts.first { $0.isUsable })?.email ?? self.state.codexEmail
                let bestBackupEmail = self.state.codexAccounts
                    .filter { !$0.isPaused && !$0.disabled && $0.isAvailable && !$0.inCooldown && $0.email.lowercased() != activeEmail.lowercased() }
                    .max { ($0.remainingWeekly, $0.remaining5h) < ($1.remainingWeekly, $1.remaining5h) }?.email.lowercased()

                ForEach(Array(self.state.codexAccounts.enumerated()), id: \.element.id) { idx, acc in
                    let isCur = acc.email.lowercased() == activeEmail.lowercased() && acc.isUsable
                    let isBest = bestBackupEmail == acc.email.lowercased()
                    let isRowAvailable = !acc.isPaused && !acc.disabled && acc.isAvailable
                    let rowSubDetails: String = {
                        if acc.isPaused { return "Đã cách ly" }
                        if acc.disabled { return "Đang tắt" }
                        if acc.isProbeError {
                            return acc.errorHint.isEmpty ? "Không đọc được quota Codex" : "Lỗi kiểm tra: \(acc.errorHint)"
                        }
                        if acc.inCooldown && !acc.cooldownSummary.isEmpty {
                            return "CLIProxy cooldown: \(acc.cooldownSummary)"
                        }
                        return "OpenAI Codex · Gói \(acc.plan)"
                    }()
                    let rowStatusText: String? = isRowAvailable ? (isCur ? "Đang dùng" : "Sẵn sàng") : nil
                    let rowUnavailableLabel = acc.isPaused ? "Cách ly" : (acc.disabled ? "Đang tắt" : "Hết quota")
                    let rowProbeErrorLabel: String = {
                        let h = acc.errorHint
                        if h.contains("401") { return "401" }
                        if h.contains("403") { return "403" }
                        if h.contains("429") { return "429" }
                        return "Lỗi"
                    }()
                    let rowHelpText = acc.inCooldown && !acc.cooldownSummary.isEmpty ? "\(acc.email)\nCLIProxy cooldown: \(acc.cooldownSummary)" : acc.email

                    CompactAccountRowView(
                        email: acc.email,
                        index: idx,
                        totalCount: self.state.codexAccounts.count,
                        subDetails: self.state.maskEmails(rowSubDetails, provider: .codex),
                        cells: acc.quotaCells(isUsedMode: isUsedMode),
                        isAvailable: isRowAvailable,
                        isCurrent: isCur,
                        isProbeError: acc.isProbeError,
                        isDisabled: acc.disabled,
                        onMoveUp: { self.state.moveCodexAccount(fromIndex: idx, toIndex: idx - 1) },
                        onMoveDown: { self.state.moveCodexAccount(fromIndex: idx, toIndex: idx + 1) },
                        onSwitch: {
                            if self.state.codexAccounts.count > 1 && !acc.isPaused && !acc.disabled && !isCur {
                                AppDelegate.shared?.confirmCodexSwitch(to: acc.email)
                            }
                        },
                        onToggleEnabled: acc.isPaused ? nil : { AppDelegate.shared?.confirmCodexToggleEnabled(email: acc.email, enable: acc.disabled) },
                        onResetCooldown: acc.inCooldown && !acc.isPaused ? { AppDelegate.shared?.confirmResetCooldown(email: acc.email, provider: "codex", authIndex: acc.authIndex, summary: acc.cooldownSummary) } : nil,
                        onUseResetCredit: (!acc.isPaused && acc.resetCredits != nil) ? {
                            if let rc = acc.resetCredits {
                                AppDelegate.shared?.confirmConsumeResetCredit(provider: "codex", email: acc.email, credits: rc)
                            }
                        } : nil,
                        unavailableLabel: rowUnavailableLabel,
                        probeErrorLabel: rowProbeErrorLabel,
                        cooldownLabel: acc.inCooldown ? (acc.cooldownRemaining.isEmpty ? "Đang khóa" : acc.cooldownRemaining) : nil,
                        resetCredits: acc.resetCredits,
                        isBestBackup: isBest,
                        statusText: rowStatusText,
                        title: self.state.hideAccountEmails ? self.state.displayAccount(acc.email, provider: .codex) : nil,
                        badge: acc.plan,
                        helpText: self.state.maskEmails(rowHelpText, provider: .codex),
                        readingCaption: self.state.quotaAccountCaption(.codex, account: acc.email),
                        allowsIdentityCopy: !self.state.hideAccountEmails,
                        accentTint: codexBrand
                    )
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .frame(width: 365, alignment: .topLeading)
    }
}


func formatTelemetryInterval(_ ms: Double) -> String {
    if ms < 1000.0 {
        return "\(Int(ms)) ms"
    } else if ms < 60_000.0 {
        let sec = ms / 1000.0
        if sec == floor(sec) {
            return "\(Int(sec)) giây"
        } else {
            return String(format: "%.1f giây", sec)
        }
    } else if ms < 3_600_000.0 {
        let mins = ms / 60_000.0
        if mins == floor(mins) {
            return "\(Int(mins)) phút"
        } else {
            return String(format: "%.1f phút", mins)
        }
    } else {
        let hours = ms / 3_600_000.0
        if hours == floor(hours) {
            return "\(Int(hours)) giờ"
        } else {
            return String(format: "%.1f giờ", hours)
        }
    }
}

// MARK: - Native Settings View (CodexBarCustom Preferences)
struct SettingsView: View {
    @ObservedObject var state: QuotaState
    let onSave: () -> Void
    
    let intervals = [1, 15, 30, 60, 300]
    
    var contentView: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cài đặt Orbiter Menubar")
                        .font(.title3)
                        .fontWeight(.bold)
                    Text("Tùy chỉnh tần suất cập nhật Quota AI & Server Telemetry")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            
            Divider()
            
            VStack(alignment: .leading, spacing: 14) {
                Toggle("Làm mới ngay khi mở Menu (Refresh on Open)", isOn: Binding(
                    get: { self.state.refreshOnOpen },
                    set: { newVal in
                        self.state.refreshOnOpen = newVal
                        UserDefaults.standard.set(newVal, forKey: "quota_refresh_on_open")
                    }
                ))
                .font(.headline)
                Toggle("Ẩn email tài khoản khi chia sẻ màn hình", isOn: $state.hideAccountEmails)
                Toggle("Gộp Claude, Codex và Antigravity vào một menu", isOn: Binding(
                    get: { self.state.mergeAIMenus },
                    set: { value in
                        self.state.mergeAIMenus = value
                        UserDefaults.standard.set(value, forKey: "quota_merge_ai_menus")
                        AppDelegate.shared?.updateStatusItemVisibility()
                    }
                ))

                Text("Tự động gửi yêu cầu kiểm tra dữ liệu quota & thông số phần cứng Ubuntu mới nhất mỗi khi bạn click vào biểu tượng trên Menubar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            
            Divider()
            
            VStack(alignment: .leading, spacing: 10) {
                Text("Chế độ hiển thị Quota AI (Toàn bộ Nhà cung cấp):")
                    .font(.headline)
                
                Picker("Kiểu hiển thị Quota", selection: Binding(
                    get: { self.state.quotaDisplayMode },
                    set: { newVal in
                        self.state.quotaDisplayMode = newVal
                        self.onSave()
                    }
                )) {
                    HStack(spacing: 6) {
                        Image(systemName: "chart.bar.fill")
                        Text("Đã sử dụng (% đã dùng – Giống Claude / Chuẩn CodexBar)")
                    }.tag("used")
                    
                    HStack(spacing: 6) {
                        Image(systemName: "gauge.with.needle.fill")
                        Text("Còn lại (% khả dụng – Giống Antigravity mặc định)")
                    }.tag("remaining")
                }
                .pickerStyle(.radioGroup)
                .padding(.leading, 8)
                
                Text("Lựa chọn này được đồng bộ tức thì trên cả thanh Menubar, thẻ Claude, Antigravity và danh sách tài khoản.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            
            Divider()
            
            VStack(alignment: .leading, spacing: 10) {
                Text("Tần suất tự động làm mới Quota AI:")
                    .font(.headline)
                
                Picker("Tần suất Quota", selection: Binding(
                    get: { self.state.refreshInterval },
                    set: { newVal in
                        self.state.refreshInterval = newVal
                        self.onSave()
                    }
                )) {
                    Text("15 giây (Nhanh)").tag(15)
                    Text("30 giây (Chuẩn)").tag(30)
                    Text("1 phút (Mặc định)").tag(60)
                    Text("5 phút (Tiết kiệm pin)").tag(300)
                }
                .pickerStyle(.radioGroup)
                .padding(.leading, 8)
            }
            
            Divider()
            
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Tần suất cập nhật Menubar & Hệ thống:")
                        .font(.headline)
                    Spacer()
                    Text(formatTelemetryInterval(self.state.telemetryIntervalMs))
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                }
                
                // Fine-tuning Stepper & Direct Adjustment Buttons
                HStack(spacing: 8) {
                    Text("Tinh chỉnh:")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    
                    Button("-500ms") {
                        let current = self.state.telemetryIntervalMs
                        self.state.telemetryIntervalMs = max(100.0, current - 500.0)
                        self.onSave()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    
                    Button("-100ms") {
                        let current = self.state.telemetryIntervalMs
                        self.state.telemetryIntervalMs = max(100.0, current - 100.0)
                        self.onSave()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    
                    Button("+100ms") {
                        let current = self.state.telemetryIntervalMs
                        self.state.telemetryIntervalMs = min(86_400_000.0, current + 100.0)
                        self.onSave()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    
                    Button("+500ms") {
                        let current = self.state.telemetryIntervalMs
                        self.state.telemetryIntervalMs = min(86_400_000.0, current + 500.0)
                        self.onSave()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    
                    Spacer()
                    
                    Button("Mặc định (2000 ms)") {
                        self.state.telemetryIntervalMs = 2000.0
                        self.onSave()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                
                // Quick Presets
                VStack(alignment: .leading, spacing: 6) {
                    Text("Mốc chọn nhanh (Tối thiểu 100 ms – Tối đa 24 giờ):")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 78), spacing: 6)], spacing: 6) {
                        ForEach([
                            (100.0, "100 ms"),
                            (250.0, "250 ms"),
                            (500.0, "500 ms"),
                            (1000.0, "1 s"),
                            (2000.0, "2 s (MĐ)"),
                            (3000.0, "3 s"),
                            (5000.0, "5 s"),
                            (10000.0, "10 s"),
                            (30000.0, "30 s"),
                            (60000.0, "1 phút"),
                            (300000.0, "5 phút"),
                            (3600000.0, "1 giờ"),
                            (86400000.0, "24 giờ")
                        ], id: \.0) { item in
                            Button(action: {
                                self.state.telemetryIntervalMs = item.0
                                self.onSave()
                            }) {
                                Text(item.1)
                                    .font(.system(size: 11, weight: abs(self.state.telemetryIntervalMs - item.0) < 1.0 ? .bold : .regular))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 3)
                            }
                            .buttonStyle(.bordered)
                            .tint(abs(self.state.telemetryIntervalMs - item.0) < 1.0 ? Color.accentColor : Color.secondary.opacity(0.3))
                        }
                    }
                }
                
                Text("Hỗ trợ phạm vi từ 100 ms (tốc độ cực nhanh như btop/glances) đến 24 giờ (tiết kiệm tài nguyên tuyệt đối). Mặc định chuẩn: 2000 ms.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            
            Divider()
            
            VStack(alignment: .leading, spacing: 6) {
                Text("Thông tin kết nối:")
                    .font(.headline)
                HStack {
                    Text("Quota Bridge Host:")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("http://100.77.99.14:8318")
                        .font(.subheadline.monospaced())
                }
            }
            
            Spacer()
            
            HStack {
                Spacer()
                Button("Đóng") {
                    NSApp.keyWindow?.close()
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.regular)
            }
        }
        .padding(22)
    }
    
    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            contentView
        }
        .frame(minWidth: 500, idealWidth: 520, maxWidth: 650, minHeight: 450, idealHeight: 620)
    }
}

// MARK: - State Management with Remote Priority Switching
class QuotaState: ObservableObject {
    @Published var claudeEmail = ""
    @Published var claudePlan = "Max"
    @Published var claude5h = 11
    @Published var claudeHas5h = true
    @Published var claude7d = 26
    @Published var claude5hReset = "3h"
    @Published var claude7dReset = "6d 13h"
    @Published var claudePaceReserve = 89
    @Published var switchingMessage = ""
    @Published var claudeAccounts: [PoolAccountItem] = []
    @Published var claudeScoped: [ScopedQuota] = []
    @Published var claudeResetCredits: ResetCreditsInfo? = nil
    
    @Published var agyEmail = "hieudat2310.bh@gmail.com"
    @Published var agyProject = "hazel-dock"
    @Published var agyTier = "Pro"
    @Published var agyAccounts: [AgyAccountItem] = []

    @Published var codexHasUsableAccounts: Bool = false
    @Published var codexUsableCount: Int = 0
    @Published var codexEmail: String = ""
    @Published var codexPlan: String = "Team"
    @Published var codexUsed5h: Int = 0
    @Published var codexRemaining5h: Int = 100
    @Published var codexReset5h: String = ""
    @Published var codexUsedWeekly: Int = 0
    @Published var codexRemainingWeekly: Int = 100
    @Published var codexResetWeekly: String = ""
    @Published var codexResetCredits: ResetCreditsInfo? = nil
    @Published var codexAccounts: [CodexAccountItem] = []
    @Published var geminiUsed = 48
    @Published var geminiReset = "3h 14m"
    @Published var agyClaudeUsed = 57
    @Published var agyClaudeReset = "3d 19h"
    @Published var agyGptUsed = 57
    
    // Antigravity structured groups matching CodexBar
    @Published var agyGemini5hRemaining: Int = 52
    @Published var agyGemini5hRefresh: String = "3h 14m"
    @Published var agyGeminiWeeklyRemaining: Int = 66
    @Published var agyGeminiWeeklyRefresh: String = "3d 7h"
    
    @Published var consoleKeys: [ConsoleKeyItem] = []
    @Published var backup: BackupInfo? = nil
    @Published var routingOrder: [String] = []
    @Published var agyClaudeGpt5hText: String = "Quota available"
    @Published var agyClaudeGpt5hRemaining: Int = 100
    @Published var agyClaudeGpt5hRefresh: String = "4h 24m"
    @Published var agyClaudeGptWeeklyRemaining: Int = 43
    @Published var agyClaudeGptWeeklyRefresh: String = "3d 19h"
    
    
    // Gateway / DeepSeek Usage Telemetry
    @Published var gwEnabled: Bool = true
    @Published var gwProviderName: String = "LiteLLM / DeepSeek Gateway"
    @Published var gwBaseUrl: String = "https://luong-30005.motcaigido.xyz"
    @Published var gwKeyAlias: String = "HieuDat"
    @Published var gwSpendFormatted: String = "$0.00786"
    @Published var gwMaxBudgetFormatted: String = "$50.00"
    @Published var gwSpendPercent: Double = 0.02
    @Published var gwIsActiveNow: Bool = false
    @Published var gwLastActiveHuman: String = "Chưa hoạt động"
    @Published var gwLastActiveTime: String = ""
    @Published var gwQuickCommands: [GatewayCommandItem] = []
    
    // Ubuntu System & Port & Tunnel Telemetry
    @Published var sysMetrics: HostMetricInfo = HostMetricInfo()
    @Published var sysPorts: [PortInfo] = []
    @Published var sysServices: [ServiceInfo] = []
    @Published var sysDocker: [DockerContainerInfo] = []
    @Published var sysTunnels: [TunnelInfo] = []
    @Published var sysActionMessage: String = ""
    @Published var isStartingTunnel: Bool = false
    
    // Default refresh: 60s (1 phút)
    let providerHealth = ProviderHealthStore()
    @Published var isRefreshingQuota = false
    private var quotaRefreshQueued = false
    @Published var hideAccountEmails = UserDefaults.standard.bool(forKey: "quota_hide_account_emails") {
        didSet {
            UserDefaults.standard.set(hideAccountEmails, forKey: "quota_hide_account_emails")
            onUpdate?()
        }
    }
    @Published var quotaClock = Date()
    @Published private var quotaReadings: [AIProvider: [String: AccountQuotaReading]] = [:]
    @Published private var quotaBridgeErrors: [AIProvider: String] = [:]
    @Published private(set) var quotaHistory = QuotaHistory()
    @Published var mergeAIMenus = UserDefaults.standard.bool(forKey: "quota_merge_ai_menus")
    private var quotaCompletedRequests: [AIProvider: Date] = [:]
    @Published var bridgeHost: String = UserDefaults.standard.string(forKey: "quota_bridge_host") ?? "http://100.77.99.14:8318"
    @Published var hostBridgeHost: String = UserDefaults.standard.string(forKey: "host_bridge_host") ?? "http://100.127.1.234:8318"
    @Published var refreshOnOpen: Bool = UserDefaults.standard.bool(forKey: "quota_refresh_on_open")
    @Published var refreshInterval: Int = UserDefaults.standard.integer(forKey: "quota_refresh_interval") == 0 ? 60 : UserDefaults.standard.integer(forKey: "quota_refresh_interval")
    @Published var telemetryIntervalMs: Double = {
        let val = UserDefaults.standard.double(forKey: "ubuntu_telemetry_interval_ms")
        if val > 0 { return min(86_400_000.0, max(100.0, val)) }
        // Migration from legacy seconds key
        let legacySec = UserDefaults.standard.integer(forKey: "ubuntu_telemetry_interval")
        if legacySec > 0 { return Double(legacySec) * 1000.0 }
        return 2000.0 // Default 2000ms
    }()
    @Published var quotaDisplayMode: String = UserDefaults.standard.string(forKey: "quota_display_mode") ?? "used" // "used" hoặc "remaining"
    @Published var showGatewaySpendOnMenubar: Bool = false
    
    var baseUrl: String {
        let host = bridgeHost.trimmingCharacters(in: .whitespacesAndNewlines)
        return host.hasSuffix("/") ? String(host.dropLast()) : host
    }

    var hostUrl: String {
        let host = hostBridgeHost.trimmingCharacters(in: .whitespacesAndNewlines)
        return host.hasSuffix("/") ? String(host.dropLast()) : host
    }

    static let bridgeSecret: String = {
        let path = NSHomeDirectory() + "/.config/orbiter/bridge-secret"
        if let raw = try? String(contentsOfFile: path, encoding: .utf8) {
            let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { return v }
        }
        return "__CLIPROXY_BRIDGE_SECRET__"
    }()

    func authedRequest(_ url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue("Bearer \(Self.bridgeSecret)", forHTTPHeaderField: "Authorization")
        return req
    }
    
    var onUpdate: (() -> Void)?
    
    func saveInterval() {
        UserDefaults.standard.set(refreshInterval, forKey: "quota_refresh_interval")
        UserDefaults.standard.set(telemetryIntervalMs, forKey: "ubuntu_telemetry_interval_ms")
        UserDefaults.standard.set(Int(telemetryIntervalMs / 1000.0), forKey: "ubuntu_telemetry_interval")
        UserDefaults.standard.set(quotaDisplayMode, forKey: "quota_display_mode")
        UserDefaults.standard.set(bridgeHost, forKey: "quota_bridge_host")
        AppDelegate.shared?.updateTimer()
        self.onUpdate?()
    }
    
    func saveOrder() {
        let newOrder = self.routeRows.map { $0.id }
        self.switchingMessage = "Đang lưu thứ tự Pool..."
        
        guard let url = URL(string: "\(self.baseUrl)/v1/set-order") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(Self.bridgeSecret)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = ["order": newOrder]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        URLSession.shared.dataTask(with: req) { data, _, _ in
            DispatchQueue.main.async {
                self.switchingMessage = "Đã cập nhật thứ tự selector!"
                // Re-fetch to synchronize active account metrics with backend
                self.fetchData()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    self.switchingMessage = ""
                }
            }
        }.resume()
    }

    static func currentAccount(in accounts: [PoolAccountItem]) -> PoolAccountItem? {
        accounts.first { !$0.isDisabled && !$0.isPaused && $0.isAvailable && !$0.inCooldown }
            ?? accounts.first { !$0.isDisabled && !$0.isPaused && $0.isAvailable }
            ?? accounts.first { !$0.isDisabled && !$0.isPaused }
            ?? accounts.first
    }

    var routeRows: [RouteRow] {
        var byId: [String: RouteRow] = [:]
        let isUsedMode = quotaDisplayMode == "used"
        let activeEmail = Self.currentAccount(in: claudeAccounts)?.email
        let bestBackupEmail = claudeAccounts
            .filter { !$0.isDisabled && !$0.isPaused && $0.isAvailable && !$0.inCooldown && $0.email != activeEmail }
            .max { ($0.remainingWeekly, $0.remaining5h) < ($1.remainingWeekly, $1.remaining5h) }?.email
        for a in claudeAccounts {
            let cooldownLbl = a.inCooldown ? (a.cooldownRemaining.isEmpty ? "Đang khóa" : a.cooldownRemaining) : nil
            let rowHelp = a.inCooldown && !a.cooldownSummary.isEmpty ? "\(a.email)\nCLIProxy cooldown: \(a.cooldownSummary)" : a.email
            byId[a.email] = RouteRow(id: a.email, subDetails: a.statusLine, cells: a.quotaCells(isUsedMode: isUsedMode), isAvailable: a.isAvailable, isProbeError: a.isProbeError, isDisabled: a.isDisabled, isPaused: a.isPaused, unavailableLabel: a.isPaused ? "Cách ly" : "Hết hạn", cooldownLabel: cooldownLbl, cooldownSummary: a.cooldownSummary, authIndex: a.authIndex, resetCredits: a.resetCredits, isBestBackup: bestBackupEmail == a.email, statusText: (a.isAvailable && !a.isDisabled && !a.isPaused) ? "Sẵn sàng" : nil, badge: a.plan, helpText: rowHelp)
        }
        for k in consoleKeys {
            byId[k.id] = RouteRow(id: k.id, subDetails: k.detailText, isAvailable: k.isUsable, isProbeError: k.state == "rate_limited", isDisabled: !k.enabled, isConsole: true, unavailableLabel: k.state == "no_credit" ? "Hết credit" : "Lỗi key", statusText: (k.state == "ok" && k.enabled) ? "Còn credit" : nil, title: k.displayName, badge: k.org.isEmpty ? nil : k.id)
        }
        var rows = routingOrder.compactMap { byId[$0] }
        let seen = Set(rows.map { $0.id })
        rows += claudeAccounts.filter { !seen.contains($0.email) }.compactMap { byId[$0.email] }
        if let activeIndex = rows.firstIndex(where: { !$0.isDisabled && !$0.isPaused && $0.isAvailable && ($0.cooldownLabel ?? "").isEmpty })
            ?? rows.firstIndex(where: { !$0.isDisabled && !$0.isPaused && $0.isAvailable }) {
            rows[activeIndex].statusText = "Đang dùng"
        }
        return rows
    }

    var activeRouteId: String? {
        let rows = routeRows
        return rows.first { !$0.isDisabled && !$0.isPaused && $0.isAvailable && ($0.cooldownLabel ?? "").isEmpty }?.id
            ?? rows.first { !$0.isDisabled && !$0.isPaused && $0.isAvailable }?.id
            ?? rows.first { !$0.isDisabled && !$0.isPaused }?.id
    }

    func moveRoute(fromIndex: Int, toIndex: Int) {
        var ids = routeRows.map { $0.id }
        guard fromIndex >= 0, fromIndex < ids.count, toIndex >= 0, toIndex < ids.count, fromIndex != toIndex else { return }
        let moved = ids.remove(at: fromIndex)
        ids.insert(moved, at: toIndex)
        self.routingOrder = ids
        let poolIds = ids.filter { id in claudeAccounts.contains { $0.email == id } }
        self.claudeAccounts = poolIds.compactMap { id in claudeAccounts.first { $0.email == id } } + claudeAccounts.filter { !poolIds.contains($0.email) }
        if let topAcc = Self.currentAccount(in: claudeAccounts) {
            self.claudeEmail = topAcc.email
            self.claudePlan = topAcc.plan
            self.claude5h = topAcc.used5h
            self.claudeHas5h = topAcc.has5hLimit
            self.claude7d = topAcc.usedWeekly
            self.claude5hReset = topAcc.reset5h.isEmpty ? "Đầy đủ" : topAcc.reset5h
            self.claude7dReset = topAcc.resetWeekly
            self.claudePaceReserve = topAcc.remaining5h
            self.claudeScoped = topAcc.scoped
            self.onUpdate?()
        }
        self.saveOrder()
    }

    func moveAccount(fromIndex: Int, toIndex: Int) {
        guard fromIndex >= 0, fromIndex < claudeAccounts.count,
              toIndex >= 0, toIndex < claudeAccounts.count,
              fromIndex != toIndex else { return }
        
        var accounts = claudeAccounts
        let moved = accounts.remove(at: fromIndex)
        accounts.insert(moved, at: toIndex)
        self.claudeAccounts = accounts
        
        // If the top account changed, immediately update claudeEmail to follow the new #1 priority
        if let topAcc = Self.currentAccount(in: accounts) {
            self.claudeEmail = topAcc.email
            self.claudePlan = topAcc.plan
            self.claude5h = topAcc.used5h
            self.claudeHas5h = topAcc.has5hLimit
            self.claude7d = topAcc.usedWeekly
            self.claude5hReset = topAcc.reset5h.isEmpty ? "Đầy đủ" : topAcc.reset5h
            self.claude7dReset = topAcc.resetWeekly
            self.claudePaceReserve = topAcc.remaining5h
            self.claudeScoped = topAcc.scoped
            self.onUpdate?()
        }
        
        self.saveOrder()
    }

    func reading(_ provider: AIProvider, _ account: String) -> AccountQuotaReading? {
        quotaReadings[provider]?[account.lowercased()]
    }

    func activeAccount(for provider: AIProvider) -> String {
        switch provider {
        case .claude: claudeEmail
        case .codex: codexEmail
        case .antigravity: agyEmail
        }
    }

    func quotaAccounts(for provider: AIProvider) -> [String] {
        switch provider {
        case .claude: claudeAccounts.map(\.email)
        case .codex: codexAccounts.map(\.email)
        case .antigravity: agyAccounts.map(\.email)
        }
    }

    func displayAccount(_ account: String, provider: AIProvider) -> String {
        guard hideAccountEmails, !account.isEmpty else { return account }
        return AccountPresentation.label(account, in: quotaAccounts(for: provider))
    }

    func maskEmails(_ text: String, provider: AIProvider? = nil) -> String {
        guard hideAccountEmails else { return text }
        return AccountPresentation.redact(text) { account in
            if let provider { return self.displayAccount(account, provider: provider) }
            return "Tài khoản ẩn"
        }
    }

    func quotaCaption(_ provider: AIProvider, account: String) -> String {
        let accountTime = reading(provider, account)?.dateText(at: quotaClock)
        if let error = quotaBridgeErrors[provider] {
            return [error, accountTime].compactMap { $0 }.joined(separator: " · ")
        }
        return accountTime ?? "Chưa có dữ liệu hạn mức"
    }

    func quotaAccountCaption(_ provider: AIProvider, account: String) -> String {
        [quotaCaption(provider, account: account), reading(provider, account)?.resetCreditText]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func completeQuotaRequest(_ provider: AIProvider, started: Date, accounts: [[String: Any]]?, status: Int) -> Bool {
        if let completed = quotaCompletedRequests[provider], completed > started { return false }
        quotaCompletedRequests[provider] = started
        quotaClock = Date()
        guard let accounts else {
            quotaBridgeErrors[provider] = status == 401 || status == 403 ? "Bridge từ chối truy cập" : "Không đọc được bridge"
            return false
        }
        quotaBridgeErrors[provider] = nil
        var readings: [String: AccountQuotaReading] = [:]
        for row in accounts {
            guard let email = row["email"] as? String, !email.isEmpty else { continue }
            readings[email.lowercased()] = AccountQuotaReading(row, provider: provider)
        }
        quotaReadings[provider] = readings
        quotaHistory.record(provider: provider, accounts: readings, now: quotaClock)
        return true
    }

    func fetchUsageSummary(days: Int) async throws -> UsageSummary {
        guard var url = URLComponents(string: "\(baseUrl)/v1/usage-summary") else { throw URLError(.badURL) }
        url.queryItems = [URLQueryItem(name: "days", value: String(days))]
        guard let endpoint = url.url else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(for: authedRequest(endpoint))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(UsageSummary.self, from: data)
    }

    func switchPriority(to email: String) {
        self.switchingMessage = "Đang chuyển tài khoản…"
        guard let url = URL(string: "\(self.baseUrl)/v1/set-priority") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(Self.bridgeSecret)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = ["email": email] as [String : Any]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        URLSession.shared.dataTask(with: req) { data, _, _ in
            DispatchQueue.main.async {
                self.switchingMessage = "Đã chuyển & kiểm tra thành công!"
                if self.claudeAccounts.contains(where: { $0.email == email }) {
                    self.claudeEmail = email
                }
                self.routingOrder = [email] + self.routingOrder.filter { $0 != email }
                self.fetchData()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    self.switchingMessage = ""
                }
            }
        }.resume()
    }
    
    func setBackup(enabled: Bool?, model: String?, onError: @escaping (String) -> Void) {
        guard let url = URL(string: "\(self.baseUrl)/v1/set-backup") else { return }
        var body: [String: Any] = [:]
        if let enabled = enabled { body["enabled"] = enabled }
        if let model = model { body["model"] = model }
        self.switchingMessage = "Đang cập nhật dự phòng..."
        var req = authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                if status == 200 {
                    self.switchingMessage = enabled == true ? "Đã bật dự phòng Aperture" : (enabled == false ? "Đã tắt dự phòng Aperture" : "Đã chọn model dự phòng")
                } else {
                    self.switchingMessage = ""
                    onError(json?["error"] as? String ?? error?.localizedDescription ?? "HTTP \(status)")
                }
                self.fetchData()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    self.switchingMessage = ""
                }
            }
        }.resume()
    }

    func setEnabled(email: String, enabled: Bool, onError: @escaping (String) -> Void) {
        guard let url = URL(string: "\(self.baseUrl)/v1/set-enabled") else { return }
        self.switchingMessage = enabled ? "Đang bật tài khoản…" : "Đang tắt tài khoản…"
        var req = authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["email": email, "enabled": enabled])
        URLSession.shared.dataTask(with: req) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                if status == 200 {
                    self.switchingMessage = enabled ? "Đã bật tài khoản" : "Đã tắt tài khoản"
                } else {
                    self.switchingMessage = ""
                    onError(body?["error"] as? String ?? error?.localizedDescription ?? "HTTP \(status)")
                }
                self.fetchData()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    self.switchingMessage = ""
                }
            }
        }.resume()
    }

    func moveAgyAccount(fromIndex: Int, toIndex: Int) {
        guard fromIndex >= 0, fromIndex < agyAccounts.count,
              toIndex >= 0, toIndex < agyAccounts.count,
              fromIndex != toIndex else { return }
        var accounts = agyAccounts
        let moved = accounts.remove(at: fromIndex)
        accounts.insert(moved, at: toIndex)
        self.agyAccounts = accounts
        if let top = accounts.first(where: { !$0.isPaused && !$0.disabled && $0.isAvailable })
            ?? accounts.first(where: { !$0.isPaused && !$0.disabled }) {
            self.agyEmail = top.email
            self.agyTier = top.tier
            if !top.projectId.isEmpty { self.agyProject = top.projectId }
            if top.quotaLoaded {
                self.agyGemini5hRemaining = top.gemini5hRemaining
                self.agyGemini5hRefresh = top.gemini5hReset
                self.agyGeminiWeeklyRemaining = top.geminiWeeklyRemaining
                self.agyGeminiWeeklyRefresh = top.geminiWeeklyReset
                self.geminiUsed = top.gemini5hUsed
                self.geminiReset = top.gemini5hReset
            }
            self.onUpdate?()
        }
        self.saveAgyOrder()
    }

    func saveAgyOrder() {
        let newOrder = self.agyAccounts.filter { !$0.isPaused }.map { $0.email }
        guard !newOrder.isEmpty, let url = URL(string: "\(self.baseUrl)/v1/agy-set-order") else { return }
        var req = authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["order": newOrder])
        URLSession.shared.dataTask(with: req) { _, _, _ in
            DispatchQueue.main.async {
                self.fetchData()
            }
        }.resume()
    }

    func setAgyPrimary(email: String, onError: @escaping (String) -> Void) {
        guard let url = URL(string: "\(self.baseUrl)/v1/agy-set-priority") else { return }
        var req = authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["email": email])
        URLSession.shared.dataTask(with: req) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                if status != 200 {
                    onError(body?["error"] as? String ?? error?.localizedDescription ?? "HTTP \(status)")
                }
                self.fetchData()
            }
        }.resume()
    }

    func setAgyEnabled(email: String, enabled: Bool, onError: @escaping (String) -> Void) {
        guard let url = URL(string: "\(self.baseUrl)/v1/agy-set-enabled") else { return }
        var req = authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["email": email, "enabled": enabled])
        URLSession.shared.dataTask(with: req) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                if status != 200 {
                    onError(body?["error"] as? String ?? error?.localizedDescription ?? "HTTP \(status)")
                }
                self.fetchData()
            }
        }.resume()
    }

    func moveCodexAccount(fromIndex: Int, toIndex: Int) {
        guard fromIndex >= 0, fromIndex < codexAccounts.count,
              toIndex >= 0, toIndex < codexAccounts.count,
              fromIndex != toIndex else { return }
        var accounts = codexAccounts
        let moved = accounts.remove(at: fromIndex)
        accounts.insert(moved, at: toIndex)
        self.codexAccounts = accounts
        if let top = accounts.first(where: { !$0.isPaused && !$0.disabled && $0.isAvailable })
            ?? accounts.first(where: { $0.isUsable }) {
            self.codexEmail = top.email
            self.codexPlan = top.plan
            if top.quotaLoaded {
                self.codexUsed5h = top.used5h
                self.codexRemaining5h = top.remaining5h
                self.codexReset5h = top.reset5h
                self.codexUsedWeekly = top.usedWeekly
                self.codexRemainingWeekly = top.remainingWeekly
                self.codexResetWeekly = top.resetWeekly
            }
            self.onUpdate?()
        }
        self.saveCodexOrder()
    }

    func saveCodexOrder() {
        let newOrder = self.codexAccounts.filter { !$0.isPaused }.map { $0.email }
        guard !newOrder.isEmpty, let url = URL(string: "\(self.baseUrl)/v1/codex-set-order") else { return }
        var req = authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["order": newOrder])
        URLSession.shared.dataTask(with: req) { _, _, _ in
            DispatchQueue.main.async {
                self.fetchData()
            }
        }.resume()
    }

    func setCodexPrimary(email: String, onError: @escaping (String) -> Void) {
        guard let url = URL(string: "\(self.baseUrl)/v1/codex-set-priority") else { return }
        var req = authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["email": email])
        URLSession.shared.dataTask(with: req) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                if status != 200 {
                    onError(body?["error"] as? String ?? error?.localizedDescription ?? "HTTP \(status)")
                }
                self.fetchData()
            }
        }.resume()
    }

    func setCodexEnabled(email: String, enabled: Bool, onError: @escaping (String) -> Void) {
        guard let url = URL(string: "\(self.baseUrl)/v1/codex-set-enabled") else { return }
        var req = authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["email": email, "enabled": enabled])
        URLSession.shared.dataTask(with: req) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                if status != 200 {
                    onError(body?["error"] as? String ?? error?.localizedDescription ?? "HTTP \(status)")
                }
                self.fetchData()
            }
        }.resume()
    }

    func resetRoutingCooldown(authIndex: String = "", email: String = "", provider: String = "", onError: @escaping (String) -> Void) {
        guard let url = URL(string: "\(self.baseUrl)/v1/routing-cooldown-reset") else { return }
        self.switchingMessage = "Đang xóa cooldown..."
        var req = authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = [:]
        if !authIndex.isEmpty { payload["auth_index"] = authIndex }
        if !email.isEmpty { payload["email"] = email }
        if !provider.isEmpty { payload["provider"] = provider }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession.shared.dataTask(with: req) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                if status == 200 {
                    self.switchingMessage = "Đã xóa cooldown!"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        if self.switchingMessage == "Đã xóa cooldown!" {
                            self.switchingMessage = ""
                        }
                    }
                } else {
                    self.switchingMessage = ""
                    onError(body?["error"] as? String ?? error?.localizedDescription ?? "HTTP \(status)")
                }
                self.fetchData()
            }
        }.resume()
    }

    func consumeProviderResetCredit(provider: String, email: String, credits: ResetCreditsInfo, onError: @escaping (String) -> Void) {
        guard let url = URL(string: "\(self.baseUrl)/v1/provider-reset-credit") else { return }
        self.switchingMessage = "Đang kích hoạt Reset Credit..."
        var req = authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = [
            "provider": provider,
            "email": email,
            "request_id": UUID().uuidString,
        ]
        if !credits.program.isEmpty { payload["program"] = credits.program }
        if !credits.firstCreditId.isEmpty { payload["credit_id"] = credits.firstCreditId }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession.shared.dataTask(with: req) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                if status == 200 && (body?["ok"] as? Bool ?? false) {
                    self.switchingMessage = "Đã kích hoạt Reset Credit!"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        if self.switchingMessage == "Đã kích hoạt Reset Credit!" {
                            self.switchingMessage = ""
                        }
                    }
                } else {
                    self.switchingMessage = ""
                    onError(body?["error"] as? String ?? error?.localizedDescription ?? "HTTP \(status)")
                }
                self.fetchData()
            }
        }.resume()
    }

    func fetchData(queueIfBusy: Bool = true) {
        providerHealth.refreshIfDue()
        if isRefreshingQuota {
            quotaRefreshQueued = quotaRefreshQueued || queueIfBusy
            return
        }
        isRefreshingQuota = true
        let refresh = DispatchGroup()
        let started = Date()
        if let codexUrl = URL(string: "\(self.baseUrl)/v1/codex-quota") {
            refresh.enter()
            URLSession.shared.dataTask(with: authedRequest(codexUrl)) { data, response, _ in
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let json = status == 200 ? data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } : nil
                DispatchQueue.main.async {
                    defer { refresh.leave() }
                    let accounts = status == 404 ? [] : json?["accounts"] as? [[String: Any]]
                    guard self.completeQuotaRequest(.codex, started: started, accounts: accounts, status: status) else { return }
                    guard let json else {
                        self.codexHasUsableAccounts = false
                        self.codexUsableCount = 0
                        self.codexAccounts = []
                        self.onUpdate?()
                        return
                    }
                    self.codexHasUsableAccounts = json["has_usable_accounts"] as? Bool ?? false
                    self.codexUsableCount = json["usable_count"] as? Int ?? 0
                    self.codexEmail = json["email"] as? String ?? ""
                    self.codexPlan = json["plan"] as? String ?? "Team"
                    self.codexUsed5h = json["used_5h"] as? Int ?? 0
                    self.codexRemaining5h = json["remaining_5h"] as? Int ?? max(0, 100 - self.codexUsed5h)
                    self.codexReset5h = json["reset_5h"] as? String ?? ""
                    self.codexUsedWeekly = json["used_weekly"] as? Int ?? 0
                    self.codexRemainingWeekly = json["remaining_weekly"] as? Int ?? max(0, 100 - self.codexUsedWeekly)
                    self.codexResetWeekly = json["reset_weekly"] as? String ?? ""
                    if let accArr = json["accounts"] as? [[String: Any]] {
                        self.codexAccounts = accArr.compactMap { a in
                            guard let em = a["email"] as? String, !em.isEmpty else { return nil }
                            let u5 = a["used_5h"] as? Int ?? 0
                            let uw = a["used_weekly"] as? Int ?? 0
                            return CodexAccountItem(
                                email: em,
                                file: a["file"] as? String ?? "",
                                plan: a["plan"] as? String ?? "Team",
                                disabled: a["disabled"] as? Bool ?? false,
                                isPaused: a["is_paused"] as? Bool ?? false,
                                isUsable: a["is_usable"] as? Bool ?? false,
                                isAvailable: a["is_available"] as? Bool ?? false,
                                quotaLoaded: a["quota_loaded"] as? Bool ?? false,
                                isProbeError: a["is_probe_error"] as? Bool ?? false,
                                errorHint: a["error_hint"] as? String ?? "",
                                inCooldown: a["in_cooldown"] as? Bool ?? false,
                                cooldownRemaining: a["cooldown_remaining"] as? String ?? "",
                                cooldownSummary: a["cooldown_summary"] as? String ?? "",
                                authIndex: a["auth_index"] as? String ?? "",
                                used5h: u5,
                                remaining5h: a["remaining_5h"] as? Int ?? max(0, 100 - u5),
                                reset5h: a["reset_5h"] as? String ?? "",
                                usedWeekly: uw,
                                remainingWeekly: a["remaining_weekly"] as? Int ?? max(0, 100 - uw),
                                resetWeekly: a["reset_weekly"] as? String ?? "",
                                resetCredits: ResetCreditsInfo.parse(a["reset_credits_status"] as? String == "stale" ? nil : a["reset_credits"] as? [String: Any])
                            )
                        }
                    } else {
                        self.codexAccounts = []
                    }
                    self.codexResetCredits = self.codexAccounts.first { $0.email == self.codexEmail }?.resetCredits
                    self.onUpdate?()
                }
            }.resume()
        }
        if let agyUrl = URL(string: "\(self.baseUrl)/v1/antigravity-quota") {
            refresh.enter()
            URLSession.shared.dataTask(with: authedRequest(agyUrl)) { data, response, _ in
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let json = status == 200 ? data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } : nil
                let accounts = json?["accounts"] as? [[String: Any]]
                DispatchQueue.main.async {
                    defer { refresh.leave() }
                    guard self.completeQuotaRequest(.antigravity, started: started, accounts: accounts, status: status),
                          let json else { return }
                    self.agyEmail = json["email"] as? String ?? self.agyEmail
                    self.agyProject = json["project_id"] as? String ?? self.agyProject
                    self.agyTier = json["tier"] as? String ?? "Pro"
                    if let accArr = json["accounts"] as? [[String: Any]] {
                        self.agyAccounts = accArr.compactMap { a in
                            guard let em = a["email"] as? String, !em.isEmpty else { return nil }
                            let g5Rem = a["gemini_5h_remaining"] as? Int ?? 100
                            let gWkRem = a["gemini_weekly_remaining"] as? Int ?? 100
                            return AgyAccountItem(
                                email: em,
                                file: a["file"] as? String ?? "",
                                projectId: a["project_id"] as? String ?? "",
                                disabled: a["disabled"] as? Bool ?? false,
                                isPaused: a["is_paused"] as? Bool ?? false,
                                tier: a["tier"] as? String ?? "Pro",
                                modelTags: a["model_tags"] as? [String] ?? [],
                                quotaLoaded: a["quota_loaded"] as? Bool ?? false,
                                isAvailable: a["is_available"] as? Bool ?? true,
                                isProbeError: a["is_probe_error"] as? Bool ?? false,
                                errorHint: a["error_hint"] as? String ?? "",
                                inCooldown: a["in_cooldown"] as? Bool ?? false,
                                cooldownRemaining: a["cooldown_remaining"] as? String ?? "",
                                cooldownSummary: a["cooldown_summary"] as? String ?? "",
                                authIndex: a["auth_index"] as? String ?? "",
                                gemini5hRemaining: g5Rem,
                                gemini5hUsed: a["gemini_5h_used"] as? Int ?? max(0, 100 - g5Rem),
                                gemini5hReset: a["gemini_5h_reset"] as? String ?? "",
                                geminiWeeklyRemaining: gWkRem,
                                geminiWeeklyUsed: a["gemini_weekly_used"] as? Int ?? max(0, 100 - gWkRem),
                                geminiWeeklyReset: a["gemini_weekly_reset"] as? String ?? ""
                            )
                        }
                    }
                    
                    if let gem = json["gemini"] as? [String: Any] {
                        self.agyGemini5hRemaining = gem["five_hour_remaining"] as? Int ?? self.agyGemini5hRemaining
                        self.agyGemini5hRefresh = gem["five_hour_refresh"] as? String ?? self.agyGemini5hRefresh
                        self.agyGeminiWeeklyRemaining = gem["weekly_remaining"] as? Int ?? self.agyGeminiWeeklyRemaining
                        self.agyGeminiWeeklyRefresh = gem["weekly_refresh"] as? String ?? self.agyGeminiWeeklyRefresh
                        self.geminiUsed = 100 - self.agyGemini5hRemaining
                        self.geminiReset = self.agyGemini5hRefresh
                    }
                    
                    if let cg = json["claude_gpt"] as? [String: Any] {
                        self.agyClaudeGpt5hText = cg["five_hour_text"] as? String ?? self.agyClaudeGpt5hText
                        self.agyClaudeGpt5hRemaining = cg["five_hour_remaining"] as? Int ?? self.agyClaudeGpt5hRemaining
                        self.agyClaudeGpt5hRefresh = cg["five_hour_refresh"] as? String ?? self.agyClaudeGpt5hRefresh
                        self.agyClaudeGptWeeklyRemaining = cg["weekly_remaining"] as? Int ?? self.agyClaudeGptWeeklyRemaining
                        self.agyClaudeGptWeeklyRefresh = cg["weekly_refresh"] as? String ?? self.agyClaudeGptWeeklyRefresh
                        self.agyClaudeUsed = 100 - self.agyClaudeGptWeeklyRemaining
                        self.agyClaudeReset = self.agyClaudeGptWeeklyRefresh
                        self.agyGptUsed = self.agyClaudeUsed
                    }
                    self.onUpdate?()
                }
            }.resume()
        }
        
        if let poolUrl = URL(string: "\(self.baseUrl)/v1/pool-status") {
            refresh.enter()
            URLSession.shared.dataTask(with: authedRequest(poolUrl)) { data, response, _ in
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let json = status == 200 ? data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } : nil
                let accounts = json?["accounts"] as? [[String: Any]]
                DispatchQueue.main.async {
                    defer { refresh.leave() }
                    guard self.completeQuotaRequest(.claude, started: started, accounts: accounts, status: status),
                          let json, let accs = accounts else { return }
                    var parsedList: [PoolAccountItem] = []
                    for a in accs {
                        let em = a["email"] as? String ?? ""
                        let nm = a["name"] as? String ?? em
                        let isAvail = a["is_available"] as? Bool ?? false
                        let isProbeErr = a["is_probe_error"] as? Bool ?? false
                        let errHint = a["error_hint"] as? String ?? ""
                        let rem5h = a["remaining_5h"] as? Int ?? 0
                        let u5h = a["used_5h"] as? Int ?? (100 - rem5h)
                        let r5h = a["reset_5h"] as? String ?? ""
                        let remWk = a["remaining_weekly"] as? Int ?? 0
                        let uWk = a["used_weekly"] as? Int ?? (100 - remWk)
                        let rWk = a["reset_weekly"] as? String ?? ""
                        let pln = a["plan"] as? String ?? "Max"
                        let disabled = a["is_disabled"] as? Bool ?? false
                        let paused = a["is_paused"] as? Bool ?? false
                        let scopedList: [ScopedQuota] = (a["scoped_weekly"] as? [[String: Any]] ?? []).compactMap { w in
                            guard let model = w["model"] as? String, let used = w["used"] as? Double else { return nil }
                            return ScopedQuota(model: model, used: Int(used.rounded()), resetText: w["reset_text"] as? String ?? "")
                        }

                        parsedList.append(PoolAccountItem(
                            email: em,
                            name: nm,
                            plan: pln,
                            isAvailable: isAvail,
                            isProbeError: isProbeErr,
                            errorHint: errHint,
                            remaining5h: rem5h,
                            used5h: u5h,
                            reset5h: r5h,
                            remainingWeekly: remWk,
                            usedWeekly: uWk,
                            resetWeekly: rWk,
                            isDisabled: disabled,
                            isPaused: paused,
                            scoped: scopedList,
                            has5hLimit: a["has_5h_limit"] as? Bool ?? true,
                            inCooldown: a["in_cooldown"] as? Bool ?? false,
                            cooldownRemaining: a["cooldown_remaining"] as? String ?? "",
                            cooldownSummary: a["cooldown_summary"] as? String ?? "",
                            authIndex: a["auth_index"] as? String ?? "",
                            resetCredits: ResetCreditsInfo.parse(a["reset_credits_status"] as? String == "stale" ? nil : a["reset_credits"] as? [String: Any])
                        ))
                    }
                    self.claudeAccounts = parsedList

                    let targetAccount = Self.currentAccount(in: parsedList)
                    
                    if let current = targetAccount {
                        self.claudeEmail = current.email
                        self.claudePlan = current.plan
                        self.claude5h = current.used5h
                        self.claudeHas5h = current.has5hLimit
                        self.claude7d = current.usedWeekly
                        if current.isProbeError {
                            let label = self.reading(.claude, current.email)?.error ?? "Không đọc được hạn mức"
                            self.claude5hReset = label
                            self.claude7dReset = label
                        } else {
                            self.claude5hReset = current.reset5h.isEmpty ? "Đầy đủ" : current.reset5h
                            self.claude7dReset = current.resetWeekly
                        }
                        self.claudePaceReserve = current.remaining5h
                        self.claudeScoped = current.scoped
                        self.claudeResetCredits = current.resetCredits
                    }
                    
                    if let cs = json["console"] as? [String: Any] {
                        self.consoleKeys = (cs["keys"] as? [[String: Any]] ?? []).map {
                            ConsoleKeyItem(id: $0["id"] as? String ?? "", org: $0["org"] as? String ?? "", state: $0["state"] as? String ?? "", enabled: $0["enabled"] as? Bool ?? true)
                        }
                    } else {
                        self.consoleKeys = []
                    }
                    self.routingOrder = json["order"] as? [String] ?? []
                    if let bk = json["backup"] as? [String: Any] {
                        let fb = bk["fallback"] as? [String: Any] ?? [:]
                        self.backup = BackupInfo(
                            online: bk["online"] as? Bool ?? false,
                            latencyMs: bk["latency_ms"] as? Int ?? 0,
                            enabled: fb["enabled"] as? Bool ?? false,
                            models: (bk["models"] as? [[String: Any]] ?? []).map {
                                BackupModelItem(key: $0["key"] as? String ?? "", label: $0["label"] as? String ?? "", usable: $0["usable"] as? Bool ?? false, selected: $0["selected"] as? Bool ?? false)
                            }
                        )
                    } else {
                        self.backup = nil
                    }

                    // Parse Gateway Telemetry
                    if let gw = json["gateway"] as? [String: Any] {
                        self.gwEnabled = gw["enabled"] as? Bool ?? true
                        self.gwProviderName = gw["provider_name"] as? String ?? self.gwProviderName
                        self.gwBaseUrl = gw["base_url"] as? String ?? self.gwBaseUrl
                        self.gwKeyAlias = gw["key_alias"] as? String ?? self.gwKeyAlias
                        self.gwSpendFormatted = gw["spend_formatted"] as? String ?? self.gwSpendFormatted
                        self.gwMaxBudgetFormatted = gw["max_budget_formatted"] as? String ?? self.gwMaxBudgetFormatted
                        if let sp = gw["spend_percent"] as? Double {
                            self.gwSpendPercent = sp
                        } else if let sp = gw["spend_percent"] as? Int {
                            self.gwSpendPercent = Double(sp)
                        }
                        self.gwIsActiveNow = gw["is_active_now"] as? Bool ?? false
                        self.gwLastActiveHuman = gw["last_active_human"] as? String ?? self.gwLastActiveHuman
                        self.gwLastActiveTime = gw["last_active_time"] as? String ?? self.gwLastActiveTime
                        
                        if let cmds = gw["quick_commands"] as? [[String: Any]] {
                            var parsedCmds: [GatewayCommandItem] = []
                            for c in cmds {
                                let t = c["title"] as? String ?? ""
                                let d = c["description"] as? String ?? ""
                                let cmd = c["command"] as? String ?? ""
                                parsedCmds.append(GatewayCommandItem(title: t, description: d, command: cmd))
                            }
                            self.gwQuickCommands = parsedCmds
                        }
                    }
                    
                    self.onUpdate?()
                }
            }.resume()
        }
        
        refresh.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.isRefreshingQuota = false
            if self.quotaRefreshQueued {
                self.quotaRefreshQueued = false
                self.fetchData(queueIfBusy: false)
            }
        }
        self.fetchSystemData()
    }
    
    func fetchSystemData() {
        guard let url = URL(string: "\(self.hostUrl)/v1/system-telemetry") else { return }
        URLSession.shared.dataTask(with: authedRequest(url)) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            DispatchQueue.main.async {
                // 1. Metrics
                if let m = json["metrics"] as? [String: Any] {
                    var h = HostMetricInfo()
                    h.cpuPercent = m["cpu_percent"] as? Double ?? 0.0
                    h.cpuCount = m["cpu_count"] as? Int ?? 0
                    if let la = m["load_avg"] as? [Double] { h.loadAvg = la }
                    h.ramTotalGb = m["ram_total_gb"] as? Double ?? 0.0
                    h.ramUsedGb = m["ram_used_gb"] as? Double ?? 0.0
                    h.ramPercent = m["ram_percent"] as? Double ?? 0.0
                    h.diskTotalGb = m["disk_total_gb"] as? Double ?? 0.0
                    h.diskUsedGb = m["disk_used_gb"] as? Double ?? 0.0
                    h.diskFreeGb = m["disk_free_gb"] as? Double ?? 0.0
                    h.diskPercent = m["disk_percent"] as? Double ?? 0.0
                    h.diskFreePercent = m["disk_free_percent"] as? Double ?? 0.0
                    h.uptime = m["uptime"] as? String ?? "-"
                    self.sysMetrics = h
                }
                
                // 2. Ports
                if let rawPorts = json["ports"] as? [[String: Any]] {
                    var pList: [PortInfo] = []
                    for p in rawPorts {
                        let pt = p["port"] as? Int ?? 0
                        let h = p["host"] as? String ?? ""
                        let pid = p["pid"] as? Int
                        let proc = p["process"] as? String ?? ""
                        let cmd = p["command"] as? String ?? ""
                        let cwd = p["cwd"] as? String ?? ""
                        let u = p["user"] as? String ?? ""
                        let isD = p["is_docker"] as? Bool ?? false
                        let proj = p["project"] as? String ?? ""
                        let isInt = p["is_internal"] as? Bool ?? false
                        pList.append(PortInfo(port: pt, host: h, pid: pid, process: proc, command: cmd, cwd: cwd, user: u, isDocker: isD, project: proj, isInternal: isInt))
                    }
                    self.sysPorts = pList
                }
                
                // 3. Services
                if let rawSvcs = json["services"] as? [[String: Any]] {
                    var sList: [ServiceInfo] = []
                    for s in rawSvcs {
                        let nm = s["name"] as? String ?? ""
                        let un = s["unit"] as? String ?? ""
                        let act = s["active"] as? Bool ?? false
                        let ver = s["version"] as? String ?? ""
                        let pt = s["port"] as? Int
                        let canR = s["can_restart"] as? Bool ?? false
                        let canU = s["can_update"] as? Bool ?? false
                        sList.append(ServiceInfo(name: nm, unit: un, active: act, version: ver, port: pt, canRestart: canR, canUpdate: canU))
                    }
                    self.sysServices = sList
                }
                
                // 4. Docker
                if let rawD = json["docker"] as? [[String: Any]] {
                    var dList: [DockerContainerInfo] = []
                    for d in rawD {
                        let cid = d["id"] as? String ?? ""
                        let nm = d["name"] as? String ?? ""
                        let st = d["status"] as? String ?? ""
                        let img = d["image"] as? String ?? ""
                        let pts = d["ports"] as? String ?? ""
                        dList.append(DockerContainerInfo(id: cid, name: nm, status: st, image: img, ports: pts))
                    }
                    self.sysDocker = dList
                }
                
                // 5. Tunnels
                if let rawT = json["tunnels"] as? [[String: Any]] {
                    var tList: [TunnelInfo] = []
                    for t in rawT {
                        let tid = t["id"] as? String ?? ""
                        let typ = t["type"] as? String ?? ""
                        let tgt = t["target"] as? String ?? ""
                        let u = t["url"] as? String ?? ""
                        let act = t["is_active"] as? Bool ?? false
                        let isQ = t["is_quick"] as? Bool ?? false
                        let pt = t["port"] as? Int
                        let stAt = t["started_at"] as? String
                        tList.append(TunnelInfo(id: tid, type: typ, target: tgt, url: u, isActive: act, isQuick: isQ, port: pt, startedAt: stAt))
                    }
                    self.sysTunnels = tList
                }
                
                self.onUpdate?()
            }
        }.resume()
    }
    
    func killPort(port: Int, pid: Int?) {
        guard let url = URL(string: "\(self.hostUrl)/v1/kill-port") else { return }
        self.sysActionMessage = "Đang dừng port \(port)..."
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(Self.bridgeSecret)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["port": port]
        if let p = pid { body["pid"] = p }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        URLSession.shared.dataTask(with: req) { data, _, _ in
            DispatchQueue.main.async {
                self.sysActionMessage = "Đã tắt tiến trình port \(port)!"
                self.fetchSystemData()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.sysActionMessage = "" }
            }
        }.resume()
    }
    
    func startQuickTunnel(port: Int) {
        guard let url = URL(string: "\(self.hostUrl)/v1/tunnel-start") else { return }
        self.isStartingTunnel = true
        self.sysActionMessage = "Đang tạo Cloudflare Tunnel cho port \(port)..."
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(Self.bridgeSecret)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["port": port]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        URLSession.shared.dataTask(with: req) { data, _, _ in
            DispatchQueue.main.async {
                self.isStartingTunnel = false
                guard let data = data,
                      let res = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let ok = res["ok"] as? Bool, ok else {
                    self.sysActionMessage = "Tạo Tunnel thất bại!"
                    return
                }
                self.sysActionMessage = "Tunnel tạo thành công!"
                self.fetchSystemData()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.sysActionMessage = "" }
            }
        }.resume()
    }
    
    func stopQuickTunnel(tunnelId: String) {
        guard let url = URL(string: "\(self.hostUrl)/v1/tunnel-stop") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(Self.bridgeSecret)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["tunnel_id": tunnelId]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        URLSession.shared.dataTask(with: req) { _, _, _ in
            DispatchQueue.main.async {
                self.sysActionMessage = "Đã đóng tunnel!"
                self.fetchSystemData()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.sysActionMessage = "" }
            }
        }.resume()
    }
    
    func restartManagedService(name: String) {
        guard let url = URL(string: "\(self.hostUrl)/v1/restart-service") else { return }
        self.sysActionMessage = "Đang khởi động lại \(name)..."
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(Self.bridgeSecret)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["service": name]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        URLSession.shared.dataTask(with: req) { _, _, _ in
            DispatchQueue.main.async {
                self.sysActionMessage = "Đã restart \(name)!"
                self.fetchSystemData()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { self.sysActionMessage = "" }
            }
        }.resume()
    }
}

let ICON_CLAUDE_B64 = "iVBORw0KGgoAAAANSUhEUgAAACQAAAAkCAYAAADhAJiYAAAAAXNSR0IArs4c6QAAADhlWElmTU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAJKADAAQAAAABAAAAJAAAAAAJxsHGAAAD3klEQVRYCe2XW2iPYRzH95+Z04hGQuSUY84XWivEWDnkAheKckHRLpDCxS52JadyulDChuSGlaQcyiE0zFkjIYxtFCbMYcbr8333PNuz17t5/3+a0n71eX/H5/c8e97/+7zvkpJa5H/eAc/zZsEUiP3zv5NFLAYrq8IWRDIL7kJmWP6vxpjkCFgpxUgJTkDshik4FMxF9ZOjFlJ3zqntjT3X8ZNYiG7jCBN75OZkk+8FfYLxhH2apcJ9sFLsNiOYbhPoBYHcfGLV8BmGuLk/smk2FVyZZBsSHOokRjnxmcS/Oblcm4usGdwBiuE1LHUH4h8FK+dtjsBEE/yKbq04ehxUmbhUDYy0YyJrBnXXaEcOYLc3kwzA/uLkskxct0Vy3fjdsJ/5kfrL2siLCBbSY299H9+6w3WQmWyzkysysTUmthudAmeNb1VhcI64fTothPe2I/oDLIAu8AasTMfYbpwc9AabMPohulPcCwgbQKOBcMk0tqoAI9c66DNw0Pi70D+MLaXf1Niw3gnHaJgMK+ETWCm3BlpP0T3Hd80VYRNTEINfDtew2kZjNNBuXYCocovCVtAOMmE57IGr8BEqoOlziQL/kW1sVeS1W6tAh9zv5CYFep2455A75hVOF3euBm9tkpNJnobP8BYqHf0OW1RAOaTDFoj6+qmh9h7oWNApfwFKYrGYh66T4IJSyeyEodAR9GR0MLRFxyP6o3QkaGJxmcmr0E1KgwU1VcnuqbaNg3bzUBNjqslpJ1/BR9BOfIM3htfofBZZhk5cWFhPyIfvIHEf8dpI7VU/6Dw4C+7TiVsnOsv6JbQaBur9pgnsu+kt9jqohMYWtYOcHm99KWTAajgGGit5DmPiXhCDFkEZWNHH2mB4YALbjHbfcSbkH5gNnlwSWuQw0E8gujBAt+cEWHmJMUcd0IUmuA+9xNjL0DqZJafgom953kl0WvSZQyppMBzs1qpvAfhnBlrnkEQ7lAab5CAas963ai9zUPuNfwWtoyIxYfAE0IF2H7JtF+yJoLhuz2jF0XYXu2JrgU9BotusF3GeHKQEetpecWsGt3IH4fcC3TZJjs1h60OuGvxjBD0NrBSoDmc2aMefQA87NmFNEz0pRSA5bBth9/MjnvfCxqSJ7TVxqRkm1hf7PIx3axOyabIVJJfA/3o0k8zzo553zW1MrCM8Dsu5dQnbNNb5cxs6u03wN4LkuBuXTSwDauBxMNeYH8/3iN5vlRz1HwLN7Pa/DMSTqNUt7k88OCZYWudHfVOreWnIYtTI/lP4sK6rY5hx+mpoHmEH2kA2xLPbzbO4llmaYwd+AqWYtWtPxbPfAAAAAElFTkSuQmCC"

let ICON_AGY_B64 = "iVBORw0KGgoAAAANSUhEUgAAACQAAAAkCAYAAADhAJiYAAAAAXNSR0IArs4c6QAAADhlWElmTU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAJKADAAQAAAABAAAAJAAAAAAJxsHGAAACaUlEQVRYCe2XwUtVQRTGfSphQmBqIRhtkmgjESL4SjCIQMKIai2Em6BlC2lfEQiiixYtIvoHWuXahS7ColVGkVAthAjUTSqo4Os3oL7HuWdmzni5DwQHPt6dc77vO+fOXObe19BwPI7YCpTy9lupVAbwuAKawBcwXyqVdvmt76CRHvAZyPGdgGuwfoOCl8CK7KRmvs51uS4dUagFfK0p7rtcJtFeeFMUGfd1oMSnCm2Igq1gTSnsC22R6EppqjGFDHcUnE7QnID7MIGfRuVuF3xLEYj/Jpf7eMl0iumFQNFY6mrG0BNI2bJ7Hg9L+L6F5DgpDd22mio8s9a0t+xHG0VWgHs9HHZc5JWyFBNbV+gmRnmacX0Mx5pxeWtDJrNIQZOHdcuWKdYdKRhLb0JoZ9u2QsToCvH89GKQtxnXQysYchehEW0I8YjHwH3zvAXXwRnQCdx58xLsAG34vDSuHmOFPiin3gYx7zNBbgCsKrqfehVjFMNzYFcxvhuzQDMIdhRtX0zrzWP2WDF84xWIBNrnin5C0OxTzBaF4V/m5rc9XPcx90N4/GHebO9ij4nomjBy07FUIzS3FB/zu+2gHibvhdFH5qZz68CkenMzwuuT5ATniPuFwTbzy0FRIIn2PPgnPG0vXERNQP69eRqoZ0rh+Ug09Iu5OyzDA9IzIZxjnv4QKmXweSe8Xyu0agjyAyH4xryjysh3hZf7kyAP2ieqK8QyqD3I3LadVck5gnieArNgf7iDN3vqE5zeYzjCK3AyR92gFO9m8ALsL8BkRkCyDdwBPZlkQQFqdYMboLCbL6j1Y9vqCvwHoDyc53bTRvcAAAAASUVORK5CYII="

// Official DeepSeek Whale Brand Icon from steipete/CodexBar (Template Monochrome PNG)
let ICON_DEEPSEEK_B64 = "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAABmJLR0QA/wD/AP+gvaeTAAAEoElEQVRoge2ZfWhWVRzHv8e5Tc23lqyyciILXRkJWuFLf2wVagUVYqJE1CoINYioYIRl2QtBBQVJBEVBhRJlRv3RexQRYYIWZFAxs7ZWviwdNd30+fTHuQ+d3Z1777n3eSYU+8JgnPt7+X7Pc875/c690ihG8d8GMAtoKupvqkmmDGCMpHmSmiT1S/rYGDOQYPu6pH5jzI0jwSUXgOnAw0AP/6IErEqwrwf6gN+AsUVyBjlFM7pEUqukOZKmSjpF0oCkHyV1Slog6RpJtTH3DmPM1oTQF0uaGP2tk/R0Tv6ZxA3QDvxEMRwEalLir3RsjwMPAeMCeN0EbMsymgZ8VJB4Gb9k5LjN4/MNcGaKzzLgGNAtJSwh4CxJn0pqzpqNDJwNXG6M+TDhea9n7AJJr8kuVwHnSlou6TRJLZKuk+XtnxzsxtpV4cy72A8sSci1OMVvHvAodmn58EqSgKeqSL6Mo8ByT64p2OXgw56MmHf4yLdij72RQD/Q6sn5foFYJewyHxLIADurydiDQ8DsWN7rC8QZvqeAq6vLNRHfA1NiE/d5Dv9BYIFPwDsjwTYB27HFsZy7GegO9L3TR74Bq+xk4oEYh7nYJZaEY8DaYeQj59UnhfJQlIBbYjze9NjtBTYDM33cy4VsoTPWK2mnpB5JkyXNlTTLq7wyGEnPA7XGmOcAI2lRzOZZY8z6zEjAZ47iGZ7nM4C7gZ9H6NfYDqzyjG8KmooYsfEpdvXAeqArB7kSsAG4AXgvp7AHQwW41fCcAPupwFuBJPYRdaTYI/PxHAJuDiFfE3OaHyjaAPeS3Ku4+B14IcplgDcCBcT3hJfIWIa2DytDBDj+7WS3H+uwt64rI5/pwJEAAQ1Z+ccYY45LOuyMXZhHgDHmRUl3ZZidIalO0oTIp1tS1gbtMsYcCiIB/OCofjfIaXiMJwJmdIVjPwk4nGKbdA0dgnI5P+CMXQrUFdDQIemrDJul5X+MMX2StqTYfhGcGdgSU98W7Dw0TgvJ/T3ACWAtdiM3Ap+k2J6XJ/F9MefCbweATSmkyviT9NPru7xJL4sFOADUFxQwkfDOMgkb8yYdj70xuVhdREAU79YKyA8SUEx9Sd+OBdqF07PnjFUDfFtQQNDp40u6xhNsTaFgNt4VBcgPAi1FE47DlnwXncCkCkSEtgxlbC6aq5zwfk/Ql1LsG4AvgXuA+DtRAU3AX4Hku3DuykUFTAb+8ARvT7A/3bH5Gv9dYkMA+RKwrCLyTkLfCTIIXJtgv9ux6wEWx57XATsyBDxTFfJRQgN84ElyFM+mxnaaLv4GrorZNAO9KQJup+D3gSQR0/C/Ui8BjwETHNtFHrsBYnUEaIvGk7AX+9q80NHtE3E+yd3iQeBl4MkosQ8nsPdo48RcQXqvBLb+DNtLRUUsZXiFzovdQAf2F5hPWK+U61KVJaKN9L49L45g34c+gq3W7i+yH3gVZ4lWS8RsircGLn4FLorFrgVOpdIaECCiHthIeGGKYyvQOKIkA4U0Yj/GdQaQ7sVelhZmRy6Gwh+6safLHEmXSJopqVH2o3afpH2S9kjaEb00GMX/Fv8AkgohsjDF8bwAAAAASUVORK5CYII="

let ICON_CODEX_B64 = "iVBORw0KGgoAAAANSUhEUgAAACQAAAAkCAYAAADhAJiYAAAE/klEQVR42r2YaYhWVRjH//d9x3dSG1xyFGqk0kwCixYKyRq1lPkgLdCKYGFlBgaTYIuYlIEtWPjBRIQWKoxCFDVsoUQNLSJDraEFslxCzMpsUdNm5teH/hcej/edeZ2wC4d7luc893+e/Z4MUA+fLPR7zCR96nqwp+x3RwKu7Ln/BC47CQllbp1hrq/HR8JcyaBKQXrUCrR0EmDwx5slvSDpa0n7Je2RtFFSq6T+psHS6gjjcqLmHksoZ1KRtETSVI8PSNolqZ+kYZ7bLek+SVskjTSQA5J2SDoWhNBZ9WtAVy0DykAd8Bb/PmuBZqCPaSrA2cBTXm8HjnH88z3wGNDPe0rVvtkdoLLfj5vxggRs3j8HeDEA2O7xYuAd4IjnvwEu6wpUV2DqvGkI8BewOYCsc38g8GQA8h4wJgEr4CxgoWn2AyNMU6oVUDn0W81okpnk7W5gr9e+Am6qwqtX6M8x/fvVpNQVmKuANbaHQ0CT5wcDG834D2BWsKe8jQOWAOPD3Gl+f+i9VxQcXtXAPBjU0AEcNBAB14RTNiX7zwNeSQz6ZeDcQHMb0AnMC6ZRCCgHc2/Q9XXAeoNq9PrVHj8S9jYAc4HfvXcLMAP4xONDpq/3wQBWdiWhXJdDvflg8IYNPtEgj5vN8GGPJwPfeu4wMDV8oAJMB370ehtwl0PDByGsnAAoF1vuMa0B/foE0DjTvOZTAhwFDri/IthH3hqBZxIzWFRNZdFz2nzKAUFqKaAJiY28Dgy3K78Z5pcW2NiocIitBnqc+8cA1+AAtj3RbQ5oiGnHm+G2xIvyNh74wjQ/AzOB3gnNo15fk7p/BHS6AW1JRLnOIq6EDwI8FOyk5JbTzE5SyOfADQnf1V67NgogZvvDkn6QNFxSn1Dv9HJCnOn3r57v7QzembSypHq/J0t6TtKFklZJmm++mfuSNE0FtUudma1zCdEcSobFzthPS/pI0qSkSswKKoN2v/dImiVpooFMDPu2SfpJ0uhQ3GVpDLrI9vJZEvKHOvJGL3kiqQjKQf3zTDfO8xV74qbke586TzbkvIoC47Nmtip4Vt5GO34A/Onc1JAEyDnAL6bJjX6A7WlzOEQJ2GHa+iJAsfZZa4Z7gDsLkuAUYLdpdgC3AjcD34WaCKcZuQ6KgEpOJx1poi0qOeRa5m+LE4t6bEJbsae1B1W2280XeDw2AfRx0MQi09wRv53W1Ngwh9ngr5S0VNIYSRskvSrpfNM2ueV/IcskjZK0UNJvBb9HWaizp0i6X1KbpOVhrWq2X2H0TSF/bfLcEeANGylOoBMSPnMtrVxC/b1vKzA/lC6XFgXGIpXN9qZoPxlwTyjK9gLT0lwE3G7bw5WBgDOCoQN8aQc5oUhLAeWLI+3+2z1XF8JAI3BLKEfydrkNNE+2c124Zc51R230M50VTig9uqsYXzLzJSG+ZAX0ZwLPJ8l2RCLx6V67PnH7mor8nLi/AxeuiVqSJNkIPOBCLk+2LWE9p+0L7HJN1BB+Hk7qNyiXxCBgeTj9PkfxNseQ3NVnVOEzGHg32GOhmmr9DYrqabFn7XS9tN/BMy8zVgM3AhdYhaMsvX1en18LmFp+FFNdl22QlaC2ZVR/9gXJlLoDA9R8+1F0BVMO40sktUi6WNJASTslrZf0toNk1//zPbyOKbqkKrqiKTpMx6m4H+ruWqcU7oGykA44VRdW/8vzD9Ufl2N+JBYkAAAAAElFTkSuQmCC"

func loadTemplateIcon(name: String) -> NSImage? {
    if let img = NSImage(contentsOfFile: "/tmp/icon-\(name).png") {
        img.isTemplate = true
        img.size = NSSize(width: 16, height: 16)
        return img
    }
    let b64: String
    if name.contains("deepseek") {
        b64 = ICON_DEEPSEEK_B64
    } else if name.contains("claude") {
        b64 = ICON_CLAUDE_B64
    } else if name.contains("codex") {
        b64 = ICON_CODEX_B64
    } else {
        b64 = ICON_AGY_B64
    }
    if let data = Data(base64Encoded: b64), let img = NSImage(data: data) {
        img.isTemplate = true
        img.size = NSSize(width: 16, height: 16)
        return img
    }
    return nil
}

// MARK: - External Gateway & DeepSeek Detail Window View
struct GatewayDetailView: View {
    @ObservedObject var state: QuotaState
    @State private var copiedCommand: String? = nil
    
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 12) {
                if let dsImg = loadTemplateIcon(name: "deepseek") {
                    Image(nsImage: dsImg)
                        .resizable()
                        .renderingMode(.template)
                        .foregroundStyle(Color.primary)
                        .frame(width: 30, height: 30)
                } else {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(Color.primary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(self.state.gwProviderName)
                            .font(.title2)
                            .fontWeight(.bold)
                        
                        if self.state.gwIsActiveNow {
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(Color(red: 52/255, green: 199/255, blue: 89/255))
                                    .frame(width: 6, height: 6)
                                Text("Đang sử dụng")
                                    .font(.caption2.bold())
                                    .foregroundStyle(Color(red: 52/255, green: 199/255, blue: 89/255))
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color(red: 52/255, green: 199/255, blue: 89/255).opacity(0.12))
                            .cornerRadius(4)
                        }
                    }
                    Text("Giám sát API Usage Spend & Quản lý lệnh chạy mô hình DeepSeek")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                
                Button(action: {
                    self.state.fetchData()
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                        Text("Làm mới")
                    }
                    .font(.caption)
                }
            }
            
            Divider()
            
            // Spend Metrics Card
            VStack(alignment: .leading, spacing: 8) {
                Text("Thông số Chi phí & Ngân sách")
                    .font(.headline)
                
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Đã tiêu thụ:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(self.state.gwSpendFormatted)
                            .font(.system(size: 20, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color.primary)
                    }
                    .frame(minWidth: 110, alignment: .leading)
                    
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Hạn mức tối đa:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(self.state.gwMaxBudgetFormatted)
                            .font(.system(size: 20, weight: .bold, design: .monospaced))
                            .foregroundStyle(.primary)
                    }
                    .frame(minWidth: 110, alignment: .leading)
                    
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Hoạt động gần nhất:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 4) {
                            Text(self.state.gwLastActiveHuman)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(self.state.gwIsActiveNow ? Color(red: 52/255, green: 199/255, blue: 89/255) : Color.primary)
                        }
                    }
                    Spacer()
                }
                .padding(10)
                .background(Color(white: 0.14))
                .cornerRadius(6)
                
                // Progress Bar
                VStack(alignment: .leading, spacing: 4) {
                    UsageProgressBar(
                        percent: max(0.5, self.state.gwSpendPercent),
                        tint: Color(red: 90/255, green: 130/255, blue: 255/255)
                    )
                    HStack {
                        Text("Đã dùng \(String(format: "%.3f", self.state.gwSpendPercent))% ngân sách tháng")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("Key Alias: \(self.state.gwKeyAlias) · \(self.state.gwBaseUrl)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            
            Divider()
            
            // Quick Commands Section (1-Click Copy)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Lệnh chạy sẵn (1-Click Sao chép vào Terminal):")
                        .font(.headline)
                    Spacer()
                    if let copied = copiedCommand {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color(red: 52/255, green: 199/255, blue: 89/255))
                            Text("Đã sao chép: \(copied)")
                                .font(.caption2.bold())
                                .foregroundStyle(Color(red: 52/255, green: 199/255, blue: 89/255))
                        }
                    }
                }
                
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(self.state.gwQuickCommands) { cmdItem in
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cmdItem.title)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Text(cmdItem.description)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                    Text(cmdItem.command)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(Color(white: 0.85))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 2)
                                        .background(Color.black.opacity(0.35))
                                        .cornerRadius(3)
                                }
                                
                                Spacer()
                                
                                Button(action: {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(cmdItem.command, forType: .string)
                                    self.copiedCommand = cmdItem.title
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                                        if self.copiedCommand == cmdItem.title {
                                            self.copiedCommand = nil
                                        }
                                    }
                                }) {
                                    HStack(spacing: 4) {
                                        Image(systemName: self.copiedCommand == cmdItem.title ? "checkmark" : "doc.on.doc")
                                        Text(self.copiedCommand == cmdItem.title ? "Đã chép" : "Sao chép")
                                    }
                                    .font(.system(size: 11, weight: .medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(self.copiedCommand == cmdItem.title ? Color(red: 52/255, green: 199/255, blue: 89/255) : Color.accentColor)
                            }
                            .padding(8)
                            .background(Color(white: 0.12))
                            .cornerRadius(6)
                        }
                    }
                    .padding(2)
                }
                .frame(height: 190)
            }
            
            Spacer()
            
            HStack {
                Spacer()
                Button("Đóng") {
                    AppDelegate.shared?.gatewayWindow?.close()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 580, height: 530)
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static var shared: AppDelegate?
    
    var claudeItem: NSStatusItem!
    var agyItem: NSStatusItem!
    var codexItem: NSStatusItem!
    var ubuntuItem: NSStatusItem!
    var unifiedQuotaItem: NSStatusItem!
    var usageWindow: NSWindow?
    
    let state = QuotaState()
    var timer: Timer?
    var telemetryTimer: Timer?
    var settingsWindow: NSWindow?
    var gatewayWindow: NSWindow?
    var accountAuthWindow: NSWindow?
    var opsWindow: NSWindow?
    lazy var opsModel = OpsModel(state: state)
    
    var opsPollTimer: Timer?
    var quickOpenTimer: Timer?
    private weak var trackingStatusMenu: NSMenu?
    private let refreshShortcut = MenuRefreshShortcut()

    func menuWillOpen(_ menu: NSMenu) {
        if menu === ubuntuItem.menu {
            opsModel.refreshStatus()
            quickOpenTimer?.invalidate()
            quickOpenTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true, block: { [weak self] _ in self?.opsModel.refreshStatus() })
            RunLoop.main.add(quickOpenTimer!, forMode: .common)
        }
        state.quotaClock = Date()
        self.adjustMenuHostingHeights()
        trackingStatusMenu = menu
        refreshShortcut.start { [weak self] in self?.refreshClicked() }
        state.providerHealth.refreshIfDue()
        if state.refreshOnOpen {
            state.fetchData(queueIfBusy: false)
        } else {
            state.fetchSystemData()
        }
    }
    
    var claudeHostingView: NSView?
    var agyHostingView: NSView?
    var codexHostingView: NSView?
    var ubuntuHostingView: NSView?
    
    func adjustMenuHostingHeights() {
        if let ch = claudeHostingView {
            let h = ch.fittingSize.height
            if h > 50 {
                ch.frame = NSRect(x: 0, y: 0, width: 365, height: h)
            }
        }
        if let ah = agyHostingView {
            let h = ah.fittingSize.height
            if h > 50 {
                ah.frame = NSRect(x: 0, y: 0, width: 365, height: h)
            }
        }
        if let xh = codexHostingView {
            let h = xh.fittingSize.height
            if h > 50 {
                xh.frame = NSRect(x: 0, y: 0, width: 365, height: h)
            }
        }
        if let uh = ubuntuHostingView {
            let h = uh.fittingSize.height
            if h > 50 {
                uh.frame = NSRect(x: 0, y: 0, width: quickMenuWidth, height: h)
            }
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if trackingStatusMenu === menu {
            trackingStatusMenu = nil
            refreshShortcut.stop()
        }
        if menu === ubuntuItem.menu {
            quickOpenTimer?.invalidate()
            quickOpenTimer = nil
        }
    }

    func openOps(host: OpsHost, section: OpsSection) {
        ubuntuItem.menu?.cancelTracking()
        opsModel.switchHost(host)
        opsModel.section = opsModel.available(section) ? section : .overview
        openOpsWindow()
    }
    
    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Đóng cửa sổ", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Thoát OrbiterMenuBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    private func installStatusMenu<Content: View>(
        on statusItem: NSStatusItem,
        width: CGFloat = 365,
        commands: [StatusMenuCommand],
        @ViewBuilder content: () -> Content
    ) -> NSView {
        let menu = RefreshableStatusMenu()
        menu.onRefresh = { [weak self] in self?.refreshClicked() }
        let hosting = NSHostingView(rootView: MenuGlassContainer(state: state, commands: commands, onCommand: { [weak self, weak menu] command in
            if command.keepsMenuOpen {
                self?.refreshClicked()
                return
            }
            menu?.cancelTracking()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                NSApp.sendAction(command.action, to: self.target(for: command), from: nil)
            }
        }, content: content))
        hosting.frame.size = NSSize(width: width, height: hosting.fittingSize.height)
        let body = NSMenuItem()
        body.view = hosting
        menu.addItem(body)

        for command in commands where !command.key.isEmpty && !command.keepsMenuOpen {
            let shortcut = NSMenuItem(title: command.title, action: command.action, keyEquivalent: command.key)
            shortcut.target = target(for: command)
            shortcut.isHidden = true
            shortcut.allowsKeyEquivalentWhenHidden = true
            menu.addItem(shortcut)
        }
        menu.delegate = self
        statusItem.menu = menu
        return hosting
    }

    private func target(for command: StatusMenuCommand) -> AnyObject {
        if command.action == #selector(NSApplication.terminate(_:)) {
            return NSApp
        }
        return self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        installMainMenu()
        let refresh = StatusMenuCommand(title: "Làm mới", symbol: "arrow.clockwise", key: "r", action: #selector(refreshClicked), keepsMenuOpen: true)
        let usage = StatusMenuCommand(title: "Sử dụng", symbol: "chart.bar.xaxis", key: "u", action: #selector(openUsageClicked))
        let settings = StatusMenuCommand(title: "Cài đặt", symbol: "gearshape", key: ",", action: #selector(settingsClicked))
        let quit = StatusMenuCommand(title: "Thoát", symbol: "xmark.square", key: "q", action: #selector(NSApplication.terminate(_:)))
        
        // 1. Antigravity Item & Native NSMenu
        agyItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = agyItem.button {
            if let ic = loadTemplateIcon(name: "antigravity") {
                btn.image = ic
                btn.imagePosition = .imageLeading
            }
            let isUsed = state.quotaDisplayMode == "used"
            let gem5h = isUsed ? (100 - state.agyGemini5hRemaining) : state.agyGemini5hRemaining
            let gemWk = isUsed ? (100 - state.agyGeminiWeeklyRemaining) : state.agyGeminiWeeklyRemaining
            let cg5h = isUsed ? (100 - state.agyClaudeGpt5hRemaining) : state.agyClaudeGpt5hRemaining
            let cgWk = isUsed ? (100 - state.agyClaudeGptWeeklyRemaining) : state.agyClaudeGptWeeklyRemaining
            let disp5h = gem5h
            let dispWk = gemWk
            btn.title = " 5h \(disp5h)% · W \(dispWk)%"
            btn.toolTip = "Antigravity Quota (\(isUsed ? "Đã dùng" : "Còn lại")):\n• Gemini: 5h \(gem5h)% · Tuần \(gemWk)%\n• Claude/GPT: 5h \(cg5h)% · Tuần \(cgWk)%"
        }
        let addAgy = StatusMenuCommand(title: "Thêm / Đăng nhập lại tài khoản AGY…", symbol: "person.badge.plus", key: "", action: #selector(openAgyAuthClicked))
        agyHostingView = installStatusMenu(on: agyItem, commands: [addAgy, usage, refresh, settings, quit]) {
            AntigravityFullCardView(state: state)
        }
        
        // 2. Claude Item & Native NSMenu
        claudeItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = claudeItem.button {
            if let ic = loadTemplateIcon(name: "claude") {
                btn.image = ic
                btn.imagePosition = .imageLeading
            }
            let isUsed = state.quotaDisplayMode == "used"
            let c5h = isUsed ? state.claude5h : max(0, 100 - state.claude5h)
            let c7d = isUsed ? state.claude7d : max(0, 100 - state.claude7d)
            btn.title = state.claudeHas5h ? " 5h \(c5h)% · W \(c7d)%" : " W \(c7d)%"
            btn.toolTip = state.claudeHas5h ? "Claude Quota (5h: \(c5h)% · W: \(c7d)%)" : "Claude Quota (không giới hạn 5h · W: \(c7d)%)"
        }
        let addClaude = StatusMenuCommand(title: "Thêm / Cập nhật tài khoản Claude…", symbol: "person.badge.key", key: "", action: #selector(openClaudeAuthClicked))
        claudeHostingView = installStatusMenu(on: claudeItem, commands: [addClaude, usage, refresh, settings, quit]) {
            ClaudeFullCardView(state: state)
        }

        codexItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = codexItem.button {
            if let ic = loadTemplateIcon(name: "codex") {
                btn.image = ic
                btn.imagePosition = .imageLeading
            }
            let isUsed = state.quotaDisplayMode == "used"
            let x5h = isUsed ? state.codexUsed5h : state.codexRemaining5h
            let xWk = isUsed ? state.codexUsedWeekly : state.codexRemainingWeekly
            btn.title = " 5h \(x5h)% · W \(xWk)%"
            btn.toolTip = "Codex Quota (5h: \(x5h)% · W: \(xWk)%)"
        }
        codexHostingView = installStatusMenu(on: codexItem, commands: [usage, refresh, settings, quit]) {
            CodexFullCardView(state: state)
        }

        unifiedQuotaItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        unifiedQuotaItem.button?.image = NSImage(systemSymbolName: "chart.bar.fill", accessibilityDescription: "Hạn mức AI")
        unifiedQuotaItem.button?.toolTip = "Hạn mức AI Orbiter"
        _ = installStatusMenu(on: unifiedQuotaItem, commands: [usage, refresh, settings, quit]) {
            UnifiedQuotaMenu(state: state)
        }
        updateStatusItemVisibility()

        // 3. Ubuntu Server Hub Item & Native NSMenu (Dedicated MenuBar Module)
        ubuntuItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = ubuntuItem.button {
            if let img = NSImage(systemSymbolName: "cpu", accessibilityDescription: nil) {
                img.isTemplate = true
                btn.image = img
                btn.imagePosition = .imageLeading
            }
            let diskFreeInt = Int(state.sysMetrics.diskFreePercent)
            btn.title = " C \(Int(state.sysMetrics.cpuPercent))% · M \(Int(state.sysMetrics.ramPercent))% · D \(diskFreeInt)%"
        }
        let openOps = StatusMenuCommand(title: "Ops Console: Node, Log, Egress", symbol: "waveform.path.ecg.rectangle", key: "o", action: #selector(openOpsClicked))
        ubuntuHostingView = installStatusMenu(on: ubuntuItem, width: quickMenuWidth, commands: [openOps, refresh, quit]) {
            UbuntuServerQuickMenuView(state: state, ops: opsModel)
        }
        opsModel.refreshStatus()
        opsPollTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.opsModel.refreshStatus() }
        
        state.onUpdate = { [weak self] in
            guard let self = self else { return }
            if let btn = self.claudeItem.button {
                if btn.image == nil {
                    btn.image = loadTemplateIcon(name: "claude")
                    btn.imagePosition = .imageLeading
                }
                let isUsed = self.state.quotaDisplayMode == "used"
                let c5h = isUsed ? self.state.claude5h : max(0, 100 - self.state.claude5h)
                let c7d = isUsed ? self.state.claude7d : max(0, 100 - self.state.claude7d)
                btn.title = self.state.claudeHas5h ? " 5h \(c5h)% · W \(c7d)%" : " W \(c7d)%"
                btn.toolTip = self.state.claudeHas5h ? "Claude Quota (5h: \(c5h)% · W: \(c7d)%)" : "Claude Quota (không giới hạn 5h · W: \(c7d)%)"
            }
            if let agyBtn = self.agyItem.button {
                if agyBtn.image == nil {
                    agyBtn.image = loadTemplateIcon(name: "antigravity")
                    agyBtn.imagePosition = .imageLeading
                }
                let isUsed = self.state.quotaDisplayMode == "used"
                let gem5h = isUsed ? (100 - self.state.agyGemini5hRemaining) : self.state.agyGemini5hRemaining
                let gemWk = isUsed ? (100 - self.state.agyGeminiWeeklyRemaining) : self.state.agyGeminiWeeklyRemaining
                let cg5h = isUsed ? (100 - self.state.agyClaudeGpt5hRemaining) : self.state.agyClaudeGpt5hRemaining
                let cgWk = isUsed ? (100 - self.state.agyClaudeGptWeeklyRemaining) : self.state.agyClaudeGptWeeklyRemaining
                let disp5h = gem5h
                let dispWk = gemWk
                agyBtn.title = " 5h \(disp5h)% · W \(dispWk)%"
                agyBtn.toolTip = "Antigravity Quota (\(isUsed ? "Đã dùng" : "Còn lại")):\n• Gemini: 5h \(gem5h)% · Tuần \(gemWk)%\n• Claude/GPT: 5h \(cg5h)% · Tuần \(cgWk)%"
            }
            self.updateStatusItemVisibility()
            if self.state.codexHasUsableAccounts, let cBtn = self.codexItem.button {
                if cBtn.image == nil {
                    cBtn.image = loadTemplateIcon(name: "codex")
                    cBtn.imagePosition = .imageLeading
                }
                let isUsed = self.state.quotaDisplayMode == "used"
                let x5h = isUsed ? self.state.codexUsed5h : self.state.codexRemaining5h
                let xWk = isUsed ? self.state.codexUsedWeekly : self.state.codexRemainingWeekly
                cBtn.title = " 5h \(x5h)% · W \(xWk)%"
                cBtn.toolTip = "Codex Quota (\(isUsed ? "Đã dùng" : "Còn lại")): 5h \(x5h)% · Tuần \(xWk)% (\(self.state.displayAccount(self.state.codexEmail, provider: .codex)))"
            }
            if let uBtn = self.ubuntuItem.button {
                if uBtn.image == nil {
                    if let img = NSImage(systemSymbolName: "cpu", accessibilityDescription: nil) {
                        img.isTemplate = true
                        uBtn.image = img
                        uBtn.imagePosition = .imageLeading
                    }
                }
                let diskFreeInt = Int(self.state.sysMetrics.diskFreePercent)
                uBtn.title = " C \(Int(self.state.sysMetrics.cpuPercent))% · M \(Int(self.state.sysMetrics.ramPercent))% · D \(diskFreeInt)%"
                uBtn.toolTip = "Ubuntu Server Hub"
            }
            self.adjustMenuHostingHeights()
        }
        
        state.fetchData()
        updateTimer()
    }
    
    func updateStatusItemVisibility() {
        claudeItem.isVisible = !state.mergeAIMenus
        agyItem.isVisible = !state.mergeAIMenus
        codexItem.isVisible = !state.mergeAIMenus && state.codexHasUsableAccounts
        unifiedQuotaItem.isVisible = state.mergeAIMenus
    }

    @objc func openUsageClicked() {
        if usageWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 650, height: 520),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Sử dụng · Orbiter"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: UsageDashboardView(state: state))
            window.center()
            usageWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        usageWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func openOpsClicked() {
        openOpsWindow()
    }
    
    func updateTimer() {
        // 1. Quota timer
        timer?.invalidate()
        let interval = Double(state.refreshInterval)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.state.fetchData(queueIfBusy: false)
        }
        
        // 2. Continuous Telemetry Timer (for Menubar C % · M % · P real-time updates)
        telemetryTimer?.invalidate()
        let tInterval = max(0.1, min(86400.0, state.telemetryIntervalMs / 1000.0))
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: tInterval, repeats: true) { [weak self] _ in
            self?.state.fetchSystemData()
        }
    }
    
    @objc func refreshClicked() { state.fetchData(queueIfBusy: false) }

    func openProviderStatus(_ url: URL) {
        trackingStatusMenu?.cancelTracking()
        DispatchQueue.main.async { NSWorkspace.shared.open(url) }
    }

    @objc func openClaudeAuthClicked() {
        openAccountAuth(provider: .claude)
    }

    @objc func openAgyAuthClicked() {
        openAccountAuth(provider: .antigravity)
    }

    func openAccountAuth(
        provider: AccountAuthProvider,
        email: String? = nil,
        initialTab: AccountAuthTab? = nil,
        consoleKeyId: String? = nil,
        projectId: String? = nil
    ) {
        unifiedQuotaItem?.menu?.cancelTracking()
        claudeItem?.menu?.cancelTracking()
        agyItem?.menu?.cancelTracking()
        if let old = accountAuthWindow {
            old.close()
            accountAuthWindow = nil
        }
        let vm = AccountAuthViewModel(
            state: state,
            provider: provider,
            email: email,
            initialTab: initialTab,
            consoleKeyId: consoleKeyId,
            projectId: projectId
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 490, height: 380),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(rootView: AccountAuthView(vm: vm, onClose: { [weak window] in
            window?.close()
        }))
        window.contentView = hosting
        if let cid = consoleKeyId, !cid.isEmpty {
            window.title = "Cập nhật Console API Key"
        } else if let em = email, !em.isEmpty {
            window.title = "Cập nhật \(provider.displayName)"
        } else {
            window.title = "Thêm tài khoản \(provider.displayName)"
        }
        window.isReleasedWhenClosed = false
        window.center()
        self.accountAuthWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func confirmAgySwitch(to email: String) {
        let alert = NSAlert()
        alert.messageText = "Chuyển tài khoản Antigravity ưu tiên?"
        alert.informativeText = "Đặt \(state.displayAccount(email, provider: .antigravity)) làm tài khoản Antigravity (Gemini) số #1 trên node."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Đặt làm #1")
        alert.addButton(withTitle: "Hủy bỏ")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.setAgyPrimary(email: email) { msg in
            let err = NSAlert()
            err.messageText = "Không chuyển được tài khoản AGY"
            err.informativeText = self.state.maskEmails(msg, provider: .antigravity)
            err.alertStyle = .critical
            NSApp.activate(ignoringOtherApps: true)
            err.runModal()
        }
    }

    func confirmAgyToggleEnabled(email: String, enable: Bool) {
        let alert = NSAlert()
        alert.messageText = enable ? "Bật tài khoản AGY?" : "Tắt tài khoản AGY?"
        alert.informativeText = enable ? "\(state.displayAccount(email, provider: .antigravity))\n\nCho phép CLIProxy dùng lại tài khoản này." : "\(state.displayAccount(email, provider: .antigravity))\n\nTạm ngưng tài khoản này trong pool Antigravity."
        alert.alertStyle = enable ? .informational : .warning
        alert.addButton(withTitle: enable ? "Bật" : "Tắt")
        alert.addButton(withTitle: "Hủy bỏ")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.setAgyEnabled(email: email, enabled: enable) { msg in
            let err = NSAlert()
            err.messageText = enable ? "Không bật được tài khoản AGY" : "Không tắt được tài khoản AGY"
            err.informativeText = self.state.maskEmails(msg, provider: .antigravity)
            err.alertStyle = .critical
            NSApp.activate(ignoringOtherApps: true)
            err.runModal()
        }
    }

    func confirmCodexSwitch(to email: String) {
        let alert = NSAlert()
        alert.messageText = "Chuyển tài khoản Codex ưu tiên?"
        alert.informativeText = "Đặt \(state.displayAccount(email, provider: .codex)) làm tài khoản Codex số #1 trên node."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Đặt làm #1")
        alert.addButton(withTitle: "Hủy bỏ")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.setCodexPrimary(email: email) { msg in
            let err = NSAlert()
            err.messageText = "Không chuyển được tài khoản Codex"
            err.informativeText = self.state.maskEmails(msg, provider: .codex)
            err.alertStyle = .critical
            NSApp.activate(ignoringOtherApps: true)
            err.runModal()
        }
    }

    func confirmResetCooldown(email: String, provider: String, authIndex: String, summary: String) {
        let alert = NSAlert()
        alert.messageText = "Xóa cooldown trên CLIProxy?"
        let detail = summary.isEmpty ? "Đặt lại toàn bộ trạng thái cooldown của credential này." : "Cooldown hiện tại: \(summary)"
        alert.informativeText = "\(state.displayAccount(email, provider: provider == "claude" ? .claude : (provider == "codex" ? .codex : .antigravity)))\n\n\(detail)\n\nChỉ nên xóa nếu tài khoản đã nâng gói, vừa đăng nhập lại hoặc hết quota nhầm."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Xóa cooldown")
        alert.addButton(withTitle: "Hủy bỏ")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.resetRoutingCooldown(authIndex: authIndex, email: email, provider: provider) { msg in
            let err = NSAlert()
            err.messageText = "Không xóa được cooldown"
            err.informativeText = self.state.maskEmails(msg, provider: provider == "claude" ? .claude : (provider == "codex" ? .codex : .antigravity))
            err.alertStyle = .critical
            NSApp.activate(ignoringOtherApps: true)
            err.runModal()
        }
    }

    func confirmConsumeResetCredit(provider: String, email: String, credits: ResetCreditsInfo) {
        let alert = NSAlert()
        alert.messageText = "Dùng 1 Limit Reset Credit?"
        alert.informativeText = "\(state.displayAccount(email, provider: provider == "claude" ? .claude : .codex))\n\nLoại: \(credits.programDisplayName)\nCòn lại: \(credits.availableCount) credit · \(credits.expirySummary)\n\nThao tác này gửi yêu cầu reset trực tiếp tới nhà cung cấp và KHÔNG thể hoàn tác. CLIProxy cũng sẽ tự xóa cooldown cục bộ sau khi reset thành công."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Xác nhận dùng Reset")
        alert.addButton(withTitle: "Hủy bỏ")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.consumeProviderResetCredit(provider: provider, email: email, credits: credits) { msg in
            let err = NSAlert()
            err.messageText = "Không kích hoạt được Reset Credit"
            err.informativeText = self.state.maskEmails(msg, provider: provider == "claude" ? .claude : .codex)
            err.alertStyle = .critical
            NSApp.activate(ignoringOtherApps: true)
            err.runModal()
        }
    }

    func confirmCodexToggleEnabled(email: String, enable: Bool) {
        let alert = NSAlert()
        alert.messageText = enable ? "Bật tài khoản Codex?" : "Tắt tài khoản Codex?"
        alert.informativeText = enable ? "\(state.displayAccount(email, provider: .codex))\n\nCho phép CLIProxy dùng lại tài khoản này." : "\(state.displayAccount(email, provider: .codex))\n\nTạm ngưng tài khoản này trong pool Codex."
        alert.alertStyle = enable ? .informational : .warning
        alert.addButton(withTitle: enable ? "Bật" : "Tắt")
        alert.addButton(withTitle: "Hủy bỏ")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.setCodexEnabled(email: email, enabled: enable) { msg in
            let err = NSAlert()
            err.messageText = enable ? "Không bật được tài khoản Codex" : "Không tắt được tài khoản Codex"
            err.informativeText = self.state.maskEmails(msg, provider: .codex)
            err.alertStyle = .critical
            NSApp.activate(ignoringOtherApps: true)
            err.runModal()
        }
    }
    
    @objc func settingsClicked() {
        openSettingsWindow()
    }
    
    func showBackupError(_ message: String) {
        let err = NSAlert()
        err.messageText = "Không đổi được dự phòng"
        err.informativeText = message
        err.alertStyle = .critical
        NSApp.activate(ignoringOtherApps: true)
        err.runModal()
    }

    func confirmBackupToggle(enable: Bool) {
        if !enable {
            state.setBackup(enabled: false, model: nil, onError: showBackupError)
            return
        }
        let label = state.backup?.selected?.label ?? "model dự phòng"
        let alert = NSAlert()
        alert.messageText = "Bật dự phòng Aperture?"
        alert.informativeText = "Khi mọi account Claude và capi đều hết quota, request Claude sẽ tự chuyển sang \(label).\n\nLưu ý: mọi ứng dụng dùng chung proxy này (kể cả production) cũng sẽ nhận câu trả lời từ model dự phòng thay vì lỗi 429. Chất lượng có thể thấp hơn Claude."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Bật dự phòng")
        alert.addButton(withTitle: "Hủy bỏ")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.setBackup(enabled: true, model: nil, onError: showBackupError)
    }

    func confirmToggleEnabled(email: String, enable: Bool) {
        let alert = NSAlert()
        alert.messageText = enable ? "Bật lại account?" : "Tắt account?"
        alert.informativeText = enable
            ? "\(state.displayAccount(email, provider: .claude))\n\nCLIProxy sẽ dùng lại account này theo thứ tự ưu tiên."
            : "\(state.displayAccount(email, provider: .claude))\n\nCLIProxy sẽ không dùng account này cho tới khi bật lại."
        alert.alertStyle = enable ? .informational : .warning
        alert.addButton(withTitle: enable ? "Bật" : "Tắt")
        alert.addButton(withTitle: "Hủy bỏ")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.setEnabled(email: email, enabled: enable) { message in
            let err = NSAlert()
            err.messageText = enable ? "Không bật được account" : "Không tắt được account"
            err.informativeText = self.state.maskEmails(message, provider: .claude)
            err.alertStyle = .critical
            NSApp.activate(ignoringOtherApps: true)
            err.runModal()
        }
    }

    func confirmSwitch(to email: String) {
        if state.routeRows.first?.id == email { return }
        if state.routeRows.first(where: { $0.id == email })?.isDisabled == true {
            let alert = NSAlert()
            alert.messageText = "Account đang tắt"
            alert.informativeText = "\(state.displayAccount(email, provider: .claude))\n\nBật account trước rồi mới đặt làm #1."
            alert.alertStyle = .informational
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Xác nhận chuyển đổi tài khoản đang dùng"
        alert.informativeText = "Bạn có chắc chắn muốn chuyển tài khoản ưu tiên số 1 sang:\n\n\(state.displayAccount(email, provider: .claude))\n\nThao tác này sẽ thiết lập tài khoản này lên đầu chuỗi điều phối (selector drain order) của CLIProxy."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Chuyển tài khoản")
        alert.addButton(withTitle: "Hủy bỏ")
        
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            state.switchPriority(to: email)
        }
    }

    func openGatewayWindow() {
        if let win = gatewayWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        
        let hosting = NSHostingView(rootView: GatewayDetailView(state: state))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 530),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.center()
        window.title = "External Gateway & DeepSeek - Chi phí & Lệnh chạy"
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.gatewayWindow = window
    }

    func openOpsWindow() {
        if let win = opsWindow {
            opsModel.start()
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingView(rootView: OpsConsoleView(model: opsModel))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 900, height: 600)
        window.center()
        window.title = "Orbiter Ops Console"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            self?.opsModel.stop()
        }
        opsModel.start()
        self.opsWindow = window
    }

    func openSettingsWindow() {
        if let win = settingsWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        
        let hosting = NSHostingView(rootView: SettingsView(state: state, onSave: { [weak self] in
            self?.state.saveInterval()
        }))
        
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 480, height: 480)
        window.center()
        window.title = "Cài đặt Orbiter Menubar"
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.settingsWindow = window
    }
}

