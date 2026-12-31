"""Compile the exact production recovery methods of HomeKitManager against in-memory doubles.

No HomeKit framework is imported. The configuration, matching, reading, event and webhook code
are the production files. Only the settings folder is replaced by a temporary one.
"""
from pathlib import Path
import sys

root, out = map(Path, sys.argv[1:])
out.mkdir(parents=True, exist_ok=True)
source = (root / 'Sources/homeclaw/HomeKit/HomeKitManager.swift').read_text()


def extract(signature):
    assert source.count(signature) == 1, signature
    start = source.index(signature); pos = source.index('{', start) + 1; depth = 1
    while depth:
        depth += (source[pos] == '{') - (source[pos] == '}'); pos += 1
    return source[start:pos]


state = [line for line in source.splitlines() if line.startswith('    private') and any(name in line for name in (
    'let cache = CharacteristicCache', 'var isWarmingCache', 'let serialNumberReader', 'var recoveredAccessoryIDs', 'var readAccessoryIDs',
    'var isWarmingRecovered', 'var unreadCharacteristicIDs', 'var missingFirstValues', 'let reachability', 'let readTimeout', 'let recoveryReadTimeout'))]
assert len(state) == 11, state
metadata = source[source.index('    private static let recoveryMetadataNames:'):].split('    ]', 1)[0] + '    ]'
methods = [extract(signature) for signature in (
    'func refreshSavedReferences()', 'private func updateSavedReferences()', 'private func warmRecoveredAccessories()',
    'private func nextRecoveredAccessory()', 'private var exposedDeviceHash: String', 'private func isFirstValue(',
    'func warmCache()', 'private func warm(_ accessory:', 'private func readValueWithTimeout(',
    'func readSupportedValues(for accessory:', 'private func readDirectValue(', 'func reportedReachability(',
    'private nonisolated static func logReadTimeout(', 'private static func startRead(',
    'private func filterAccessories(_ accessories:', 'private func isAccessoryAllowed(_ accessory:',
    'private func findHome(for accessory:', 'nonisolated func accessoryDidUpdateReachability(',
    'nonisolated func accessory(\n        _ accessory: HMAccessory,\n        service: HMService,\n        didUpdateValueFor',
)]
(out / 'ExtractedMethods.swift').write_text(
    'import Foundation\n@MainActor final class HomeKitManager {\nstatic let isDemoMode = false\n'
    'var homes: [HMHome] = []\nvar menuPushes = 0\nfunc scheduleMenuDataPush() { menuPushes += 1 }\n'
    'var recoveredIsEmpty: Bool { recoveredAccessoryIDs.isEmpty && !isWarmingRecovered }\n'
    + '\n'.join(state + [metadata] + [method.replace("private func readSupportedValues", "func readSupportedValues") for method in methods]) + '\n}\n')

# The fixture must never touch the settings of the installed app.
config = (root / 'Sources/homeclaw/Shared/HomeClawConfig.swift').read_text()
marker = 'static var configDirectory: URL {'
assert config.count(marker) == 1
(out / 'HomeClawConfig.swift').write_text(config.replace(marker, marker + ' return fixtureDirectory }\n    static var unusedDirectory: URL {'))
