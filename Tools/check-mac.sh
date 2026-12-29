#!/bin/bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
    printf '用法：bash %s [iPhone 模拟器 UUID]\n' "$0" >&2
    exit 2
fi

if [[ "$(uname -s)" != Darwin ]]; then
    printf '请在安装完整 Xcode 的 Mac 上运行本脚本。\n' >&2
    exit 2
fi

if ! xcodebuild -version || ! xcrun --find simctl >/dev/null; then
    printf '请确认 Xcode 已完成首次启动，并在 Xcode Settings 的 Locations 中选中有效的 Command Line Tools。\n' >&2
    exit 2
fi

project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
simulator_list="$(xcrun simctl list devices available)"
simulator_id="$(
    printf '%s\n' "$simulator_list" | awk -F '[()]' -v wanted="${1:-}" '
        /iPhone/ && !found {
            for (field = 2; field <= NF; field += 2) {
                id = $field
                if (length(id) == 36 && id ~ /^[[:xdigit:]-]+$/ &&
                    (wanted == "" || tolower(wanted) == tolower(id))) {
                    print id
                    found = 1
                    break
                }
            }
        }
    '
)"

if [[ -z "$simulator_id" ]]; then
    printf '找不到可用的 iPhone 模拟器。请在 Xcode 的 Platforms 安装 iOS 模拟器运行时，或检查指定的 UUID。\n' >&2
    printf '%s\n' "$simulator_list" >&2
    exit 2
fi

scratch_base="${TMPDIR:-/tmp}"
derived_data="$(mktemp -d "${scratch_base%/}/anti-jam-recorder.XXXXXXXX")"
cleanup() {
    case "$derived_data" in
        "${scratch_base%/}/anti-jam-recorder."*) rm -rf -- "$derived_data" ;;
    esac
}
trap cleanup EXIT

xcodebuild -list -project "$project_dir/AntiJamRecorder.xcodeproj"
xcodebuild test \
    -project "$project_dir/AntiJamRecorder.xcodeproj" \
    -scheme AntiJamRecorder \
    -configuration Debug \
    -destination "platform=iOS Simulator,id=$simulator_id" \
    -derivedDataPath "$derived_data" \
    -parallel-testing-enabled NO
