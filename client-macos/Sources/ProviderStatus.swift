import AppKit
import SwiftUI

struct ProviderIncident: Equatable {
    let title: String
    let link: URL
}

enum PublicProviderStatus {
    private static let geminiProductID = "npdyhgECDJ6tB66MxXyo"

    private struct StatusPage: Decodable {
        struct Incident: Decodable {
            let name: String
            let status: String
            let shortlink: URL?
            let components: [Component]?
        }

        struct Component: Decodable {
            let name: String
            let status: String?
        }

        let components: [Component]
        let incidents: [Incident]?
    }

    private struct WorkspaceIncident: Decodable {
        struct Product: Decodable { let id: String }

        let affectedProducts: [Product]?
        let end: Date?
        let uri: String?
        let statusImpact: String?
    }

    static func endpoint(for provider: AIProvider) -> URL {
        switch provider {
        case .codex: URL(string: "https://status.openai.com/api/v2/summary.json")!
        case .claude: URL(string: "https://status.claude.com/api/v2/summary.json")!
        case .antigravity: URL(string: "https://www.google.com/appsstatus/dashboard/incidents.json")!
        }
    }

    static func incident(in data: Data, provider: AIProvider, now: Date = Date()) throws -> ProviderIncident? {
        let decoder = JSONDecoder()
        if provider == .antigravity {
            decoder.dateDecodingStrategy = .iso8601
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let reports = try decoder.decode([WorkspaceIncident].self, from: data)
            let impacts = ["SERVICE_OUTAGE", "SERVICE_DISRUPTION", "SERVICE_INFORMATION"]
            let relevant = reports.filter { report in
                report.affectedProducts?.contains { $0.id == geminiProductID } == true &&
                    report.end.map { $0 > now } != false
            }
            guard let report = impacts.lazy.compactMap({ impact in relevant.first { $0.statusImpact == impact } }).first else { return nil }
            let dashboard = URL(string: "https://www.google.com/appsstatus/dashboard/")!
            let link = report.uri.flatMap { raw -> URL? in
                guard raw.range(of: #"^incidents/[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { return nil }
                return URL(string: raw, relativeTo: dashboard)?.absoluteURL
            }
            return ProviderIncident(title: "Google Workspace báo sự cố Gemini", link: link ?? dashboard)
        }

        let page = try decoder.decode(StatusPage.self, from: data)
        let prefix = provider == .codex ? "codex" : "claude code"
        let dashboard = URL(string: "https://\(endpoint(for: provider).host!)/")!
        if let active = page.incidents?.first(where: { event in
            ["investigating", "identified", "monitoring"].contains(event.status) &&
                (event.components?.contains { $0.name.lowercased().hasPrefix(prefix) } == true ||
                    event.name.lowercased().contains(prefix))
        }) {
            let link = active.shortlink.flatMap { url in
                url.scheme == "https" && url.host == dashboard.host && url.path.hasPrefix("/incidents/") ? url : nil
            }
            return ProviderIncident(title: active.name, link: link ?? dashboard)
        }
        let unhealthy = ["degraded_performance", "partial_outage", "major_outage"]
        guard page.components.contains(where: { $0.name.lowercased().hasPrefix(prefix) && unhealthy.contains($0.status ?? "") }) else { return nil }
        return ProviderIncident(title: "\(provider == .claude ? "Claude Code" : "Codex") đang gặp sự cố", link: dashboard)
    }
}

final class ProviderHealthStore: ObservableObject {
    @Published private var incidents: [AIProvider: ProviderIncident] = [:]
    private var lastCheck = Date.distantPast
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        return URLSession(configuration: configuration)
    }()

    func incident(for provider: AIProvider) -> ProviderIncident? {
        incidents[provider]
    }

    func refreshIfDue(at now: Date = Date()) {
        guard now.timeIntervalSince(lastCheck) >= 300 else { return }
        lastCheck = now
        for provider in AIProvider.allCases {
            session.dataTask(with: PublicProviderStatus.endpoint(for: provider)) { [weak self] data, response, _ in
                let incident: ProviderIncident?
                if (response as? HTTPURLResponse)?.statusCode == 200, let data {
                    incident = try? PublicProviderStatus.incident(in: data, provider: provider)
                } else {
                    incident = nil
                }
                DispatchQueue.main.async { [weak self] in
                    self?.incidents[provider] = incident
                }
            }.resume()
        }
    }
}

struct ProviderIncidentRow: View {
    @ObservedObject var health: ProviderHealthStore
    let provider: AIProvider

    var body: some View {
        if let incident = health.incident(for: provider) {
            Button {
                AppDelegate.shared?.openProviderStatus(incident.link)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(Color(nsColor: .systemOrange))
                    Text(incident.title)
                        .lineLimit(2)
                    Image(systemName: "arrow.up.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Mở trang trạng thái chính thức")
        }
    }
}
