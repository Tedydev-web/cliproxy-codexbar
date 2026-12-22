import Charts
import SwiftUI

enum AIProvider: String, CaseIterable, Identifiable {
    case claude = "Claude"
    case codex = "Codex"
    case antigravity = "Antigravity"

    var id: Self { self }
}

enum AccountPresentation {
    private static let emailPattern = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}!#$%&'*+/=?^_`{|}~.-]+@[\p{L}\p{N}](?:[\p{L}\p{N}.-]*[\p{L}\p{N}])?"#
    )

    static func label(_ account: String, in accounts: [String]) -> String {
        let sorted = Set(accounts.filter { !$0.isEmpty }.map { $0.lowercased() }).sorted()
        guard let index = sorted.firstIndex(of: account.lowercased()) else { return "Tài khoản ẩn" }
        return "Tài khoản \(index + 1)"
    }

    static func redact(_ text: String, replace: (String) -> String) -> String {
        let matches = emailPattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            result.replaceCharacters(in: match.range, with: replace(String(text[range])))
        }
        return result as String
    }
}

struct QuotaWindowReading {
    let label: String
    let used: Int
    let reset: Date
    let duration: TimeInterval
}

struct AccountQuotaReading {
    let measured: Date?
    let stale: Bool
    let error: String?
    let resetCreditText: String?
    let setupTokenText: String?
    let oauthReaderText: String?
    let setupTokenRejected: Bool
    let windows: [QuotaWindowReading]

    init(_ row: [String: Any], provider: AIProvider) {
        let timestamp = row["quota_observed_at"] as? Int ?? 0
        measured = timestamp > 0 ? Date(timeIntervalSince1970: Double(timestamp)) : nil
        stale = row["quota_stale"] as? Bool == true
        let hint = row["quota_error"] as? String ?? row["error_hint"] as? String ?? ""
        if row["is_paused"] as? Bool == true || hint.contains("401") || hint.contains("403") || hint == "Token hết hạn" {
            error = "Cần đăng nhập lại"
        } else if hint.contains("429") {
            error = "Nhà cung cấp đang giới hạn lượt đọc"
        } else if row["is_probe_error"] as? Bool == true || stale && !hint.isEmpty {
            error = "Không đọc được hạn mức"
        } else {
            error = nil
        }

        let setupStatus = row["setup_token_status"] as? String
        setupTokenRejected = setupStatus == "revoked" || setupStatus == "expired"
        switch setupStatus {
        case "revoked": setupTokenText = "Setup-token bị thu hồi"
        case "expired": setupTokenText = "Setup-token hết hạn"
        case "working": setupTokenText = "Setup-token: đã ghi nhận hoạt động"
        case "unknown": setupTokenText = "Setup-token: chưa xác nhận"
        default: setupTokenText = nil
        }
        switch row["oauth_reader_status"] as? String {
        case "working": oauthReaderText = "OAuth: đọc quota được"
        case "rejected": oauthReaderText = "OAuth: Anthropic từ chối đọc quota"
        case "rate_limited": oauthReaderText = "OAuth: đang bị giới hạn lượt đọc"
        case "missing": oauthReaderText = "OAuth: chưa có tài khoản đọc quota"
        case "unknown": oauthReaderText = "OAuth: chưa xác nhận đọc quota"
        default: oauthReaderText = nil
        }

        let credits = row["reset_credits"] as? [String: Any]
        let count = credits?["available_count"] as? Int
        if provider == .antigravity || row["is_disabled"] as? Bool == true || row["disabled"] as? Bool == true {
            resetCreditText = nil
        } else if let retryAt = row["reset_credits_retry_at"] as? Int, retryAt > 0 {
            let retry = Date(timeIntervalSince1970: Double(retryAt))
            resetCreditText = "Reset: Anthropic giới hạn lượt đọc · thử lại lúc \(retry.formatted(date: .omitted, time: .shortened))"
        } else if row["reset_credits_status"] as? String == "stale", let count {
            resetCreditText = "Reset: \(count) lượt (dữ liệu cũ)"
        } else if count == 0 {
            resetCreditText = "Reset: 0 lượt"
        } else if count == nil {
            resetCreditText = "Reset: chưa đọc được"
        } else {
            resetCreditText = nil
        }

        if row["disabled"] as? Bool == true || row["is_disabled"] as? Bool == true {
            windows = []
            return
        }
        let fiveHours: TimeInterval = 18_000
        let week: TimeInterval = 604_800
        let keys: [(String, String, String, TimeInterval)]
        if provider == .antigravity {
            keys = [
                ("Gemini 5h", "gemini_5h_used", "gemini_5h_reset_ts", fiveHours),
                ("Gemini tuần", "gemini_weekly_used", "gemini_weekly_reset_ts", week),
                ("Claude/GPT 5h", "claude_5h_used", "claude_5h_reset_ts", fiveHours),
                ("Claude/GPT tuần", "claude_weekly_used", "claude_weekly_reset_ts", week),
            ]
        } else {
            keys = [
                ("5h", "used_5h", "reset_5h_ts", fiveHours),
                ("Tuần", "used_weekly", "reset_weekly_ts", week),
            ]
        }
        windows = keys.compactMap { label, usedKey, resetKey, duration in
            guard let used = row[usedKey] as? Int, (0...100).contains(used),
                  let reset = row[resetKey] as? Int, reset > 0 else { return nil }
            return QuotaWindowReading(label: label, used: used, reset: Date(timeIntervalSince1970: Double(reset)), duration: duration)
        }
    }

