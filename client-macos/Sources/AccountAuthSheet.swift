import Cocoa
import SwiftUI
import Darwin

enum AccountAuthProvider: String {
    case claude
    case antigravity

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .antigravity: return "Antigravity (Gemini)"
        }
    }

    var defaultPort: UInt16 {
        switch self {
        case .claude: return 54545
        case .antigravity: return 51121
        }
    }

    var accentColor: Color {
        switch self {
        case .claude: return Color(red: 218 / 255, green: 119 / 255, blue: 86 / 255)
        case .antigravity: return Color(red: 0 / 255, green: 195 / 255, blue: 137 / 255)
        }
    }
}

enum AccountAuthTab: String, CaseIterable, Identifiable {
    case setupToken = "Setup-token"
    case oauth = "OAuth"
    case consoleKey = "API Key"
    case projectId = "GCP Project"
    var id: String { rawValue }
}

/// Dual-stack loopback HTTP catcher (binds both 127.0.0.1 and ::1 so macOS Safari/Chrome localhost redirects work immediately).
final class LocalOAuthCatcher {
    private var serverFDs: [Int32] = []
    private var stopped = false
    private var captured = false
    private let lock = NSLock()

    func start(port: UInt16, expectedPath: String, onCapture: @escaping (String) -> Void) -> Bool {
        stop()
        var opened: [Int32] = []
        if let fd4 = bindIPv4(port: port) { opened.append(fd4) }
        if let fd6 = bindIPv6(port: port) { opened.append(fd6) }
        guard !opened.isEmpty else { return false }

        lock.lock()
        serverFDs = opened
        stopped = false
        captured = false
        lock.unlock()

        for fd in opened {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.acceptLoop(fd: fd, port: port, expectedPath: expectedPath, onCapture: onCapture)
            }
        }
        return true
    }

    private func bindIPv4(port: UInt16) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0, Darwin.listen(fd, 4) == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private func bindIPv6(port: UInt16) -> Int32? {
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        addr.sin6_addr = in6addr_loopback
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard ok == 0, Darwin.listen(fd, 4) == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private func acceptLoop(fd: Int32, port: UInt16, expectedPath: String, onCapture: @escaping (String) -> Void) {
        while true {
            var clientAddr = sockaddr_storage()
            var clientLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &clientLen)
                }
            }
            if client < 0 { break }

            var buf = [UInt8](repeating: 0, count: 8192)
            let n = Darwin.recv(client, &buf, buf.count - 1, 0)
            let requestText = n > 0 ? String(bytes: buf[0..<n], encoding: .utf8) ?? "" : ""
            let firstLine = requestText.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            let target = parts.count >= 2 ? String(parts[1]) : ""

            let isCallback = target.hasPrefix(expectedPath) || target.hasPrefix("/callback") || target.hasPrefix("/oauth-callback")
            let hasResult = isCallback && (target.contains("code=") || target.contains("error="))
            let htmlBody: String
            if hasResult && target.contains("code=") {
                htmlBody = """
                <!doctype html><html><head><meta charset="utf-8"><title>Orbiter OAuth</title></head>
                <body style="font-family:-apple-system,sans-serif;text-align:center;padding:48px;background:#111;color:#eee;">
                <h2>✅ Đã nhận mã xác thực</h2>
                <p>Orbiter đang hoàn tất đăng nhập trên node. Bạn có thể đóng tab này và quay lại Orbiter.</p>
                </body></html>
                """
            } else if hasResult && target.contains("error=") {
                htmlBody = """
                <!doctype html><html><head><meta charset="utf-8"><title>Orbiter OAuth</title></head>
                <body style="font-family:-apple-system,sans-serif;text-align:center;padding:48px;background:#111;color:#eee;">
                <h2>Đăng nhập đã bị huỷ</h2>
                <p>Bạn có thể đóng tab này và thử lại trong Orbiter.</p>
                </body></html>
                """
            } else {
                htmlBody = "<!doctype html><html><body style='font-family:-apple-system,sans-serif;padding:32px'>Orbiter OAuth listener đang chạy.</body></html>"
            }

            let bodyBytes = Array(htmlBody.utf8)
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bodyBytes.count)\r\nConnection: close\r\n\r\n" + htmlBody
            let respBytes = Array(response.utf8)
            respBytes.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    _ = Darwin.send(client, base, respBytes.count, 0)
                }
            }
            Darwin.close(client)

            if hasResult {
                lock.lock()
                let firstCapture = !captured
                captured = true
                lock.unlock()
                if firstCapture {
                    let fullURL = "http://localhost:\(port)\(target)"
                    self.stop()
                    DispatchQueue.main.async {
                        onCapture(fullURL)
                    }
                }
                break
            }

            lock.lock()
            let done = stopped
            lock.unlock()
            if done { break }
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        let fds = serverFDs
        serverFDs = []
        lock.unlock()
        for fd in fds where fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    deinit {
        stop()
    }
}

