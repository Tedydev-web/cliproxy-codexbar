#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC=("${SCRIPT_DIR}/Sources/main.swift" "${SCRIPT_DIR}/Sources/OrbiterMenuBar.swift" "${SCRIPT_DIR}/Sources/QuotaInsights.swift" "${SCRIPT_DIR}/Sources/ProviderStatus.swift" "${SCRIPT_DIR}/Sources/MenuRefreshShortcut.swift" "${SCRIPT_DIR}/Sources/AccountAuthSheet.swift" "${SCRIPT_DIR}/Sources/AccountAuthInput.swift" "${SCRIPT_DIR}/Sources/OpsConsole.swift" "${SCRIPT_DIR}/Sources/OpsQuickMenu.swift" "${SCRIPT_DIR}/Sources/OpsEvents.swift")
OUTPUT="${SCRIPT_DIR}/build/OrbiterMenuBar"

echo "=== Biên dịch OrbiterMenuBar cho macOS ==="

mkdir -p "${SCRIPT_DIR}/build"

if ! command -v swiftc >/dev/null 2>&1; then
    echo "❌ Lỗi: swiftc chưa được cài đặt. Hãy cài đặt Xcode Command Line Tools qua lệnh: xcode-select --install"
    exit 1
fi

echo "[1/2] Đang biên dịch với tối ưu hóa (-O)..."
SDK_PATH=""
DEFAULT_SDK="$(xcrun --show-sdk-path 2>/dev/null || true)"
SWIFTUI_CORE_REL="System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules/SwiftUICore.swiftmodule"
if [ -n "${DEFAULT_SDK}" ] && grep -q "StateMacro" "${DEFAULT_SDK}/${SWIFTUI_CORE_REL}/"*.swiftinterface 2>/dev/null; then
    DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
    if [ -z "${DEV_DIR}" ] || [ -z "$(find "${DEV_DIR}" -iname "*SwiftUIMacros*" -print -quit 2>/dev/null)" ]; then
        for candidate in /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk /Library/Developer/CommandLineTools/SDKs/MacOSX15*.sdk; do
            if [ -d "${candidate}" ] && ! grep -q "StateMacro" "${candidate}/${SWIFTUI_CORE_REL}/"*.swiftinterface 2>/dev/null; then
                SDK_PATH="${candidate}"
                echo "   CLT thiếu plugin SwiftUIMacros cho $(basename "${DEFAULT_SDK}") -> chuyển sang $(basename "${candidate}")"
                break
            fi
        done
    fi
fi

if [ -n "${SDK_PATH}" ]; then
    swiftc -O -sdk "${SDK_PATH}" -framework Cocoa -framework SwiftUI "${SRC[@]}" -o "${OUTPUT}"
else
    swiftc -O -framework Cocoa -framework SwiftUI "${SRC[@]}" -o "${OUTPUT}"
fi

echo "[2/2] Hoàn tất! File thực thi đã được tạo tại: ${OUTPUT}"
ls -lh "${OUTPUT}"