    func dateText(at now: Date) -> String {
        let time = measured?.formatted(date: .omitted, time: .shortened)
        let isOld = stale || measured.map { now.timeIntervalSince($0) > 900 } == true
        if let error {
            if let time { return "\(error) · lần đo gần nhất \(time)" }
            return error
        }
        if let time { return isOld ? "Dữ liệu cũ · đo lúc \(time)" : "Đo lúc \(time)" }
        return "Chưa rõ thời điểm đo"
    }
}

struct QuotaSample: Codable, Identifiable {
    let measured: Date
    let reset: Date
    let used: Int

    var id: Date { measured }
}

struct QuotaHistoryLane: Identifiable {
    let label: String
    let duration: TimeInterval
    let samples: [QuotaSample]

    var id: String { label }

    func estimate(at now: Date) -> String? {
        guard samples.count >= 3, let first = samples.first, let last = samples.last,
              last.reset > now, last.used < 100, now.timeIntervalSince(last.measured) <= 900 else { return nil }
        let span = last.measured.timeIntervalSince(first.measured)
        let growth = last.used - first.used
        guard span >= (duration > 18_000 ? 1800 : 600), growth >= 2 else { return nil }
        let exhaustion = last.measured.addingTimeInterval(span * Double(100 - last.used) / Double(growth))
        if exhaustion >= last.reset { return "Dự kiến đủ đến lúc hồi" }
        if exhaustion <= now { return nil }
        let clock = exhaustion.formatted(date: .omitted, time: .shortened)
        return "Dự kiến chạm trần lúc \(clock)"
    }
}

