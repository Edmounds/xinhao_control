#!/usr/bin/env bash
# The standalone CLT 27.2 lacks SwiftUIMacros.StateMacro. Use the 26 SDK
# on that installation and locate Swift Testing in the developer frameworks.
set -euo pipefail
cd "$(dirname "$0")/../src/PandaSTMApp"
developer="${DEVELOPER_DIR:-$(xcode-select -p)}"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-cache"
args=()
if [[ "$developer" == */CommandLineTools && -d "$developer/SDKs/MacOSX26.sdk" ]]; then
    frameworks="$developer/Library/Developer/Frameworks"
    args=(--build-system native --sdk "$developer/SDKs/MacOSX26.sdk"
          -Xswiftc -plugin-path -Xswiftc "$developer/usr/lib/swift/host/plugins/testing"
          -Xswiftc "-F$frameworks" -Xlinker -rpath -Xlinker "$frameworks" -Xlinker "-F$frameworks")
fi
case "${1:-run}" in
    test) exec swift test ${args[@]+"${args[@]}"} ;;
    build|run)
        swift build ${args[@]+"${args[@]}"} --product PandaSTMApp
        if [[ "${1:-run}" == run ]]; then
            exec .build/debug/PandaSTMApp --board=self --tab=adc
        fi
        ;;
    *) echo "用法: $0 [build|test|run]" >&2; exit 2 ;;
esac
