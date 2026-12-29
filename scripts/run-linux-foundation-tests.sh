#!/bin/bash
# Compile and run Foundation-only SquadSync unit tests on Linux.
# LiveSessionModel and SwiftUI files stay on the Mac. Mixed test files keep
# their Foundation classes; methods and classes that need LiveSessionModel,
# PushCoordinator, or UIKit are stripped from the Linux copies only.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${OUT:-/tmp/squadsync-linux-tests}
mkdir -p "$OUT"
export PATH="/opt/swift/usr/bin:${PATH}"

python3 - "$ROOT" "$OUT" <<'PY'
import pathlib, sys, re
root = pathlib.Path(sys.argv[1])
out = pathlib.Path(sys.argv[2])
app = root / "app" / "SquadSync"
tests = root / "app" / "SquadSyncTests"
skip_imports = ("SwiftUI", "UIKit", "UserNotifications", "PhotosUI")
skip_app = {
    "PushCoordinator.swift",
    "LiveKitVoiceEngine.swift",
}
skip_tests = {
    "ChatPhotoEncoderTests.swift",  # UIKit
    "ChatModelTests.swift",         # LiveSessionModel
    "ChatMentionsModelTests.swift", # LiveSessionModel
    "SquadHomeTests.swift",
    "TwoClientReliabilityModelTests.swift",
}

def is_foundation_app(path: pathlib.Path) -> bool:
    text = path.read_text(encoding="utf-8")
    for name in skip_imports:
        if f"import {name}" in text:
            return False
    return path.name not in skip_app

sources = []
for folder in [app / "Backend", app / "Model", app / "Store"]:
    if not folder.exists():
        continue
    for path in sorted(folder.glob("*.swift")):
        if is_foundation_app(path) or path.name in {"SessionStore.swift", "VoiceRoomService.swift", "MockStore.swift"}:
            sources.append(path)
palette = app / "Design" / "Palette.swift"
if palette.exists():
    sources.append(palette)

linux_tests = []
for path in sorted(tests.glob("*.swift")):
    if path.name in skip_tests:
        continue
    text = path.read_text(encoding="utf-8")
    if "import UIKit" in text or "import SwiftUI" in text:
        continue
    linux_tests.append(path)

manifest = out / "sources.txt"
manifest.write_text("\n".join(str(p) for p in sources + linux_tests) + "\n")
print(f"sources={len(sources)} tests={len(linux_tests)}")
for p in sources + linux_tests:
    print(p)
PY

# Linux Swift has no `os` or `Security`. Tiny stand-ins let the Foundation
# sources compile without changing the iOS tree.
mkdir -p "$OUT/Sources/os" "$OUT/Sources/Security"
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

cat > "$OUT/Sources/Security/Security.swift" <<'SWIFT'
import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

public typealias OSStatus = Int32
public let errSecSuccess: OSStatus = 0
public let errSecItemNotFound: OSStatus = -25300
public let errSecMissingEntitlement: OSStatus = -34018
public let kSecClass = "class"
public let kSecClassGenericPassword = "genp"
public let kSecAttrService = "svce"
public let kSecAttrAccount = "acct"
public let kSecReturnData = "r_Data"
public let kSecMatchLimit = "m_Limit"
public let kSecMatchLimitOne = "m_LimitOne"
public let kSecValueData = "v_Data"

public func SecItemCopyMatching(_ query: Any, _ result: UnsafeMutablePointer<Any?>?) -> OSStatus {
    errSecItemNotFound
}
public func SecItemAdd(_ attributes: Any, _ result: UnsafeMutablePointer<Any?>?) -> OSStatus {
    errSecSuccess
}
public func SecItemDelete(_ query: Any) -> OSStatus {
    errSecItemNotFound
}
SWIFT

python3 - "$OUT" <<'PY'
import pathlib, sys, re
out = pathlib.Path(sys.argv[1])
block = ("LiveSessionModel", "PushCoordinator", "LaunchOptions")

def code_only(text: str) -> str:
    lines = []
    for line in text.splitlines():
        stripped = line.split("//", 1)[0]
        lines.append(stripped)
    return "\n".join(lines)

