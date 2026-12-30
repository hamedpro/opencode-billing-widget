#!/bin/zsh
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$root/.build"
cd "$root"
swiftc -parse-as-library -swift-version 5 \
  Sources/OpenCodeBillingWidget/Billing.swift \
  Sources/OpenCodeBillingWidget/Config.swift \
  Sources/OpenCodeBillingWidget/OpenCodeUsage.swift \
  Tests/run.swift \
  -framework Foundation -lsqlite3 \
  -o .build/OpenCodeBillingWidgetTests
.build/OpenCodeBillingWidgetTests
