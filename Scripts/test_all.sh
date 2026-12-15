#!/bin/zsh
# Runs the entire TokenBar verification suite:
#   1. Remote collector bundle drift check
#   2. Native Swift Testing suite (`swift test`)
#   3. Release CLI build + all Python/Swift cross-language parity tests
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

echo "==> 1. Checking remote_collect.py bundle"
python3 "$ROOT/Scripts/bundle_remote.py" --check

echo "==> 2. Running Swift Testing suite"
SWIFT_BIN="$(xcrun --find swift)"
TESTING_PLUGINS="$(cd "$(dirname "$SWIFT_BIN")/.." && pwd)/lib/swift/host/plugins/testing"
if [[ -d "$TESTING_PLUGINS" ]]; then
    swift test -Xswiftc -plugin-path -Xswiftc "$TESTING_PLUGINS"
else
    swift test
fi

echo "==> 3. Building release TokenBarCLI for cross-language parity tests"
SDK_VER="$(xcrun --show-sdk-version)"
swift build -c release --product tokenbar-cli \
    -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$SDK_VER"
export TOKENBAR_BINARY="$(swift build -c release --show-bin-path)/tokenbar-cli"

echo "==> 4. Running Python & Swift/Python parity suites"
python3 "$ROOT/Scripts/test_codex_collection.py"
python3 "$ROOT/Scripts/test_additional_collection.py"
python3 "$ROOT/Scripts/test_pricing.py"
python3 "$ROOT/Scripts/test_session_collection.py"

echo "==> ALL TESTS PASSED"
