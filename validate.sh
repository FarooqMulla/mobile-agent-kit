#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "========================================================="
echo " Validating mobile-agent-kit (iOS Swift + Android Kotlin)"
echo "========================================================="

echo ""
echo "[1/2] Running iOS (Swift Package) build & tests..."
(cd "$ROOT_DIR/ios" && xcrun swift test)

echo ""
echo "[2/2] Running Android (Kotlin/Gradle) build & tests..."
(cd "$ROOT_DIR/android" && ./gradlew test --console=plain)

echo ""
echo "✅ Validation succeeded for both iOS and Android in mobile-agent-kit!"