final class AccountAuthViewModel: ObservableObject {
    let provider: AccountAuthProvider
    let state: QuotaState
    let isAddNew: Bool

    @Published var selectedTab: AccountAuthTab
    @Published var email: String
    @Published var setupToken: String = ""
    @Published var consoleKeyId: String
    @Published var consoleApiKey: String = ""
    @Published var projectId: String
    @Published var manualCallbackInput: String = ""

    @Published var oauthState: String = ""
    @Published var oauthURL: String = ""
    @Published var redirectPort: UInt16
    @Published var listeningLocally: Bool = false
    @Published var remainingSeconds: Int = 0

    @Published var isBusy: Bool = false
    @Published var statusText: String = ""
    @Published var errorText: String = ""
    @Published var successText: String = ""

    private let catcher = LocalOAuthCatcher()
    private var countdownTimer: Timer?

    var availableTabs: [AccountAuthTab] {
        switch provider {
        case .claude: return [.setupToken, .oauth, .consoleKey]
        case .antigravity: return isAddNew ? [.oauth] : [.oauth, .projectId]
        }
    }

    init(
        state: QuotaState,
        provider: AccountAuthProvider,
        email: String? = nil,
        initialTab: AccountAuthTab? = nil,
        consoleKeyId: String? = nil,
        projectId: String? = nil
    ) {
        self.state = state
        self.provider = provider
        let cleanEmail = (email ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.email = cleanEmail
        self.isAddNew = cleanEmail.isEmpty && (consoleKeyId ?? "").isEmpty
        self.consoleKeyId = (consoleKeyId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.projectId = (projectId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.redirectPort = provider.defaultPort
        if let tab = initialTab {
            self.selectedTab = tab
        } else {
            self.selectedTab = provider == .antigravity ? .oauth : .setupToken
        }
    }

    func cleanup() {
        catcher.stop()
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    private func startCountdown(seconds: Int) {
        countdownTimer?.invalidate()
        remainingSeconds = max(0, seconds)
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.remainingSeconds > 0 {
                self.remainingSeconds -= 1
            } else {
                self.cleanup()
                self.listeningLocally = false
                if !self.oauthState.isEmpty {
                    self.oauthState = ""
                    self.statusText = ""
                    self.errorText = "Phiên OAuth đã hết hạn. Vui lòng bấm Mở trình duyệt đăng nhập lại."
                }
            }
        }
    }

    var countdownLabel: String {
        let m = remainingSeconds / 60
        let s = remainingSeconds % 60
        return String(format: "%d:%02d", m, s)
    }

    func launchClaudeSetupTokenTerminal() {
        let script = """
        tell application "Terminal"
            activate
            do script "claude setup-token"
        end tell
        """
        if let appleScript = NSAppleScript(source: script) {
            var err: NSDictionary?
            appleScript.executeAndReturnError(&err)
            if err != nil {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("claude setup-token", forType: .string)
                statusText = "Đã copy lệnh `claude setup-token` vào Clipboard — hãy mở Terminal và dán chạy."
            }
        }
    }

    func submitSetupToken() {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = setupToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanEmail.contains("@") else {
            errorText = "Vui lòng nhập email tài khoản Claude."
            return
        }
        guard cleanToken.hasPrefix("sk-ant-oat01-") else {
            errorText = "Setup-token phải bắt đầu bằng sk-ant-oat01- (lấy bằng lệnh: claude setup-token)."
            return
        }
        guard let url = URL(string: "\(state.baseUrl)/v1/claude-setup-token") else { return }

        errorText = ""
        successText = ""
        isBusy = true
        statusText = "Đang kiểm tra token với Anthropic và lưu lên node..."

        var req = state.authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 25
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "email": cleanEmail,
            "token": cleanToken,
            "probe": true
        ])

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isBusy = false
                self.statusText = ""
                if code == 200, json?["ok"] as? Bool == true {
                    let probe = json?["probeStatus"] as? String ?? "ok"
                    let probeNote: String
                    if probe == "rate_limited" {
                        probeNote = " (token hợp lệ, hiện đang 429 hết quota)"
                    } else if probe == "unverified" {
                        probeNote = " (đã lưu, chưa gọi thử được Anthropic)"
                    } else {
                        probeNote = " (Anthropic xác nhận hợp lệ)"
                    }
                    let isNew = json?["newAccount"] as? Bool == true
                    self.successText = (isNew ? "Đã thêm tài khoản mới: " : "Đã cập nhật setup-token cho ") + cleanEmail + probeNote
                    self.setupToken = ""
                    self.state.fetchData()
                } else {
                    self.errorText = json?["error"] as? String ?? error?.localizedDescription ?? "Lỗi HTTP \(code)"
                }
            }
        }.resume()
    }

    func submitConsoleApiKey() {
        let cleanKey = consoleApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanKey.hasPrefix("sk-ant-api") else {
            errorText = "Anthropic Console API key phải bắt đầu bằng sk-ant-api..."
            return
        }
        guard let url = URL(string: "\(state.baseUrl)/v1/claude-api-key") else { return }

        errorText = ""
        successText = ""
        isBusy = true
        statusText = "Đang kiểm tra Console API key với Anthropic và lưu vào config.yaml..."

        var payload: [String: Any] = ["api_key": cleanKey, "probe": true]
        let cleanId = consoleKeyId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanId.isEmpty {
            payload["id"] = cleanId
        }

        var req = state.authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 25
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isBusy = false
                self.statusText = ""
                if code == 200, json?["ok"] as? Bool == true {
                    let savedId = json?["id"] as? String ?? "capi"
                    let org = json?["org"] as? String ?? ""
                    let pState = json?["probeState"] as? String ?? "ok"
                    let orgNote = org.isEmpty ? "" : " · \(org)"
                    let balNote = pState == "no_credit" ? " (lưu ý: key đang hết credit)" : " (hợp lệ)"
                    self.successText = "Đã lưu Console API key [\(savedId)\(orgNote)]\(balNote)"
                    self.consoleApiKey = ""
                    self.state.fetchData()
                } else {
                    self.errorText = json?["error"] as? String ?? error?.localizedDescription ?? "Lỗi HTTP \(code)"
                }
            }
        }.resume()
    }

    func submitProjectId() {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanProj = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEmail.isEmpty, !cleanProj.isEmpty else {
            errorText = "Vui lòng nhập đầy đủ email và GCP Project ID."
            return
        }
        guard let url = URL(string: "\(state.baseUrl)/v1/agy-set-project") else { return }
        errorText = ""
        successText = ""
        isBusy = true
        statusText = "Đang cập nhật GCP Project ID trên node..."

        var req = state.authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 15
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "email": cleanEmail,
            "project_id": cleanProj
        ])

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isBusy = false
                self.statusText = ""
                if code == 200, json?["ok"] as? Bool == true {
                    self.successText = "Đã cập nhật Project ID của \(cleanEmail) thành \(cleanProj)."
                    self.state.fetchData()
                } else {
                    self.errorText = json?["error"] as? String ?? error?.localizedDescription ?? "Lỗi HTTP \(code)"
                }
            }
        }.resume()
    }

    func startOAuth() {
        guard let url = URL(string: "\(state.baseUrl)/v1/reauth-account") else { return }
        errorText = ""
        successText = ""
        isBusy = true
        statusText = "Đang tạo phiên OAuth trên node..."
        cleanup()

        var body: [String: Any] = ["provider": provider.rawValue]
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanEmail.isEmpty {
            body["email"] = cleanEmail
        }

        var req = state.authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 20
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isBusy = false
                guard code == 200,
                      json?["ok"] as? Bool == true,
                      let st = json?["state"] as? String,
                      let authStr = json?["url"] as? String,
                      let authURL = URL(string: authStr) else {
                    self.statusText = ""
                    self.errorText = json?["error"] as? String ?? error?.localizedDescription ?? "Không tạo được phiên OAuth (HTTP \(code))"
                    return
                }

                self.oauthState = st
                self.oauthURL = authStr
                let portVal = json?["redirectPort"] as? Int ?? Int(self.provider.defaultPort)
                let cbPath = json?["callbackPath"] as? String ?? (self.provider == .claude ? "/callback" : "/oauth-callback")
                let ttl = json?["expiresInSec"] as? Int ?? 600
                self.redirectPort = UInt16(portVal)
                self.startCountdown(seconds: ttl)

                let okListen = self.catcher.start(port: self.redirectPort, expectedPath: cbPath) { [weak self] capturedURL in
                    self?.manualCallbackInput = capturedURL
                    self?.completeOAuth(rawInput: capturedURL)
                }
                self.listeningLocally = okListen
                self.statusText = okListen
                    ? "Đã mở trình duyệt · tự lắng nghe localhost:\(self.redirectPort) (IPv4 + IPv6). Hoặc dán mã code bên dưới."
                    : "Đã mở trình duyệt · cổng \(self.redirectPort) đang bận — hãy dán mã code hoặc URL callback bên dưới."
                NSWorkspace.shared.open(authURL)
            }
        }.resume()
    }

    func cancelOAuth() {
        let st = oauthState
        cleanup()
        listeningLocally = false
        oauthState = ""
        oauthURL = ""
        manualCallbackInput = ""
        statusText = ""
        errorText = ""
        guard !st.isEmpty, let url = URL(string: "\(state.baseUrl)/v1/reauth-cancel") else { return }
        var req = state.authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["state": st])
        URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
    }

    func pasteAndCompleteOAuth() {
        if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !clip.isEmpty {
            manualCallbackInput = clip
            completeOAuth(rawInput: clip)
        } else {
            errorText = "Clipboard đang trống."
        }
    }

    func completeOAuth(rawInput: String? = nil) {
        let cb = (rawInput ?? manualCallbackInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oauthState.isEmpty else {
            errorText = "Chưa có phiên OAuth đang mở. Hãy bấm Mở trình duyệt trước."
            return
        }
        guard !cb.isEmpty else {
            errorText = "Vui lòng dán mã code (vd: 4/0A... hoặc code#state) hoặc URL callback đầy đủ."
            return
        }
        guard let url = URL(string: "\(state.baseUrl)/v1/reauth-complete") else { return }

        cleanup()
        listeningLocally = false
        errorText = ""
        successText = ""
        isBusy = true
        statusText = "Đang gửi mã xác thực lên node và nạp credential..."

        var payload: [String: Any] = ["state": oauthState, "redirect_url": cb]
        let cleanProj = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider == .antigravity && !cleanProj.isEmpty {
            payload["project_id"] = cleanProj
        }

        var req = state.authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 30
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isBusy = false
                self.statusText = ""
                if code == 200, json?["ok"] as? Bool == true {
                    let resolvedEmail = json?["email"] as? String ?? self.email
                    let isNew = json?["newAccount"] as? Bool == true
                    let mismatch = json?["emailMismatch"] as? Bool == true
                    var msg = (isNew ? "Đã thêm tài khoản mới: " : "Đã cập nhật OAuth cho ") + resolvedEmail
                    if mismatch {
                        msg += " (khác email ban đầu)"
                    }
                    self.successText = msg
                    self.oauthState = ""
                    self.oauthURL = ""
                    self.manualCallbackInput = ""
                    self.state.fetchData()
                } else if json?["pending"] as? Bool == true {
                    self.errorText = "Node vẫn đang xử lý OAuth — hãy bấm Hoàn tất lại sau vài giây."
                } else {
                    self.errorText = json?["error"] as? String ?? error?.localizedDescription ?? "Hoàn tất OAuth thất bại (HTTP \(code))"
                }
            }
        }.resume()
    }
}

