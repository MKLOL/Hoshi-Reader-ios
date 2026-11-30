"""Exercise the release command in a temporary checkout with fake Apple tools."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(Path("/usr/bin/lockf").exists() and Path("/usr/libexec/PlistBuddy").exists(),
                     "the TestFlight script runs on macOS")
class ShippingTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        shutil.copy(ROOT / "ship.sh", self.root)
        shutil.copy(ROOT / "ExportOptions.plist", self.root)
        self.version = self.root / "Version.xcconfig"
        self.original = "MARKETING_VERSION = 2.3.0\nCURRENT_PROJECT_VERSION = 12\n"
        self.version.write_text(self.original)
        (self.root / "tools").mkdir()
        (self.root / "tools/prepare-hoshi-core.sh").write_text("exit 0\n")
        (self.root / "tools/test_ios_parity.py").write_text("print('local gate')\n")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.executable("xcodebuild", """#!/bin/bash
set -eu
if [[ "$1" == archive ]]; then
    while (( $# )); do
        case "$1" in
            -archivePath) archive=$2; shift ;;
            CURRENT_PROJECT_VERSION=*) build=${1#*=} ;;
        esac
        shift
    done
    mkdir -p "$archive"
    cp fixture.plist "$archive/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :ApplicationProperties:CFBundleVersion $build" "$archive/Info.plist"
    echo "archive $build" >> calls
else
    [[ "$1" == -exportArchive ]]
    if [[ "${FAIL_STAGE:-}" == export ]]; then exit 1; fi
    mkdir -p build/testflight/export
    touch 'build/testflight/export/Sui Manga.ipa'
    echo export >> calls
fi
""")
        self.executable("xcrun", """#!/bin/bash
set -eu
[[ "$1" == altool ]] && [[ "$2" == --validate-app || "$2" == --upload-app ]]
echo "$2" >> calls
[[ "${FAIL_STAGE:-}" != upload || "$2" != --upload-app ]]
""")
        self.executable("security", "#!/bin/bash\nexit 0\n")
        self.fixture("com.ristache.sui")

    def fixture(self, bundle):
        properties = {"CFBundleIdentifier": bundle, "CFBundleShortVersionString": "2.3.0",
                      "CFBundleVersion": "12"}
        (self.root / "fixture.plist").write_bytes(plistlib.dumps({"ApplicationProperties": properties}))

    def executable(self, name, script):
        path = self.bin / name
        path.write_text(script)
        path.chmod(0o755)

    def run_ship(self, *flags, fail=""):
        env = {"PATH": str(self.bin) + os.pathsep + os.environ["PATH"], "HOME": str(self.root),
               "TEAM_ID": "MOCKTEAM", "APPLE_ID": "test@example.invalid", "KEYCHAIN_ITEM": "mock",
               "FAIL_STAGE": fail}
        result = subprocess.run(["/bin/bash", "./ship.sh", *flags], cwd=self.root, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=15)
        return result

    def calls(self):
        path = self.root / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def test_all_app_configurations_inherit_the_shipping_version(self):
        graph = json.loads(subprocess.check_output(
            ["plutil", "-convert", "json", "-o", "-", str(ROOT / "Hoshi Reader.xcodeproj/project.pbxproj")]
        ))
        objects = graph["objects"]
        project = objects[graph["rootObject"]]
        app = next(objects[key] for key in project["targets"]
                   if objects[key]["productType"] == "com.apple.product-type.application")
        for owner in (project, app):
            ids = objects[owner["buildConfigurationList"]]["buildConfigurations"]
            for key in ids:
                config = objects[key]
                with self.subTest(owner=owner.get("name", "project"), config=config["name"]):
                    self.assertNotIn("CURRENT_PROJECT_VERSION", config["buildSettings"])
                    self.assertNotIn("MARKETING_VERSION", config["buildSettings"])
                    if owner is project:
                        self.assertEqual(objects[config["baseConfigurationReference"]]["path"], self.version.name)

    def test_build_only_exports_current_version(self):
        result = self.run_ship("--build-only")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.calls(), ["archive 12", "export"])
        self.assertEqual(self.version.read_text(), self.original)

    def test_validated_upload_records_only_the_submitted_number(self):
        result = self.run_ship("--validate")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.calls(), ["archive 13", "export", "--validate-app", "--upload-app"])
        self.assertEqual(self.version.read_text(), self.original.replace("12", "13"))

    def test_no_bump_uploads_current_number(self):
        result = self.run_ship("--no-bump")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.calls(), ["archive 12", "export", "--upload-app"])
        self.assertEqual(self.version.read_text(), self.original)

    def test_unsuccessful_export_or_upload_preserves_version(self):
        for stage in ("export", "upload"):
            with self.subTest(stage=stage):
                result = self.run_ship(fail=stage)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertEqual(self.version.read_text(), self.original)

    def test_wrong_archived_identity_stops_before_export(self):
        self.fixture("com.example.other")
        result = self.run_ship()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("archived CFBundleIdentifier", result.stdout)
        self.assertEqual(self.calls(), ["archive 13"])
        self.assertEqual(self.version.read_text(), self.original)

    def test_invalid_and_duplicate_versions_stop_before_archive(self):
        for invalid in (self.original.replace("12", "1.2"), self.original + "CURRENT_PROJECT_VERSION = 99\n"):
            with self.subTest(invalid=invalid):
                self.version.write_text(invalid)
                result = self.run_ship()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertEqual(self.calls(), [])
                self.assertEqual(self.version.read_text(), invalid)
