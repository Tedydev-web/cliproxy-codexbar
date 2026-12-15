#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Tự động chọn thư mục cài đặt phù hợp (ưu tiên /usr/local/bin nếu ghi được, nếu không dùng ~/.local/bin)
if [ -d "/usr/local/bin" ] && [ -w "/usr/local/bin" ]; then
    BIN_DIR="/usr/local/bin"
elif mkdir -p "/usr/local/bin" 2>/dev/null && [ -w "/usr/local/bin" ]; then
    BIN_DIR="/usr/local/bin"
else
    BIN_DIR="${HOME}/.local/bin"
    mkdir -p "${BIN_DIR}"
fi

BIN_TARGET="${BIN_DIR}/OrbiterMenuBar"
PLIST_TARGET="${HOME}/Library/LaunchAgents/com.tedydev.orbitermenubar.plist"

echo "=== Cài đặt OrbiterMenuBar trên macOS ==="

SECRET_FILE="${HOME}/.config/orbiter/bridge-secret"
if [ -n "${CLIPROXY_BRIDGE_SECRET:-}" ]; then
    mkdir -p "${HOME}/.config/orbiter"
    chmod 700 "${HOME}/.config/orbiter"
    (umask 077; printf '%s\n' "${CLIPROXY_BRIDGE_SECRET}" > "${SECRET_FILE}")
fi
if [ ! -s "${SECRET_FILE}" ]; then
    echo "❌ Lỗi: thiếu ${SECRET_FILE}. Chạy qua sync-all.sh hoặc tự tạo file chứa bridge secret (chmod 600)."
    exit 1
fi

# 1. Biên dịch
"${SCRIPT_DIR}/build.sh"

# 2. Dừng tiến trình cũ nếu đang chạy
echo "[1/4] Dừng tiến trình OrbiterMenuBar cũ (nếu có)..."
pkill -f OrbiterMenuBar || true
pkill -f CodexBarCustom || true
sleep 1

# 3. Cài đặt file nhị phân & Icon Resources
echo "[2/4] Cài đặt file thực thi vào ${BIN_TARGET}..."
cp "${SCRIPT_DIR}/build/OrbiterMenuBar" "${BIN_TARGET}"
chmod +x "${BIN_TARGET}"
if [ -d "${SCRIPT_DIR}/Resources" ]; then
    cp -f "${SCRIPT_DIR}/Resources/icon-claude.png" /tmp/icon-claude.png 2>/dev/null || true
    cp -f "${SCRIPT_DIR}/Resources/icon-antigravity.png" /tmp/icon-antigravity.png 2>/dev/null || true
    cp -f "${SCRIPT_DIR}/Resources/icon-codex.png" /tmp/icon-codex.png 2>/dev/null || true
fi

# 4. Cấu hình tự khởi động cùng máy qua LaunchAgent
echo "[3/4] Cấu hình LaunchAgent tự khởi động cùng macOS..."
mkdir -p "${HOME}/Library/LaunchAgents"
cat <<EOF > "${PLIST_TARGET}"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.tedydev.orbitermenubar</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_TARGET}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardErrorPath</key>
    <string>/tmp/OrbiterMenuBar.err.log</string>
    <key>StandardOutPath</key>
    <string>/tmp/OrbiterMenuBar.out.log</string>
</dict>
</plist>
EOF
launchctl unload "${PLIST_TARGET}" 2>/dev/null || true
launchctl load "${PLIST_TARGET}"

# 5. Khởi động ứng dụng
echo "[4/4] Khởi động OrbiterMenuBar..."
sleep 1
if pgrep -f OrbiterMenuBar >/dev/null; then
    echo "✅ OrbiterMenuBar đã cài đặt và đang chạy thành công trên Menu Bar!"
else
    nohup "${BIN_TARGET}" >/dev/null 2>&1 &
    sleep 1
    if pgrep -f OrbiterMenuBar >/dev/null; then
        echo "✅ OrbiterMenuBar đã cài đặt và đang chạy thành công trên Menu Bar!"
    else
        echo "⚠️ Ứng dụng đã cài đặt nhưng chưa khởi động được. Hãy chạy thử: ${BIN_TARGET}"
    fi
fi
