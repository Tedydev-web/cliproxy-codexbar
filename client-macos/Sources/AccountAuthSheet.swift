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
    private(set) var hasIPv4 = false
    private let lock = NSLock()

    func start(port: UInt16, expectedPath: String, expectedState: String, onCapture: @escaping (String) -> Void) -> Bool {
        stop()
        var opened: [Int32] = []
        if let fd4 = bindIPv4(port: port) {
            opened.append(fd4)
            hasIPv4 = true
        }
        if let fd6 = bindIPv6(port: port) { opened.append(fd6) }
        guard !opened.isEmpty else { return false }

        lock.lock()
        serverFDs = opened
        stopped = false
        captured = false
        lock.unlock()

        for fd in opened {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.acceptLoop(fd: fd, port: port, expectedPath: expectedPath, expectedState: expectedState, onCapture: onCapture)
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

    private func acceptLoop(fd: Int32, port: UInt16, expectedPath: String, expectedState: String, onCapture: @escaping (String) -> Void) {
        while true {
            var clientAddr = sockaddr_storage()
            var clientLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &clientLen)
                }
            }
            if client < 0 { break }

            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            _ = withUnsafePointer(to: &timeout) { setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size)) }
            var buf = [UInt8](repeating: 0, count: 8192)
            let n = Darwin.recv(client, &buf, buf.count - 1, 0)
            let requestText = n > 0 ? String(bytes: buf[0..<n], encoding: .utf8) ?? "" : ""
            let firstLine = requestText.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            let target = parts.count >= 2 ? String(parts[1]) : ""

            let callback = target.hasPrefix("/") && !target.hasPrefix("//")
                ? URLComponents(string: "http://localhost:\(port)\(target)") : nil
            let query = callback?.queryItems ?? []
            let states = query.filter { $0.name == "state" }
            let codes = query.filter { $0.name == "code" && $0.value?.isEmpty == false }
            let errors = query.filter { $0.name == "error" && $0.value?.isEmpty == false }
            let hasResult = parts.first == "GET" && callback?.path == expectedPath && states.count == 1
                && states.first?.value == expectedState && codes.count + errors.count == 1
            let htmlBody: String
            if hasResult && !codes.isEmpty {
                htmlBody = """
                <!doctype html><html><head><meta charset="utf-8"><title>Orbiter OAuth</title></head>
                <body style="font-family:-apple-system,sans-serif;text-align:center;padding:48px;background:#111;color:#eee;">
                <h2>✅ Đã nhận mã xác thực</h2>
                <p>Orbiter đang hoàn tất đăng nhập trên node. Bạn có thể đóng tab này và quay lại Orbiter.</p>
                </body></html>
                """
            } else if hasResult && !errors.isEmpty {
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
        hasIPv4 = false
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
    var isAddNew: Bool { email.isEmpty && consoleKeyId.isEmpty }
    private var quotaProvider: AIProvider { provider == .claude ? .claude : .antigravity }

    var accountChoices: [String] { state.quotaAccounts(for: quotaProvider) }
    var filteredAccounts: [String] {
        let filter = accountFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        return accountChoices.filter { filter.isEmpty || state.displayAccount($0, provider: quotaProvider).localizedCaseInsensitiveContains(filter) }
    }
    var isExistingAccount: Bool { accountChoices.contains { $0.caseInsensitiveCompare(email) == .orderedSame } }

    @Published var selectedTab: AccountAuthTab
    @Published var email: String
    @Published var setupToken: String = ""
    @Published var consoleKeyId: String
    @Published var consoleApiKey: String = ""
    @Published var projectId: String
    @Published var manualCallbackInput: String = ""
    @Published var destination = AccountLoginDestination.local
    @Published var personalProject = false
    @Published var pollingOAuth = false
    @Published var confirmingOverwrite = false
    @Published var accountFilter = ""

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
    private var oauthExpiresAt = Date.distantPast
    private var remoteBrowser: Process?
    private var remoteInput: FileHandle?
    private var closed = false

    var availableTabs: [AccountAuthTab] {
        switch provider {
        case .claude: return [.setupToken, .oauth, .consoleKey]
        case .antigravity: return [.oauth, .projectId]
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
        self.consoleKeyId = (consoleKeyId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.projectId = (projectId ?? state.agyAccounts.first { $0.email == cleanEmail }?.projectId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.redirectPort = provider.defaultPort
        if let tab = initialTab {
            self.selectedTab = tab
        } else {
            self.selectedTab = provider == .antigravity ? .oauth : .setupToken
        }
    }

    func cleanup() {
        catcher.stop()
        closeRemoteBrowser()
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    func close() {
        guard !closed else { return }
        closed = true
        if !pollingOAuth && !isBusy { cancelOAuth() } else { cleanup() }
    }

    func selectAccount(_ email: String) {
        self.email = email
        projectId = state.agyAccounts.first { $0.email == email }?.projectId ?? ""
        personalProject = false
        errorText = ""
    }

    func pasteCredential(setup: Bool) {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        do {
            let value = try AccountAuthInput.credential(text, prefix: setup ? "sk-ant-oat01-" : "sk-ant-api")
            if setup { setupToken = value } else { consoleApiKey = value }
            errorText = ""
        } catch {
            errorText = error.localizedDescription
        }
    }

    func pasteProject() {
        do {
            projectId = try AccountAuthInput.project(NSPasteboard.general.string(forType: .string) ?? "")
            personalProject = false
            errorText = ""
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func closeRemoteBrowser() {
        try? remoteInput?.close()
        remoteInput = nil
        if remoteBrowser?.isRunning == true { remoteBrowser?.terminate() }
        remoteBrowser = nil
    }

    private func startCountdown(seconds: Int) {
        countdownTimer?.invalidate()
        let end = Date().addingTimeInterval(Double(seconds))
        oauthExpiresAt = end
        remainingSeconds = max(0, seconds)
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.remainingSeconds = max(0, Int(ceil(end.timeIntervalSinceNow)))
            if self.remainingSeconds == 0 {
                self.cancelOAuth()
                self.errorText = "Phiên OAuth đã hết hạn. Hãy mở phiên mới."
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

    func copySetupTokenCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("claude setup-token", forType: .string)
        statusText = "Đã sao chép lệnh. Chạy trong Terminal trên homelab hoặc máy đã đăng nhập Claude."
    }

    func submitSetupToken() {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanEmail.contains("@") else {
            errorText = "Vui lòng nhập email tài khoản Claude."
            return
        }
        guard let cleanToken = try? AccountAuthInput.credential(setupToken, prefix: "sk-ant-oat01-") else {
            errorText = "Hãy dán đúng một setup-token Claude."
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
        guard let cleanKey = try? AccountAuthInput.credential(consoleApiKey, prefix: "sk-ant-api") else {
            errorText = "Hãy dán đúng một Anthropic Console API key."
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
                    let balNote: String
                    switch pState {
                    case "ok": balNote = " · key hợp lệ"
                    case "no_credit": balNote = " · hết credit"
                    case "rate_limited": balNote = " · đang bị giới hạn lượt gọi"
                    default: balNote = " · chưa xác minh được"
                    }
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
        guard isExistingAccount else {
            errorText = "Hãy chọn tài khoản Antigravity cần cập nhật."
            return
        }
        let cleanProj: String
        do {
            cleanProj = personalProject ? "" : try AccountAuthInput.project(projectId)
        } catch {
            errorText = "GCP Project ID không hợp lệ."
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
            "project_id": cleanProj,
            "personal": personalProject
        ])

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isBusy = false
                self.statusText = ""
                if code == 200, json?["ok"] as? Bool == true {
                    self.successText = cleanProj.isEmpty
                        ? "Đã chuyển \(cleanEmail) về cấu hình Google cá nhân."
                        : "Đã cập nhật Project ID của \(cleanEmail) thành \(cleanProj)."
                    self.state.fetchData()
                } else {
                    self.errorText = json?["error"] as? String ?? error?.localizedDescription ?? "Lỗi HTTP \(code)"
                }
            }
        }.resume()
    }

    func startOAuth() {
        guard !isBusy, !pollingOAuth else { return }
        if !oauthState.isEmpty {
            openOAuth()
            return
        }
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanEmail.isEmpty && !cleanEmail.contains("@") {
            errorText = "Email tài khoản không hợp lệ."
            return
        }
        var body = ["provider": provider.rawValue]
        if !cleanEmail.isEmpty { body["email"] = cleanEmail }
        isBusy = true
        successText = ""
        errorText = ""
        statusText = "Đang tạo phiên OAuth trên node…"
        request("/v1/reauth-account", body: body) { [weak self] code, json in
            guard let self else { return }
            self.isBusy = false
            guard code == 200, let token = json["state"] as? String,
                  let raw = json["url"] as? String, let url = URL(string: raw),
                  url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
                  let port = UInt16(exactly: json["redirectPort"] as? Int ?? Int(self.provider.defaultPort)),
                  port > 0 else {
                self.statusText = ""
                self.errorText = json["error"] as? String ?? "Không tạo được phiên OAuth."
                return
            }
            if self.closed {
                self.request("/v1/reauth-cancel", body: ["state": token]) { _, _ in }
                return
            }
            self.oauthState = token
            self.oauthURL = raw
            self.redirectPort = port
            self.startCountdown(seconds: json["expiresInSec"] as? Int ?? 600)
            let callbackPath = json["callbackPath"] as? String ?? (self.provider == .claude ? "/callback" : "/oauth-callback")
            let redirect = (json["redirectUri"] as? String).flatMap(URL.init(string:))
            let host = redirect?.host?.lowercased()
            let loopback = redirect?.scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host ?? "")
            self.listeningLocally = loopback && self.catcher.start(port: port, expectedPath: callbackPath, expectedState: token) { [weak self] captured in
                guard let self, self.oauthState == token else { return }
                self.listeningLocally = false
                self.manualCallbackInput = captured
                self.completeOAuth(rawInput: captured)
            }
            self.openOAuth()
        }
    }

    private func openOAuth() {
        guard let url = URL(string: oauthURL) else { return }
        errorText = ""
        switch destination {
        case .local:
            if NSWorkspace.shared.open(url) {
                statusText = listeningLocally
                    ? "Chờ trình duyệt trên máy này. Orbiter sẽ tự nhận callback."
                    : "Hoàn tất trong trình duyệt rồi dán mã hoặc URL trang trả về."
            } else {
                errorText = "Không mở được trình duyệt. Anh có thể sao chép liên kết."
            }
        case .copy:
            copyOAuthLink()
            statusText = "Đã sao chép liên kết. Đăng nhập trên máy kia rồi dán mã hoặc URL trả về."
        case .homelab:
            openOnHomelab(url: url, useTunnel: listeningLocally && catcher.hasIPv4)
        }
    }

    func copyOAuthLink() {
        guard !oauthURL.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(oauthURL, forType: .string)
    }

    private func openOnHomelab(url: URL, useTunnel: Bool) {
        closeRemoteBrowser()
        let process = Process()
        let output = Pipe()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = HomelabBrowser.command(url: url, callbackPort: useTunnel ? redirectPort : nil)
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        process.standardInput = input
        remoteBrowser = process
        remoteInput = input.fileHandleForWriting
        statusText = "Đang mở trình duyệt trên homelab…"
        output.fileHandleForReading.readabilityHandler = { [weak self, weak process] stream in
            let bytes = stream.availableData
            guard !bytes.isEmpty else { stream.readabilityHandler = nil; return }
            guard String(decoding: bytes, as: UTF8.self).contains("opened") else { return }
            stream.readabilityHandler = nil
            DispatchQueue.main.async {
                guard let self, let process, self.remoteBrowser === process, !self.oauthState.isEmpty else { return }
                self.statusText = useTunnel
                    ? "Đã mở trên homelab. Chờ callback tự động."
                    : "Đã mở trên homelab. Dán mã hoặc URL trả về sau khi đăng nhập."
            }
        }
        process.terminationHandler = { [weak self] finished in
            guard finished.terminationStatus != 0 else { return }
            DispatchQueue.main.async {
                guard let self, self.remoteBrowser === finished, !self.oauthState.isEmpty, !self.isBusy else { return }
                self.statusText = "Phiên OAuth vẫn còn hiệu lực."
                self.errorText = "Không mở được homelab hoặc cổng callback đang bận. Hãy thử mở thủ công bằng liên kết."
            }
        }
        do {
            try process.run()
            try remoteInput?.write(contentsOf: Data((url.absoluteString + "\n").utf8))
        } catch {
            closeRemoteBrowser()
            statusText = ""
            errorText = "Không kết nối được homelab. Anh có thể sao chép liên kết để tiếp tục."
        }
    }

    func cancelOAuth() {
        let token = oauthState
        cleanup()
        listeningLocally = false
        oauthState = ""
        oauthURL = ""
        manualCallbackInput = ""
        pollingOAuth = false
        isBusy = false
        statusText = ""
        errorText = ""
        if !token.isEmpty {
            request("/v1/reauth-cancel", body: ["state": token]) { _, _ in }
        }
    }

    func pasteOAuth() {
        guard !oauthState.isEmpty else { return }
        do {
            manualCallbackInput = try AccountAuthInput.callback(
                NSPasteboard.general.string(forType: .string) ?? "", state: oauthState)
            errorText = ""
        } catch {
            errorText = error.localizedDescription
        }
    }

    func completeOAuth(rawInput: String? = nil) {
        guard !isBusy, !pollingOAuth, !oauthState.isEmpty else { return }
        let token = oauthState
        let callback: String
        do {
            callback = try AccountAuthInput.callback(rawInput ?? manualCallbackInput, state: token)
        } catch {
            errorText = error.localizedDescription
            return
        }
        var payload = ["state": token, "redirect_url": callback]
        if provider == .antigravity {
            if personalProject {
                payload["project_id"] = ""
            } else if !projectId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let project = try? AccountAuthInput.project(projectId) else {
                    errorText = "GCP Project ID không hợp lệ."
                    return
                }
                payload["project_id"] = project
            }
        }
        isBusy = true
        errorText = ""
        statusText = "Đang xác nhận tài khoản trên node…"
        request("/v1/reauth-complete", body: payload) { code, json in
            self.handleOAuthResult(token: token, code: code, json: json)
        }
    }

    private func handleOAuthResult(token: String, code: Int, json: [String: Any]) {
        guard oauthState == token else { return }
        isBusy = false
        if json["ok"] as? Bool == true {
            cleanup()
            pollingOAuth = false
            listeningLocally = false
            oauthState = ""
            oauthURL = ""
            manualCallbackInput = ""
            errorText = ""
            statusText = ""
            let resolved = json["email"] as? String ?? email
            let added = json["newAccount"] as? Bool == true
            successText = (added ? "Đã thêm tài khoản " : "Đã cập nhật OAuth cho ") + resolved
            selectAccount(resolved)
            state.fetchData()
            return
        }
        if (json["pending"] as? Bool == true || (pollingOAuth && (code == 0 || code >= 500))),
           Date() < oauthExpiresAt {
            pollingOAuth = true
            manualCallbackInput = ""
            statusText = "Node đang hoàn tất. Orbiter sẽ tự cập nhật kết quả."
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard self.oauthState == token, self.pollingOAuth else { return }
                self.request("/v1/reauth-status", body: ["state": token]) { code, json in
                    self.handleOAuthResult(token: token, code: code, json: json)
                }
            }
            return
        }
        pollingOAuth = false
        if json["emailMismatch"] as? Bool == true || code == 404 {
            cancelOAuth()
        } else {
            statusText = "Phiên OAuth vẫn còn hiệu lực. Anh có thể sửa mã và thử lại."
        }
        errorText = json["error"] as? String ?? "Chưa nhận được kết quả xác thực. Thử lại trong cùng phiên."
    }

    private func request(_ path: String, body: [String: String], completion: @escaping (Int, [String: Any]) -> Void) {
        guard let url = URL(string: state.baseUrl + path) else { completion(0, [:]); return }
        var req = state.authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 30
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { data, response, _ in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            DispatchQueue.main.async { completion(code, json) }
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
                    Text(vm.selectedTab == .consoleKey ? "Anthropic Console API Key" : (vm.isAddNew ? "Thêm tài khoản \(vm.provider.displayName)" : "Cập nhật \(vm.provider.displayName)"))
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
                .disabled(vm.isBusy || !vm.oauthState.isEmpty)
            }

            if vm.selectedTab != .consoleKey {
                accountPicker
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
                    if vm.isBusy || vm.pollingOAuth { ProgressView().controlSize(.small) }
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
                    Button(vm.pollingOAuth ? "Đóng theo dõi" : "Huỷ phiên OAuth") {
                        if vm.pollingOAuth { vm.close(); onClose() } else { vm.cancelOAuth() }
                    }
                    .disabled(vm.isBusy)
                }
                Spacer()
                Button("Đóng") {
                    vm.close()
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(minWidth: 510, alignment: .topLeading)
        .onDisappear { vm.close() }
        .confirmationDialog("Xác nhận cập nhật thông tin", isPresented: $vm.confirmingOverwrite, titleVisibility: .visible) {
            Button(vm.selectedTab == .consoleKey ? "Thay API key" : "Thay setup-token") {
                if vm.selectedTab == .consoleKey { vm.submitConsoleApiKey() } else { vm.submitSetupToken() }
            }
            Button("Hủy", role: .cancel) {}
        } message: {
            Text(vm.selectedTab == .consoleKey
                 ? "Khe sẽ cập nhật: \(quota.maskEmails(vm.consoleKeyId, provider: provider))."
                 : "Tài khoản sẽ cập nhật: \(quota.displayAccount(vm.email, provider: provider)).")
        }
    }

    private var accountPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            if vm.accountChoices.count > 5 {
                TextField("Tìm tài khoản", text: $vm.accountFilter)
                    .textFieldStyle(.roundedBorder)
            }
            Menu {
                if vm.selectedTab != .projectId {
                    Button("Thêm tài khoản mới") { vm.selectAccount("") }
                }
                ForEach(vm.filteredAccounts, id: \.self) { email in
                    Button(quota.displayAccount(email, provider: provider)) { vm.selectAccount(email) }
                }
            } label: {
                Label(vm.email.isEmpty ? "Chọn tài khoản có sẵn" : quota.displayAccount(vm.email, provider: provider), systemImage: "person.crop.circle")
                    .lineLimit(1)
            }
            if !vm.isExistingAccount && vm.selectedTab != .projectId {
                if quota.hideAccountEmails {
                    SecureField(accountPrompt, text: $vm.email).textFieldStyle(.roundedBorder)
                } else {
                    TextField(accountPrompt, text: $vm.email).textFieldStyle(.roundedBorder)
                }
            }
        }
        .disabled(vm.isBusy || !vm.oauthState.isEmpty)
    }

    private var accountPrompt: String {
        vm.selectedTab == .oauth ? "Email dự kiến (tùy chọn khi thêm mới)" : "Email tài khoản Claude"
    }

    private var setupTokenSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Setup-token (sk-ant-oat01-...)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Dán Clipboard") {
                        vm.pasteCredential(setup: true)
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                SecureField("sk-ant-oat01-...", text: $vm.setupToken)
                    .textFieldStyle(.roundedBorder)
                Menu("Lấy setup-token") {
                    Button("Chạy trong Terminal máy này") { vm.launchClaudeSetupTokenTerminal() }
                    Button("Sao chép lệnh để chạy trên homelab hoặc máy khác") { vm.copySetupTokenCommand() }
                }
                Text("Hạn 1 năm (inference-only). Node kiểm tra trực tiếp với Anthropic trước khi lưu và tự sao lưu bản cũ.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            HStack {
                Button(action: {
                    if vm.isExistingAccount { vm.confirmingOverwrite = true } else { vm.submitSetupToken() }
                }) {
                    Text(vm.isExistingAccount ? "Kiểm tra & Thay setup-token" : "Kiểm tra & Thêm tài khoản")
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isBusy || vm.email.isEmpty || vm.setupToken.isEmpty)
                Spacer()
            }
        }
    }

    private var consoleKeySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Picker("Khe Console", selection: $vm.consoleKeyId) {
                    Text("Tạo khe mới").tag("")
                    ForEach(quota.consoleKeys) { key in
                        Text(quota.maskEmails(key.displayName, provider: provider)).tag(key.id)
                    }
                    if !vm.consoleKeyId.isEmpty && !quota.consoleKeys.contains(where: { $0.id == vm.consoleKeyId }) {
                        Text(quota.maskEmails(vm.consoleKeyId, provider: provider)).tag(vm.consoleKeyId)
                    }
                }
                .disabled(vm.isBusy)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Anthropic Console API Key (sk-ant-api03-...)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Dán Clipboard") {
                        vm.pasteCredential(setup: false)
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
                Button(action: {
                    if vm.consoleKeyId.isEmpty { vm.submitConsoleApiKey() } else { vm.confirmingOverwrite = true }
                }) {
                    Text(vm.consoleKeyId.isEmpty ? "Kiểm tra & Thêm API Key" : "Kiểm tra & Cập nhật \(vm.consoleKeyId)")
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isBusy || vm.consoleApiKey.isEmpty)
                Spacer()
            }
        }
    }

    private var projectIdSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            projectFields
            Button("Lưu cấu hình Google Cloud") { vm.submitProjectId() }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isBusy || !vm.isExistingAccount || (!vm.personalProject && vm.projectId.isEmpty))
        }
    }

    private var projectFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Dùng cấu hình Google cá nhân (tự chọn project)", isOn: $vm.personalProject)
            if !vm.personalProject {
                HStack {
                    TextField("GCP Project ID", text: $vm.projectId)
                        .textFieldStyle(.roundedBorder)
                    Button("Dán Project ID") { vm.pasteProject() }
                }
            }
        }
        .disabled(vm.isBusy || vm.pollingOAuth)
    }

    private var oauthSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(vm.provider == .claude
                 ? "Cập nhật OAuth để đọc quota và Reset Credit. Setup-token chạy Claude được quản lý ở tab riêng."
                 : "Đăng nhập tài khoản Google dùng cho Antigravity.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if vm.provider == .antigravity { projectFields }

            Picker("Đăng nhập ở", selection: $vm.destination) {
                ForEach(AccountLoginDestination.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(vm.isBusy || vm.pollingOAuth)

            HStack(spacing: 8) {
                Button {
                    vm.startOAuth()
                } label: {
                    Label(vm.destination == .copy ? "Tạo và sao chép liên kết" : "Mở trình duyệt", systemImage: vm.destination == .copy ? "link" : "safari")
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isBusy || vm.pollingOAuth)

                if !vm.oauthURL.isEmpty && vm.destination != .copy {
                    Button("Sao chép liên kết") { vm.copyOAuthLink() }
                        .disabled(vm.isBusy || vm.pollingOAuth)
                }
            }

            if !vm.oauthState.isEmpty && !vm.pollingOAuth {
                Divider()
                Text("Nếu trình duyệt dừng ở localhost hoặc hiển thị mã, dán kết quả vào đây.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    SecureField("Mã xác thực hoặc URL callback", text: $vm.manualCallbackInput)
                        .textFieldStyle(.roundedBorder)
                    Button("Dán") { vm.pasteOAuth() }
                    Button("Hoàn tất") { vm.completeOAuth() }
                        .disabled(vm.manualCallbackInput.isEmpty)
                }
                .disabled(vm.isBusy)
            }
        }
    }
}