def blocked(text: str) -> bool:
    body = code_only(text)
    return any(b in body for b in block)

def strip_blocked(text: str) -> str:
    # Drop methods first, then types that still mention a Mac-only symbol in code.
    lines = text.splitlines(keepends=True)
    out_lines = []
    i = 0
    while i < len(lines):
        line = lines[i]
        if re.match(r'^    func test', line) or (line.startswith("    @MainActor") and i + 1 < len(lines) and "func test" in lines[i+1]):
            chunk = [line]
            if line.startswith("    @MainActor") and i + 1 < len(lines):
                i += 1
                chunk.append(lines[i])
            depth = chunk[-1].count("{") - chunk[-1].count("}")
            while depth > 0 and i + 1 < len(lines):
                i += 1
                chunk.append(lines[i])
                depth += lines[i].count("{") - lines[i].count("}")
            if blocked("".join(chunk)):
                i += 1
                continue
            out_lines.extend(chunk)
            i += 1
            continue
        out_lines.append(line)
        i += 1
    text = "".join(out_lines)
    lines = text.splitlines(keepends=True)
    out_lines = []
    i = 0
    while i < len(lines):
        line = lines[i]
        if re.match(r'^(?:@MainActor\s*)?(?:final )?(?:class|struct|enum) ', line) or line.startswith("@MainActor"):
            chunk = [line]
            if line.startswith("@MainActor") and i + 1 < len(lines):
                i += 1
                chunk.append(lines[i])
            depth = chunk[-1].count("{") - chunk[-1].count("}")
            while depth > 0 and i + 1 < len(lines):
                i += 1
                chunk.append(lines[i])
                depth += lines[i].count("{") - lines[i].count("}")
            if blocked("".join(chunk)):
                i += 1
                continue
            out_lines.extend(chunk)
            i += 1
            continue
        out_lines.append(line)
        i += 1
    return "".join(out_lines)

src_dir = out / "Sources" / "SquadSync"
test_dir = out / "Tests" / "SquadSyncTests"
import shutil
if src_dir.exists():
    shutil.rmtree(src_dir)
if test_dir.exists():
    shutil.rmtree(test_dir)
src_dir.mkdir(parents=True)
test_dir.mkdir(parents=True)

for raw in (out / "sources.txt").read_text().splitlines():
    path = pathlib.Path(raw)
    text = path.read_text(encoding="utf-8")
    header = "#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n"
    if path.name == "SessionStore.swift":
        header += "#if canImport(Security)\nimport Security\n#endif\n"
        text = text.replace("import Security\n", "")
        text = text.replace("var item: CFTypeRef?", "var item: Any?")
        text = text.replace("query as CFDictionary", "query as Any")
        text = text.replace("add as CFDictionary", "add as Any")
        # Linux Security stub takes Any, not CFDictionary.
        text = text.replace(
            "SecItemCopyMatching(query as Any, &item)",
            "SecItemCopyMatching(query as Any, &item)",
        )
    if "/SquadSyncTests/" in raw:
        text = strip_blocked(text)
        # Linux XCTest discovery cannot call a synchronous @MainActor test.
        text = re.sub(r'func (test\w+)\(\) \{', r'func \1() async {', text)
        text = re.sub(r'func (test\w+)\(\) throws \{', r'func \1() async throws {', text)
        test_header = header + "#if canImport(Security)\nimport Security\n#endif\n"
        (test_dir / path.name).write_text(test_header + text, encoding="utf-8")
    else:
        text = re.sub(
            r'configuration\.waitsForConnectivity = .*',
            '#if !os(Linux)\n\\g<0>\n#endif',
            text,
        )
        (src_dir / path.name).write_text(header + text, encoding="utf-8")
print("linux copies written")
PY

cat > "$OUT/Package.swift" <<'EOF'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "SquadSyncLinux",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "os", path: "Sources/os"),
        .target(name: "Security", path: "Sources/Security"),
        .target(name: "SquadSync", dependencies: ["os", "Security"], path: "Sources/SquadSync"),
        .testTarget(name: "SquadSyncTests", dependencies: ["SquadSync"], path: "Tests/SquadSyncTests"),
    ]
)
EOF

cd "$OUT"
swift test --package-path "$OUT"