struct QuotaHistory {
    private static let storageKey = "orbiter_quota_history_v1"
    private var samples: [String: [QuotaSample]] = {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return [:] }
        return (try? JSONDecoder().decode([String: [QuotaSample]].self, from: data)) ?? [:]
    }()

    private func key(_ provider: AIProvider, _ account: String, _ label: String) -> String {
        "\(provider.rawValue)/\(account.lowercased())/\(label)"
    }

    mutating func record(provider: AIProvider, accounts: [String: AccountQuotaReading], now: Date) {
        var changed = false
        for (account, reading) in accounts {
            guard !reading.stale, reading.error == nil, let measured = reading.measured,
                  measured <= now.addingTimeInterval(60) else { continue }
            for window in reading.windows {
                let cycleStart = window.reset.addingTimeInterval(-window.duration)
                guard measured >= cycleStart, measured < window.reset else { continue }
                let key = key(provider, account, window.label)
                var lane = samples[key] ?? []
                if let last = lane.last {
                    guard measured > last.measured else { continue }
                    if abs(last.reset.timeIntervalSince(window.reset)) > 60 || window.used < last.used {
                        lane.removeAll()
                    } else if measured.timeIntervalSince(last.measured) < (window.duration > 18_000 ? 600 : 120) {
                        continue
                    }
                }
                lane.append(QuotaSample(measured: measured, reset: window.reset, used: window.used))
                samples[key] = Array(lane.suffix(window.duration > 18_000 ? 512 : 160))
                changed = true
            }
        }
        guard changed else { return }
        let retentionCutoff = now.addingTimeInterval(-604_800)
        samples = samples.filter { ($0.value.last?.reset ?? .distantPast) >= retentionCutoff }
        if let data = try? JSONEncoder().encode(samples) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    func lanes(provider: AIProvider, account: String, reading: AccountQuotaReading?) -> [QuotaHistoryLane] {
        guard let reading else { return [] }
        return reading.windows.map { window in
            let key = key(provider, account, window.label)
            let points = (samples[key] ?? []).filter { abs($0.reset.timeIntervalSince(window.reset)) <= 60 }
            return QuotaHistoryLane(label: window.label, duration: window.duration, samples: points)
        }
    }
}

struct QuotaRunwayView: View {
    @ObservedObject var state: QuotaState
    let provider: AIProvider
    let account: String