struct AccountAuthView: View {
    @ObservedObject var vm: AccountAuthViewModel
    @ObservedObject private var quota: QuotaState
    let onClose: () -> Void

    init(vm: AccountAuthViewModel, onClose: @escaping () -> Void) {
        self.vm = vm
        self.quota = vm.state
        self.onClose = onClose
    }

    private var provider: AIProvider { vm.provider == .claude ? .claude : .antigravity }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Circle()
                    .fill(vm.provider.accentColor)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.isAddNew ? "Thêm tài khoản \(vm.provider.displayName)" : "Cập nhật \(vm.provider.displayName)")
                        .font(.headline)
                    if !vm.email.isEmpty && !vm.isAddNew {
                        Text(quota.displayAccount(vm.email, provider: provider))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if !vm.consoleKeyId.isEmpty {
                        Text("Console key: \(quota.maskEmails(vm.consoleKeyId, provider: provider))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !vm.oauthState.isEmpty && vm.remainingSeconds > 0 {
                    Text("Còn \(vm.countdownLabel)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                }
            }

            if vm.availableTabs.count > 1 {
                Picker("Phương thức", selection: $vm.selectedTab) {
                    ForEach(vm.availableTabs) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
            }

            switch vm.selectedTab {
            case .setupToken:
                setupTokenSection
            case .consoleKey:
                consoleKeySection
            case .projectId:
                projectIdSection
            case .oauth:
                oauthSection
            }

            if !vm.statusText.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.75)
                    Text(quota.maskEmails(vm.statusText, provider: provider))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !vm.errorText.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color(nsColor: .systemRed))
                    Text(quota.maskEmails(vm.errorText, provider: provider))
                        .font(.footnote)
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .systemRed).opacity(0.10)))
            }

            if !vm.successText.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color(nsColor: .systemGreen))
                    Text(quota.maskEmails(vm.successText, provider: provider))
                        .font(.footnote)
                        .foregroundStyle(Color(nsColor: .systemGreen))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .systemGreen).opacity(0.10)))
            }

            Spacer(minLength: 4)

            HStack {
                if !vm.oauthState.isEmpty {
                    Button("Huỷ phiên OAuth") {
                        vm.cancelOAuth()
                    }
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Đóng") {
                    vm.cleanup()
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(minWidth: 490, maxWidth: 490, minHeight: 365, alignment: .topLeading)
        .onDisappear { vm.cleanup() }
    }

    private var setupTokenSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Email tài khoản Claude")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if quota.hideAccountEmails {
                    SecureField("Email", text: $vm.email).textFieldStyle(.roundedBorder)
                } else {
                    TextField("Email", text: $vm.email).textFieldStyle(.roundedBorder)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Setup-token (sk-ant-oat01-...)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Chạy claude setup-token") {
                        vm.launchClaudeSetupTokenTerminal()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    Text("·").foregroundStyle(.tertiary)
                    Button("Dán Clipboard") {
                        if let clip = NSPasteboard.general.string(forType: .string) {
                            vm.setupToken = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                SecureField("sk-ant-oat01-...", text: $vm.setupToken)
                    .textFieldStyle(.roundedBorder)
                Text("Hạn 1 năm (inference-only). Node kiểm tra trực tiếp với Anthropic trước khi lưu và tự sao lưu bản cũ.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            HStack {
                Button(action: { vm.submitSetupToken() }) {
                    Text(vm.isAddNew ? "Kiểm tra & Thêm tài khoản" : "Kiểm tra & Cập nhật token")
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isBusy)
                Spacer()
            }
        }
    }

    private var consoleKeySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Mã khe Console (để trống để tự tạo capi mới, hoặc nhập vd: capi1 để ghi đè)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("vd: capi1 (hoặc để trống)", text: $vm.consoleKeyId)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Anthropic Console API Key (sk-ant-api03-...)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Dán Clipboard") {
                        if let clip = NSPasteboard.general.string(forType: .string) {
                            vm.consoleApiKey = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                SecureField("sk-ant-api03-...", text: $vm.consoleApiKey)
                    .textFieldStyle(.roundedBorder)
                Text("Dùng làm đường dự phòng pay-as-you-go trong config.yaml. Node kiểm tra key & tổ chức trước khi lưu.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            HStack {
                Button(action: { vm.submitConsoleApiKey() }) {
                    Text(vm.consoleKeyId.isEmpty ? "Kiểm tra & Thêm API Key" : "Kiểm tra & Cập nhật \(vm.consoleKeyId)")
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isBusy)
                Spacer()
            }
        }
    }

    private var projectIdSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Dùng khi tài khoản Google Workspace / Enterprise yêu cầu GCP Project ID riêng cho Cloud Code.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("GCP Project ID")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("vd: aicode-consumers", text: $vm.projectId)
                    .textFieldStyle(.roundedBorder)
            }
            HStack {
                Button("Lưu Project ID") {
                    vm.submitProjectId()
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isBusy || vm.projectId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
            }
        }
    }

    private var oauthSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(
                vm.provider == .claude
                    ? "Đăng nhập OAuth Claude (Pro/Max/Ultra). Tự bắt callback tại localhost:\(vm.redirectPort) hoặc dán trực tiếp mã code / code#state / URL callback."
                    : "Đăng nhập Google OAuth cho Antigravity (Gemini). Tự bắt callback tại localhost:\(vm.redirectPort), hoặc dán trực tiếp mã code (4/0A…) hay URL trang trả về."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if vm.provider == .antigravity {
                VStack(alignment: .leading, spacing: 3) {
                    Text("GCP Project ID (tuỳ chọn — dành cho Gemini Enterprise / Workspace)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Để trống cho tài khoản Google cá nhân / Pro / Ultra", text: $vm.projectId)
                        .textFieldStyle(.roundedBorder)
                }
            }

            HStack(spacing: 8) {
                Button(action: { vm.startOAuth() }) {
                    Label(vm.oauthState.isEmpty ? "Mở trình duyệt đăng nhập" : "Mở lại link đăng nhập", systemImage: "safari")
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isBusy)

                if !vm.oauthURL.isEmpty {
                    Button("Copy link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(vm.oauthURL, forType: .string)
                    }
                }
            }

            if !vm.oauthState.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(vm.provider == .antigravity
                             ? "Dán mã xác thực (4/0A…) hoặc URL callback đầy đủ"
                             : "Dán mã code / code#state hoặc URL callback đầy đủ")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Dán & Hoàn tất") {
                            vm.pasteAndCompleteOAuth()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        .disabled(vm.isBusy)
                    }
                    HStack(spacing: 6) {
                        TextField(
                            vm.provider == .antigravity
                                ? "4/0A... hoặc http://localhost:\(vm.redirectPort)/oauth-callback?..."
                                : "code#state hoặc http://localhost:\(vm.redirectPort)/callback?...",
                            text: $vm.manualCallbackInput
                        )
                        .textFieldStyle(.roundedBorder)
                        Button("Hoàn tất") {
                            vm.completeOAuth()
                        }
                        .disabled(vm.isBusy || vm.manualCallbackInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}
