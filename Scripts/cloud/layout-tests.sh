#!/bin/bash
set -euo pipefail
# Test the actual layout module with a hostless target. No signing identities required.
mkdir -p build/Layouts
cp Seal/DesignSystem/SealAdaptiveLayout.swift SealTests/DesignSystem/SealAdaptiveLayoutTests.swift build/Layouts/
cp Seal/Infrastructure/Installation/SealInstallDNSResolution.swift SealTests/DesignSystem/SealInstallDNSResolutionTests.swift build/Layouts/
cp Seal/Infrastructure/Pairing/PairingValidationStartPolicy.swift SealTests/Pairing/PhonePairingVerificationTests.swift build/Layouts/
cp Seal/Core/Import/SealPickedFileCopy.swift Seal/Core/Import/SealIncomingURLQueue.swift SealTests/Import/SealIncomingURLQueueTests.swift build/Layouts/
cp Seal/Core/Import/ImportCommitTarget.swift SealTests/Import/ImportCommitTargetTests.swift build/Layouts/
cp Seal/Core/Signing/ProvisioningEntitlementValue.swift Seal/Core/Signing/SigningCompatibility.swift \
   SealTests/Signing/SigningCompatibilityTests.swift build/Layouts/
# Use the production hash method without pulling database and file-store dependencies into the hostless tests.
python3 - <<'PYTHON'
from pathlib import Path
source = Path('Seal/Infrastructure/Storage/AppFileStore.swift').read_text()
start = source.index('    static func streamingSHA256(url: URL) throws -> String {')
end = source.index('\n    }', start) + len('\n    }')
Path('build/Layouts/AppFileStore.swift').write_text(
    'import Foundation\nimport CryptoKit\nenum AppFileStore {\n' + source[start:end] + '\n}\n')
PYTHON
log="$PWD/layout-tests.log"
cd build/Layouts
cat >project.yml <<'YAML'
name: Layouts
options:
  bundleIdPrefix: eu.cc.mjorb
  deploymentTarget:
    iOS: "17.4"
settings:
  GENERATE_INFOPLIST_FILE: YES
  SWIFT_VERSION: "6.0"
targets:
  Seal:
    platform: iOS
    type: framework
    sources: [SealPickedFileCopy.swift, AppFileStore.swift, PairingValidationStartPolicy.swift, SealIncomingURLQueue.swift, SealAdaptiveLayout.swift, SealInstallDNSResolution.swift, ImportCommitTarget.swift, ProvisioningEntitlementValue.swift, SigningCompatibility.swift]
  LayoutTests:
    platform: iOS
    type: bundle.unit-test
    sources: [PhonePairingVerificationTests.swift, SealIncomingURLQueueTests.swift, SealAdaptiveLayoutTests.swift, SealInstallDNSResolutionTests.swift, ImportCommitTargetTests.swift, SigningCompatibilityTests.swift]
    dependencies:
      - target: Seal
schemes:
  Layouts:
    build:
      targets:
        Seal: all
        LayoutTests: [test]
    test:
      targets: [LayoutTests]
YAML
xcodegen generate
xcrun simctl list devices available -j | python3 -c '
import json,sys
devices=[d for r,ds in json.load(sys.stdin)["devices"].items() if ".iOS-27-" in r for d in ds if d["isAvailable"]]
prefixes={"duo":"iPhone Duo","iphone":"iPhone ","ipad":"iPad mini"}
for prefix in [prefixes[sys.argv[1]]]:
    match=next((d for d in devices if d["name"].startswith(prefix) and not (prefix=="iPhone " and "Duo" in d["name"])), None)
    if not match: sys.exit("No simulator for "+prefix)
    print(match["udid"],match["name"])
' "$1" >destinations
while read -r id model; do
  echo "Testing $model"
  xcrun simctl bootstatus "$id" -b </dev/null
  xcodebuild test -project Layouts.xcodeproj -scheme Layouts -destination "platform=iOS Simulator,id=$id" \
    -parallel-testing-enabled NO -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=NO </dev/null 2>&1 | tee -a "$log"
  xcrun simctl shutdown "$id" || true
done <destinations
