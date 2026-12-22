#!/bin/bash
# HomeKit-free recovery after an id change: production matching, reads, subscriptions, events and webhooks.
set -euo pipefail
cd "$(dirname "$0")/.."
evidence="${SAVED_REFERENCE_EVIDENCE_DIR:-$PWD/.build/saved-reference-recovery}"
mkdir -p "$evidence"
evidence="$(cd "$evidence" && pwd)"
python3 Tests/SavedReferenceRecovery/prepare.py "$PWD" "$evidence"
kit=Sources/homeclaw/HomeKit shared=Sources/homeclaw/Shared
xcrun swiftc -swift-version 6 -strict-concurrency=complete -parse-as-library \
  -module-cache-path "$evidence/ModuleCache" \
  "$evidence/ExtractedMethods.swift" "$evidence/HomeClawConfig.swift" \
  $shared/SavedReferences.swift $shared/SafeJSON.swift $shared/AppLogger.swift \
  $kit/SerialNumberReader.swift $kit/CharacteristicCache.swift $kit/HomeEventLogger.swift \
  $kit/WebhookEventLogger.swift $kit/WebhookCircuitBreaker.swift $kit/ReachabilityTracker.swift \
  Sources/HomeClawFreshness/*.swift \
  Tests/SavedReferenceRecovery/Stubs.swift Tests/SavedReferenceRecovery/Runner.swift \
  -o "$evidence/SavedReferenceRecoveryTests"
"$evidence/SavedReferenceRecoveryTests" | tee "$evidence/results.txt"
