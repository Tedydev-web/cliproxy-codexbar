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
    case oauth = "Đăng nhập OAuth"
    var id: String { rawValue }
}

final class LocalOAuthCatcher {
    private var serverFD: Int32 = -1
    private var stopped = false
    private let lock = NSLock()

    func start(port: UInt16, expectedPath: String, onCapture: @escaping (String) -> Void) -> Bool {
        stop()
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 4) == 0 else {
            Darwin.close(fd)
            return false
        }

        lock.lock()
        serverFD = fd
        stopped = false
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(fd: fd, port: port, expectedPath: expectedPath, onCapture: onCapture)
        }
        return true
    }

    private func acceptLoop(fd: Int32, port: UInt16, expectedPath: String, onCapture: @escaping (String) -> Void) {
        while true {
            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let client = Darwin.accept(fd, &clientAddr, &clientLen)
            if client < 0 {
                break
            }

            var buf = [UInt8](repeating: 0, count: 8192)
            let n = Darwin.recv(client, &buf, buf.count - 1, 0)
            let requestText = n > 0 ? String(bytes: buf[0..<n], encoding: .utf8) ?? "" : ""
            let firstLine = requestText.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            let target = parts.count >= 2 ? String(parts[1]) : ""

            let isCallback = target.hasPrefix(expectedPath) || target.hasPrefix("/callback") || target.hasPrefix("/oauth-callback")
            let htmlBody: String
            if isCallback && target.contains("code=") {
                htmlBody = """
                <!doctype html><html><head><meta charset="utf-8"><title>Orbiter OAuth</title></head>
                <body style="font-family:-apple-system,sans-serif;text-align:center;padding:48px;background:#111;color:#eee;">
                <h2>✅ Đã nhận mã xác thực</h2>
                <p>Orbiter đang hoàn tất đăng nhập trên node. Bạn có thể đóng tab này và quay lại Orbiter.</p>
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

            if isCallback && target.contains("code=") {
                let fullURL = "http://localhost:\(port)\(target)"
                self.stop()
                DispatchQueue.main.async {
                    onCapture(fullURL)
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
        let fd = serverFD
        serverFD = -1
        lock.unlock()
        if fd >= 0 {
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
    @Published var manualCallbackURL: String = ""

    @Published var oauthState: String = ""
    @Published var oauthURL: String = ""
    @Published var redirectPort: UInt16
    @Published var listeningLocally: Bool = false

    @Published var isBusy: Bool = false
    @Published var statusText: String = ""
    @Published var errorText: String = ""
    @Published var successText: String = ""

    private let catcher = LocalOAuthCatcher()

    init(state: QuotaState, provider: AccountAuthProvider, email: String? = nil, initialTab: AccountAuthTab? = nil) {
        self.state = state
        self.provider = provider
        let cleanEmail = (email ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.email = cleanEmail
        self.isAddNew = cleanEmail.isEmpty
        self.redirectPort = provider.defaultPort
        if provider == .antigravity {
            self.selectedTab = .oauth
        } else {
            self.selectedTab = initialTab ?? .setupToken
        }
    }

    func cleanup() {
        catcher.stop()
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

    func startOAuth() {
        guard let url = URL(string: "\(state.baseUrl)/v1/reauth-account") else { return }
        errorText = ""
        successText = ""
        isBusy = true
        statusText = "Đang tạo phiên OAuth trên node..."
        catcher.stop()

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
                self.redirectPort = UInt16(portVal)

                let okListen = self.catcher.start(port: self.redirectPort, expectedPath: cbPath) { [weak self] capturedURL in
                    self?.manualCallbackURL = capturedURL
                    self?.completeOAuth(redirectURL: capturedURL)
                }
                self.listeningLocally = okListen
                self.statusText = okListen
                    ? "Đã mở trình duyệt · đang tự lắng nghe callback tại localhost:\(self.redirectPort)..."
                    : "Đã mở trình duyệt · cổng \(self.redirectPort) đang bận, vui lòng dán URL callback bên dưới sau khi đăng nhập."
                NSWorkspace.shared.open(authURL)
            }
        }.resume()
    }

    func completeOAuth(redirectURL: String? = nil) {
        let cb = (redirectURL ?? manualCallbackURL).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oauthState.isEmpty else {
            errorText = "Chưa có phiên OAuth đang mở. Hãy bấm Mở trình duyệt trước."
            return
        }
        guard !cb.isEmpty else {
            errorText = "Vui lòng dán URL callback từ trình duyệt."
            return
        }
        guard let url = URL(string: "\(state.baseUrl)/v1/reauth-complete") else { return }

        catcher.stop()
        listeningLocally = false
        errorText = ""
        successText = ""
        isBusy = true
        statusText = "Đang gửi mã xác thực lên node và nạp credential..."

        var req = state.authedRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 30
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "state": oauthState,
            "redirect_url": cb
        ])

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
                    self.manualCallbackURL = ""
                    self.state.fetchData()
                } else if json?["pending"] as? Bool == true {
                    self.errorText = "Node vẫn đang xử lý OAuth — hãy thử bấm Hoàn tất lại sau vài giây."
                } else {
                    self.errorText = json?["error"] as? String ?? error?.localizedDescription ?? "Hoàn tất OAuth thất bại (HTTP \(code))"
                }
            }
        }.resume()
    }
}

struct AccountAuthView: View {
    @ObservedObject var vm: AccountAuthViewModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Circle()
                    .fill(vm.provider.accentColor)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.isAddNew ? "Thêm tài khoản \(vm.provider.displayName)" : "Cập nhật \(vm.provider.displayName)")
                        .font(.headline)
                    if !vm.isAddNew {
                        Text(vm.email)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            if vm.provider == .claude {
                Picker("Phương thức", selection: $vm.selectedTab) {
                    ForEach(AccountAuthTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
            }

            if vm.selectedTab == .setupToken && vm.provider == .claude {
                setupTokenSection
            } else {
                oauthSection
            }

            if !vm.statusText.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.75)
                    Text(vm.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if !vm.errorText.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color(nsColor: .systemRed))
                    Text(vm.errorText)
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
                    Text(vm.successText)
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
                Spacer()
                Button("Đóng") {
                    vm.cleanup()
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(minWidth: 470, maxWidth: 470, minHeight: 330, alignment: .topLeading)
        .onDisappear { vm.cleanup() }
    }

    private var setupTokenSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Email tài khoản Claude")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("vd: projecttoncorporation@gmail.com", text: $vm.email)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Setup-token (sk-ant-oat01-...)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Dán từ Clipboard") {
                        if let clip = NSPasteboard.general.string(forType: .string) {
                            vm.setupToken = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                SecureField("sk-ant-oat01-...", text: $vm.setupToken)
                    .textFieldStyle(.roundedBorder)
                Text("Chạy lệnh `claude setup-token` trên máy, sau đó dán token vào đây. Node sẽ kiểm tra với Anthropic trước khi lưu.")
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

    private var oauthSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(
                vm.provider == .claude
                    ? "Mở trình duyệt để đăng nhập OAuth Claude (cấp lại hoặc thêm tài khoản mới). Orbiter tự bắt callback tại localhost:\(vm.redirectPort) và đẩy thẳng lên node."
                    : "Mở trình duyệt để đăng nhập Google OAuth cho Antigravity (Gemini). Có thể đăng nhập lại tài khoản cũ hoặc thêm tài khoản Google mới vào pool."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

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
                    Text("Hoặc dán URL callback thủ công (nếu đăng nhập trên máy khác)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("http://localhost:\(vm.redirectPort)/...", text: $vm.manualCallbackURL)
                            .textFieldStyle(.roundedBorder)
                        Button("Hoàn tất") {
                            vm.completeOAuth()
                        }
                        .disabled(vm.isBusy || vm.manualCallbackURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}
