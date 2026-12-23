#!/bin/bash
# Compile and run Foundation-only SquadSync unit tests on Linux.
# LiveSessionModel and SwiftUI files are not included; those stay on the Mac.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${OUT:-/tmp/squadsync-linux-tests}
mkdir -p "$OUT"
export PATH="/opt/swift/usr/bin:${PATH}"

python3 - "$ROOT" "$OUT" <<'PY'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
out = pathlib.Path(sys.argv[2])
app = root / "app" / "SquadSync"
tests = root / "app" / "SquadSyncTests"
skip_imports = ("SwiftUI", "UIKit", "Security", "UserNotifications", "PhotosUI")
skip_files = {
    "PushCoordinator.swift",  # UIKit
    "SessionStore.swift",     # Security
    "StreamVoiceEngine.swift",
}

def is_foundation(path: pathlib.Path) -> bool:
    text = path.read_text(encoding="utf-8")
    for name in skip_imports:
        if f"import {name}" in text:
            return False
    return path.name not in skip_files

sources = []
for folder in [app / "Backend", app / "Model"]:
    for path in sorted(folder.glob("*.swift")):
        if is_foundation(path):
            sources.append(path)

# Existing Foundation tests plus the two-client suite. Skip files that need
# LiveSessionModel, UIKit, or Observation UI stores.
test_keep = [
    "TwoClientReliabilityTests.swift",
]
# ChatDurabilityTests uses LiveSessionModel in ChatDurabilityModelTests — keep
# the file only if we stub; skip model tests by compiling the file and letting
# the Mac run LiveSessionModel. For Linux, compile TwoClient + pure tests that
# do not mention LiveSessionModel.
linux_tests = []
for name in test_keep:
    path = tests / name
    text = path.read_text(encoding="utf-8")
    if "LiveSessionModel" in text or "import Observation" in text:
        continue
    linux_tests.append(path)

# ChatLogTests and others may still be Foundation. Include TwoClient always.
if tests / "TwoClientReliabilityTests.swift" not in linux_tests:
    linux_tests.append(tests / "TwoClientReliabilityTests.swift")

manifest = out / "sources.txt"
manifest.write_text("\n".join(str(p) for p in sources + linux_tests) + "\n")
print(f"sources={len(sources)} tests={len(linux_tests)}")
for p in sources + linux_tests:
    print(p)
PY

mapfile -t FILES < "$OUT/sources.txt"
# XCTest on Linux needs a main that discovers tests. Use swift test via a
# throwaway package so XCTest is linked.
PKG="$OUT/Package.swift"
mkdir -p "$OUT/Sources/SquadSync" "$OUT/Tests/SquadSyncTests"
# Linux Swift has no `os` module. A tiny Logger stand-in lets SupabaseHTTP compile.
mkdir -p "$OUT/Sources/os"
cat > "$OUT/Sources/os/Logger.swift" <<'SWIFT'
public struct OSLogPrivacy: Sendable {
    public static let `public` = OSLogPrivacy()
    public static let `private` = OSLogPrivacy()
}

public struct OSLogMessage: ExpressibleByStringLiteral, ExpressibleByStringInterpolation, Sendable {
    public init(stringLiteral value: String) {}
    public init(stringInterpolation: DefaultStringInterpolation) {}
}

extension DefaultStringInterpolation {
    public mutating func appendInterpolation<T>(_ value: T, privacy: OSLogPrivacy) {
        appendInterpolation(String(describing: value))
    }
}

public struct Logger: Sendable {
    public init(subsystem: String, category: String) {}
    public func debug(_ message: OSLogMessage) {}
    public func info(_ message: OSLogMessage) {}
    public func notice(_ message: OSLogMessage) {}
    public func error(_ message: OSLogMessage) {}
    public func warning(_ message: OSLogMessage) {}
    public func fault(_ message: OSLogMessage) {}
    public func log(_ message: OSLogMessage) {}
}
SWIFT

# Copy sources so the Linux build can add FoundationNetworking without
# changing the iOS tree. URLSession lives in that module on Linux.
rm -rf "$OUT/Sources/SquadSync" "$OUT/Tests/SquadSyncTests"
mkdir -p "$OUT/Sources/SquadSync" "$OUT/Tests/SquadSyncTests"
while IFS= read -r f; do
  base=$(basename "$f")
  if [[ "$f" == *"/SquadSyncTests/"* ]]; then
    {
      printf '%s\n' '#if canImport(FoundationNetworking)' 'import FoundationNetworking' '#endif'
      cat "$f"
    } > "$OUT/Tests/SquadSyncTests/$base"
  else
    {
      printf '%s\n' '#if canImport(FoundationNetworking)' 'import FoundationNetworking' '#endif'
      # Linux FoundationNetworking exposes waitsForConnectivity as get-only.
      sed 's/configuration.waitsForConnectivity = .*/#if !os(Linux)\n&\n#endif/' "$f"
    } > "$OUT/Sources/SquadSync/$base"
  fi
done < "$OUT/sources.txt"

cat > "$PKG" <<'EOF'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "SquadSyncLinux",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "os", path: "Sources/os"),
        .target(name: "SquadSync", dependencies: ["os"], path: "Sources/SquadSync"),
        .testTarget(name: "SquadSyncTests", dependencies: ["SquadSync"], path: "Tests/SquadSyncTests"),
    ]
)
EOF

cd "$OUT"
swift test --package-path "$OUT" --filter TwoClientReliabilityTests
