import Foundation

enum AccountAuthInput {
    enum InputError: LocalizedError {
        case missing, ambiguous, wrongSession
        var errorDescription: String? {
            switch self {
            case .missing: "Không tìm thấy dữ liệu đúng định dạng."
            case .ambiguous: "Có nhiều giá trị trong nội dung dán. Hãy chọn và dán riêng một giá trị."
            case .wrongSession: "Mã xác thực thuộc phiên đăng nhập khác."
            }
        }
    }

    static func credential(_ raw: String, prefix: String) throws -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.utf8.count <= 65_536 else { throw InputError.missing }
        let prefix = NSRegularExpression.escapedPattern(for: prefix)
        let expression = try NSRegularExpression(pattern: "(?<![A-Za-z0-9_-])\(prefix)[A-Za-z0-9_-]+")
        let values = Set(expression.matches(in: clean, range: NSRange(clean.startIndex..., in: clean)).compactMap {
            Range($0.range, in: clean).map { String(clean[$0]) }
        })
        guard values.count <= 1 else { throw InputError.ambiguous }
        guard let token = values.first else { throw InputError.missing }
        return token
    }

    static func project(_ raw: String) throws -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("projects/") { value.removeFirst("projects/".count) }
        guard value.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,126}[a-z0-9])?$"#, options: .regularExpression) != nil else {
            throw InputError.missing
        }
        return value
    }

    static func callback(_ raw: String, state: String) throws -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.utf8.count <= 32_768 else { throw InputError.missing }
        if let json = try? JSONSerialization.jsonObject(with: Data(clean.utf8)) as? [String: Any] {
            if let url = json["redirect_url"] as? String ?? json["callback_url"] as? String {
                return try callbackLine(url, state: state)
            }
            if let code = json["code"] as? String {
                if let suppliedState = json["state"] as? String, suppliedState != state { throw InputError.wrongSession }
                return try callbackLine(code, state: state)
            }
        }
        if !clean.contains(where: \.isNewline),
           !clean.contains(where: \.isWhitespace) {
            return try callbackLine(clean.trimmingCharacters(in: CharacterSet(charactersIn: "`'\"<>")), state: state)
        }
        let expression = try NSRegularExpression(pattern: #"https?://[^\s<>"'`]+|(?:\?|\b)code=[^\s<>"'`]+|[A-Za-z0-9._/~:%+\-]{8,}#[A-Za-z0-9._~%+\-]+"#)
        let candidates = Set(expression.matches(in: clean, range: NSRange(clean.startIndex..., in: clean)).compactMap {
            Range($0.range, in: clean).map { String(clean[$0]) }
        }.filter { value in
            !value.hasPrefix("http") || URLComponents(string: value)?.queryItems?.contains { ["code", "error"].contains($0.name) } == true
        })
        guard candidates.count <= 1 else { throw InputError.ambiguous }
        guard let candidate = candidates.first else { throw InputError.missing }
        return try callbackLine(candidate, state: state)
    }

    private static func callbackLine(_ raw: String, state: String) throws -> String {
        var components = URLComponents(string: raw)
        if raw.hasPrefix("code=") || raw.hasPrefix("?code=") || raw.hasPrefix("error=") {
            components = URLComponents(string: "http://localhost/?" + String(raw.drop(while: { $0 == "?" })))
        }
        let query = components?.queryItems ?? []
        if query.contains(where: { ["code", "error"].contains($0.name) }) {
            let states = query.filter { $0.name == "state" }
            guard states.count <= 1 else { throw InputError.ambiguous }
            if let supplied = states.first?.value, supplied != state { throw InputError.wrongSession }
            return raw
        }
        let parts = raw.split(separator: "#", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              parts[0].range(of: #"^[A-Za-z0-9._/~:%+\-]{8,2048}$"#, options: .regularExpression) != nil else {
            throw InputError.missing
        }
        if parts.count == 2, parts[1] != state { throw InputError.wrongSession }
        return raw
    }
}

enum AccountLoginDestination: String, CaseIterable, Identifiable {
    case local = "Máy này"
    case homelab = "Homelab"
    case copy = "Máy khác"
    var id: Self { self }
}

enum HomelabBrowser {
    private static func quote(_ input: String) -> String {
        "'" + input.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func command(url: URL, callbackPort: UInt16?) -> [String] {
        var args = ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=7", "-o", "ExitOnForwardFailure=yes"]
        if let port = callbackPort {
            args += ["-R", "127.0.0.1:\(port):127.0.0.1:\(port)"]
        }
        let script = """
        set -eu
        IFS= read -r url
        runtime="/run/user/$(id -u)"
        [ -S "$runtime/bus" ] || exit 2
        export XDG_RUNTIME_DIR="$runtime" DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus"
        desktop=$(systemctl --user show-environment)
        DISPLAY=$(printf '%s\\n' "$desktop" | sed -n 's/^DISPLAY=//p' | head -1)
        WAYLAND_DISPLAY=$(printf '%s\\n' "$desktop" | sed -n 's/^WAYLAND_DISPLAY=//p' | head -1)
        XAUTHORITY=$(printf '%s\\n' "$desktop" | sed -n 's/^XAUTHORITY=//p' | head -1)
        XDG_CURRENT_DESKTOP=$(printf '%s\\n' "$desktop" | sed -n 's/^XDG_CURRENT_DESKTOP=//p' | head -1)
        [ -n "$DISPLAY" ] || [ -n "$WAYLAND_DISPLAY" ] || exit 2
        export DISPLAY WAYLAND_DISPLAY XDG_CURRENT_DESKTOP
        [ -z "$XAUTHORITY" ] || export XAUTHORITY
        xdg-open "$url" >/dev/null 2>&1
        printf 'opened\\n'
        \(callbackPort == nil ? "" : "cat >/dev/null")
        """
        return args + ["homelab", "sh -c " + quote(script)]
    }
}
