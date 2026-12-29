"""Run native offline regression checks in disposable, unsigned Xcode projects."""

from collections import Counter
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
PROJECT = Path("Expenses.xcodeproj/project.pbxproj")
BUNDLE = "local.audit.expenses.temporary"


class ExpensesChecks(unittest.TestCase):
    def setUp(self):
        self.addCleanup(sys.stdout.flush)
        directory = tempfile.TemporaryDirectory(prefix="expenses-tests-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        for folder in ("Expenses", "ExpensesTests", "ExpensesUITests"):
            shutil.copytree(ROOT / folder, self.root / folder)
        for path in (PROJECT, Path("Config/Signing.xcconfig")):
            (self.root / path.parent).mkdir()
            shutil.copy2(ROOT / path, self.root / path)

    def execute(self, command):
        result = subprocess.run(command, cwd=self.root, text=True, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=160)
        diagnostics = [line for line in result.stdout.splitlines()
                       if re.search(r"\b(error|warning|fatal error):", line, re.I)]
        for line in diagnostics:
            print(line)
        if result.returncode:
            self.fail(f"{command[0]} returned {result.returncode}\n{result.stdout[-3000:]}")
        self.assertFalse(any(".swift:" in line for line in diagnostics), "Swift diagnostics")
        return result.stdout

    def xcode(self, destination, *arguments):
        return self.execute([
            "xcodebuild", "-project", "Expenses.xcodeproj", "-scheme", "Expenses",
            "-destination", destination, "-derivedDataPath", "Build",
            "DEVELOPMENT_TEAM=", "CODE_SIGN_STYLE=Manual", f"EXPENSES_BUNDLE_ID={BUNDLE}",
            "SWIFT_STRICT_CONCURRENCY=complete", *arguments,
        ])

    def test_catalyst(self):
        project = self.root / PROJECT
        text = project.read_text().replace('"iphoneos iphonesimulator"', '"iphoneos iphonesimulator macosx"')
        project.write_text(text.replace("TARGETED_DEVICE_FAMILY = 1;",
                                        'TARGETED_DEVICE_FAMILY = "1,2"; SUPPORTS_MACCATALYST = YES;'))
        output = self.xcode("platform=macOS,variant=Mac Catalyst", "test", "CODE_SIGN_IDENTITY=-",
                            "-only-testing:ExpensesTests", "-parallel-testing-enabled", "NO")
        cases = re.findall(r"Test Case '-\[ExpensesTests\.(\w+) (test\w+)\]' (passed|failed|skipped)", output)
        for suite, name, status in cases:
            print(f"{suite}.{name} {status}")
        expected = [name for path in (self.root / "ExpensesTests").glob("*.swift")
                    for name in re.findall(r"\bfunc (test\w+)\(", path.read_text())]
        self.assertGreater(len(expected), 122)
        self.assertCountEqual([name for _, name, _ in cases], expected)
        self.assertEqual(Counter(status for _, _, status in cases), {"passed": len(expected)})
        self.assertIn("** TEST SUCCEEDED **", output)
        print(f"XCTest {len(expected)} passed, 0 skipped")

    def test_ios_simulator_build_for_testing(self):
        self.xcode("generic/platform=iOS Simulator", "build-for-testing", "-quiet", "CODE_SIGNING_ALLOWED=NO")
        for suite in ("ExpensesTests", "ExpensesUITests"):
            self.assertTrue(list(self.root.glob(f"Build/Build/Products/**/{suite}.xctest/{suite}")), suite)
        print("Simulator unit and UI bundles built. UI tests were not run.")

    def test_ios_release(self):
        self.xcode("generic/platform=iOS", "build", "analyze", "-configuration", "Release",
                   "-quiet", "CODE_SIGNING_ALLOWED=NO")
        binary = (self.root / "Build/Build/Products/Release-iphoneos/Expenses.app/Expenses").read_bytes()
        removed = (b"GoogleDriveBackupService", b"www.googleapis.com/drive", b"GoogleDriveBackupEnvelope",
                   b"GoogleDriveSyncDecision", b"FolderSyncService", b"EXPENSES_TEST_REMOTE", b"dashboard.sync")
        for path in [self.root / PROJECT, *(self.root / "Expenses").rglob("*.swift")]:
            source = path.read_bytes()
            for marker in removed:
                self.assertFalse(marker in source, f"{path.name} includes {marker.decode()}")
        for marker in (*removed, b"EXPENSES_TEST_LOCAL", b"EXPENSES_TEST_MISSING", b"-ExpensesUITest"):
            self.assertFalse(marker in binary, marker.decode())
        print("iOS Release build and analyze completed. Sync services and UI fixtures absent.")

    def test_timings(self):
        sdk = Path(self.execute(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).strip())
        support = sdk / "System/iOSSupport"
        sources = sorted(str(path) for path in (self.root / "Expenses").rglob("*.swift")
                         if path.name != "ExpensesApp.swift")
        self.execute(["xcrun", "swiftc", "-O", "-whole-module-optimization", "-parse-as-library",
                      "-target", "arm64-apple-ios17.0-macabi", "-sdk", str(sdk),
                      "-F", str(support / "System/Library/Frameworks"), "-I", str(support / "usr/include"),
                      "-L", str(support / "usr/lib"), *sources, str(ROOT / "Tools/Timing.swift"),
                      "-o", "Timing"])
        output = self.execute(["./Timing"])
        print(output)
        self.assertEqual(re.findall(r"EXPENSES-AUDIT count=(\d+)", output), ["100", "20000"])
