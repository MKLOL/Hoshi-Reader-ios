"""Keep App Store privacy disclosures aligned with the reader's retained data."""
import plistlib
import unittest
from pathlib import Path


class ReaderPrivacyManifestTests(unittest.TestCase):
    def test_library_and_installation_records_are_declared(self):
        manifest = Path(__file__).resolve().parents[2] / "PrivacyInfo.xcprivacy"
        with manifest.open("rb") as stream:
            policy = plistlib.load(stream)
        categories = {row["NSPrivacyCollectedDataType"]: row for row in policy["NSPrivacyCollectedDataTypes"]}
        flows = {
            "AppFunctionality": ["UserID", "DeviceID", "OtherUserContent", "PhotosorVideos",
                                 "SearchHistory", "ProductInteraction", "OtherUsageData"],
            "Analytics": ["DeviceID", "ProductInteraction", "OtherUsageData", "OtherDiagnosticData"],
        }
        self.assertFalse(policy["NSPrivacyTracking"])
        self.assertEqual(len(categories), len(policy["NSPrivacyCollectedDataTypes"]))
        for purpose, types in flows.items():
            for kind in types:
                with self.subTest(kind=kind, purpose=purpose):
                    row = categories["NSPrivacyCollectedDataType" + kind]
                    self.assertIn("NSPrivacyCollectedDataTypePurpose" + purpose,
                                  row["NSPrivacyCollectedDataTypePurposes"])
                    self.assertTrue(row["NSPrivacyCollectedDataTypeLinked"])
                    self.assertFalse(row["NSPrivacyCollectedDataTypeTracking"])