    var body: some View {
        if let reading = state.reading(provider, account), !reading.stale, reading.error == nil {
            ForEach(state.quotaHistory.lanes(provider: provider, account: account, reading: reading)) { lane in
                if let estimate = lane.estimate(at: state.quotaClock) {
                    Text("\(lane.label) · \(estimate)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

struct UsageSummary: Decodable {
    struct Metrics: Decodable {
        let tokens: Int
        let requests: Int
        let failed: Int
    }

    struct Row: Decodable {
        let date: String?
        let provider: String?
        let model: String?
        let client: String?
        let key: String?
        let tokens: Int
        let requests: Int

        enum CodingKeys: String, CodingKey {
            case date = "day"
            case provider, model, client, key, tokens, requests
        }
    }

    let since: String
    let days: Int
    let totals: Metrics
    let daily: [Row]
    let models: [Row]
    let clients: [Row]

    enum CodingKeys: String, CodingKey {
        case since, days, totals
        case daily = "by_day"
        case models = "by_model"
        case clients = "by_client"
    }
}

struct UsageDashboardView: View {
    @ObservedObject var state: QuotaState
    @State private var range = 7
    @State private var section = 0
    @State private var metric = 0
    @State private var provider = AIProvider.claude
    @State private var selectedAccount = ""
    @State private var summary: UsageSummary?
    @State private var error: String?
    @State private var loading = false
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Mục", selection: $section) {
                Text("Token và request").tag(0)
                Text("Diễn biến hạn mức").tag(1)
            }
            .pickerStyle(.segmented)

            if section == 0 {
                usage
            } else {
                quota
            }
        }
        .padding(18)
        .frame(minWidth: 640, minHeight: 490, alignment: .topLeading)
        .task(id: "\(range)/\(section)/\(revision)") {
            guard section == 0 else { return }
            loading = true
            error = nil
            do {
                let result = try await state.fetchUsageSummary(days: range)
                guard !Task.isCancelled else { return }
                summary = result
                loading = false
            } catch {
                guard !Task.isCancelled else { return }
                self.error = "Không tải được thống kê từ bridge."
                loading = false
            }
        }
    }

    private var usage: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Khoảng thời gian", selection: $range) {
                    Text("7 ngày").tag(7)
                    Text("30 ngày").tag(30)
                }
                .frame(maxWidth: 190)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("Làm mới", systemImage: "arrow.clockwise") { revision += 1 }
            }

            if let error {
                Text(error).foregroundStyle(.secondary)
            }
            if let summary, summary.days == range {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(alignment: .firstTextBaseline, spacing: 16) {
                            Text("\(summary.totals.tokens.formatted()) token").font(.title3.bold())
                            Text("\(summary.totals.requests.formatted()) request")
                            Text("\(summary.totals.failed.formatted()) lỗi").foregroundStyle(.secondary)
                        }
                        Picker("Chỉ số", selection: $metric) {
                            Text("Token").tag(0)
                            Text("Request").tag(1)
                        }
                        .pickerStyle(.segmented)
                        chart(summary)
                        ranking("Theo model", rows: summary.models) { "\($0.provider ?? "—") · \($0.model ?? "—")" }
                        ranking("Theo client", rows: summary.clients) {
                            state.maskEmails([$0.client, $0.key].compactMap { $0 }.joined(separator: " · "))
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func chart(_ data: UsageSummary) -> some View {
        let dateFormatter = DateFormatter()
        if let start = usageDay(data.since, formatter: dateFormatter),
           let end = Calendar(identifier: .iso8601).date(byAdding: .day, value: data.days, to: start) {
            Chart {
                ForEach(data.daily.indices, id: \.self) { index in
                    let row = data.daily[index]
                    if let day = row.date, let date = dateFormatter.date(from: day),
                       let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: date) {
                        BarMark(x: .value("Ngày", noon), y: .value(metric == 0 ? "Token" : "Request", metric == 0 ? row.tokens : row.requests))
                            .foregroundStyle(Color.accentColor)
                    }
                }
            }
            .chartXScale(domain: start...end)
            .frame(height: 168)
            Text(data.daily.isEmpty ? "Bridge chưa có bản ghi trong khoảng này." : "Ngày không có bản ghi được để trống.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func usageDay(_ value: String, formatter: DateFormatter) -> Date? {
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: value)
    }

    private func ranking(_ title: String, rows: [UsageSummary.Row], label: @escaping (UsageSummary.Row) -> String) -> some View {
        let sorted = rows.sorted { (metric == 0 ? $0.tokens : $0.requests) > (metric == 0 ? $1.tokens : $1.requests) }
        return VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline)
            ForEach(Array(sorted.prefix(6).enumerated()), id: \.offset) { _, row in
                HStack {
                    Text(label(row)).lineLimit(1)
                    Spacer()
                    Text((metric == 0 ? row.tokens : row.requests).formatted()).monospacedDigit()
                }
                .font(.callout)
            }
        }
    }

    private var quota: some View {
        let accounts = state.quotaAccounts(for: provider)
        let account = accounts.contains(selectedAccount) ? selectedAccount : state.activeAccount(for: provider)
        let lanes = state.quotaHistory.lanes(provider: provider, account: account, reading: state.reading(provider, account))
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Nhà cung cấp", selection: $provider) {
                    ForEach(AIProvider.allCases) { Text($0.rawValue).tag($0) }
                }
                if !account.isEmpty {
                    Picker("Tài khoản", selection: Binding(get: { account }, set: { selectedAccount = $0 })) {
                        ForEach(accounts, id: \.self) { Text(state.displayAccount($0, provider: provider)).tag($0) }
                    }
                }
            }
            if lanes.isEmpty || lanes.allSatisfy({ $0.samples.isEmpty }) {
                Text("Đang chờ mẫu đo của chu kỳ hiện tại.").foregroundStyle(.secondary)
            } else {
                Text("Nét liền là số đo thực tế · nét đứt là mức dùng đều theo thời gian")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ScrollView {
                    ForEach(lanes) { lane in
                        if let last = lane.samples.last {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(lane.label).font(.headline)
                                Chart {
                                    LineMark(x: .value("Thời điểm", last.reset.addingTimeInterval(-lane.duration)),
                                             y: .value("Đã dùng (%)", 0), series: .value("Mốc", "Dùng đều"))
                                        .foregroundStyle(.secondary)
                                        .lineStyle(StrokeStyle(dash: [4, 4]))
                                    LineMark(x: .value("Thời điểm", last.reset),
                                             y: .value("Đã dùng (%)", 100), series: .value("Mốc", "Dùng đều"))
                                        .foregroundStyle(.secondary)
                                        .lineStyle(StrokeStyle(dash: [4, 4]))
                                    ForEach(lane.samples) { point in
                                        LineMark(x: .value("Thời điểm", point.measured),
                                                 y: .value("Đã dùng (%)", point.used), series: .value("Mốc", "Đã dùng"))
                                            .foregroundStyle(Color.accentColor)
                                            .symbol(by: .value("Mốc", "Đã dùng"))
                                    }
                                }
                                .chartLegend(.hidden)
                                .chartYScale(domain: 0...100)
                                .frame(height: 120)
                            }
                            .padding(.bottom, 10)
                        }
                    }
                }
            }
        }
    }
}

struct UnifiedQuotaMenu: View {
    @ObservedObject var state: QuotaState
    @State private var selected: AIProvider?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var providers: [AIProvider] {
        AIProvider.allCases.filter { $0 != .codex || state.codexHasUsableAccounts }
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 5) {
                tab("Tổng quan", provider: nil)
                ForEach(providers) { tab($0.rawValue, provider: $0) }
            }
            .padding(.horizontal, 14)
            ScrollView {
                switch selected {
                case .claude: ClaudeFullCardView(state: state)
                case .codex where state.codexHasUsableAccounts: CodexFullCardView(state: state)
                case .antigravity: AntigravityFullCardView(state: state)
                default: overview
                }
            }
            .frame(height: 440)
        }
        .padding(.top, 7)
        .frame(width: 365)
    }

    private func tab(_ title: String, provider: AIProvider?) -> some View {
        Button {
            selected = provider
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(selected == provider ? Color.accentColor.opacity(reduceTransparency ? 0.27 : 0.16) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == provider ? .isSelected : [])
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(providers) { provider in
                let email = state.activeAccount(for: provider)
                let reading = state.reading(provider, email)
                let limiting = reading?.windows.filter { $0.reset > state.quotaClock }.max { $0.used < $1.used }
                let showsUsed = state.quotaDisplayMode == "used"
                Button {
                    selected = provider
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(provider.rawValue).font(.headline)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        if !email.isEmpty {
                            Text(state.displayAccount(email, provider: provider)).font(.caption).lineLimit(1).truncationMode(.middle)
                        }
                        if let limiting, reading?.error != "Cần đăng nhập lại" {
                            let value = showsUsed ? limiting.used : 100 - limiting.used
                            HStack {
                                Text("\(limiting.label) · \(value)% \(showsUsed ? "đã dùng" : "còn lại")")
                                Spacer()
                                Text("Hồi \(limiting.reset.formatted(date: .abbreviated, time: .shortened))")
                            }
                            .font(.caption)
                            ProgressView(value: Double(value), total: 100)
                        }
                        Text(state.quotaCaption(provider, account: email))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if let reading {
                    AccountCredentialStatus(reading: reading)
                }
                ProviderIncidentRow(health: state.providerHealth, provider: provider)
                Divider()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

struct AccountCredentialStatus: View {
    let reading: AccountQuotaReading

    var body: some View {
        if let setup = reading.setupTokenText {
            Text(setup)
                .font(.caption.weight(reading.setupTokenRejected ? .semibold : .regular))
                .foregroundStyle(reading.setupTokenRejected ? Color.primary : Color.secondary)
        }
        if let oauth = reading.oauthReaderText {
            Text(oauth).font(.caption).foregroundStyle(.secondary)
        }
    }
}
