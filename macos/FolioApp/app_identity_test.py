"""Checks the identity keys in the built Folio.app Info.plist.

A dev build must never use the release bundle ID: it would share the installed
app's preferences, state, and file-type registration.
"""

import plistlib
import subprocess
import sys
import unittest
from pathlib import Path


class AppIdentityTest(unittest.TestCase):
    channel = ""
    bundle_id = ""
    bundle_name = ""
    handler_rank = ""
    release_bundle_id = ""
    app_path = Path()

    def setUp(self):
        plist_path = self.app_path / "Contents" / "Info.plist"
        self.assertTrue(plist_path.is_file(), f"no Info.plist at {plist_path}")
        with plist_path.open("rb") as plist_file:
            self.info = plistlib.load(plist_file)

    def test_identity_matches_the_build_configuration(self):
        self.assertEqual(self.info.get("CFBundleIdentifier"), self.bundle_id)
        self.assertEqual(self.info.get("CFBundleName"), self.bundle_name)
        self.assertEqual(self.info.get("CFBundleDisplayName"), self.bundle_name)
        self.assertEqual(self.info.get("FolioBuildChannel"), self.channel)

    def test_dev_build_does_not_use_the_release_bundle_id(self):
        if self.channel != "dev":
            self.skipTest("release build")
        self.assertNotEqual(
            self.info.get("CFBundleIdentifier"),
            self.release_bundle_id,
            "the dev build uses the release bundle ID",
        )

    def test_document_types_use_the_expected_handler_rank(self):
        document_types = self.info.get("CFBundleDocumentTypes", [])
        self.assertTrue(document_types, "no CFBundleDocumentTypes")
        for index, document_type in enumerate(document_types):
            with self.subTest(document_type=index):
                self.assertEqual(document_type.get("LSHandlerRank"), self.handler_rank)

    def test_quicklook_extension_is_embedded_with_expected_identity_and_entitlements(self):
        appex_path = self.app_path / "Contents" / "PlugIns" / "FolioQuickLook.appex"
        self.assertTrue(appex_path.is_dir(), f"missing Quick Look extension at {appex_path}")

        appex_plist_path = appex_path / "Contents" / "Info.plist"
        self.assertTrue(appex_plist_path.is_file(), f"no Info.plist at {appex_plist_path}")
        with appex_plist_path.open("rb") as plist_file:
            appex_info = plistlib.load(plist_file)

        self.assertEqual(appex_info.get("CFBundleIdentifier"), f"{self.bundle_id}.quicklook")
        self.assertEqual(appex_info.get("FolioBuildChannel"), self.channel)
        self.assertEqual(appex_info.get("CFBundleVersion"), self.info.get("CFBundleVersion"))
        self.assertEqual(
            appex_info.get("CFBundleShortVersionString"),
            self.info.get("CFBundleShortVersionString"),
        )

        extension_info = appex_info.get("NSExtension", {})
        self.assertEqual(
            extension_info.get("NSExtensionPointIdentifier"),
            "com.apple.quicklook.preview",
        )
        supported_types = set(
            extension_info.get("NSExtensionAttributes", {}).get("QLSupportedContentTypes", [])
        )
        for expected_uti in (
            "net.daringfireball.markdown",
            "public.tex",
            "org.tug.tex.bibtex",
            "org.textbundle.package",
            "app.folio.google-drive-document",
            "be.gdoc.quicklook",
        ):
            self.assertIn(expected_uti, supported_types)

        math_fonts_bundle = appex_path / "Contents" / "Resources" / "mathFonts.bundle"
        self.assertTrue(math_fonts_bundle.is_dir(), f"missing mathFonts.bundle at {math_fonts_bundle}")

        entitlements_xml = subprocess.check_output(
            ["/usr/bin/codesign", "-d", "--entitlements", ":-", str(appex_path)],
            stderr=subprocess.DEVNULL,
        )
        entitlements = plistlib.loads(entitlements_xml)
        self.assertIs(entitlements.get("com.apple.security.app-sandbox"), True)
        self.assertIs(entitlements.get("com.apple.security.files.user-selected.read-only"), True)
        self.assertIs(entitlements.get("com.apple.security.network.client"), True)
        shared_prefs = entitlements.get(
            "com.apple.security.temporary-exception.shared-preference.read-only", []
        )
        self.assertIn(self.bundle_id, shared_prefs)

        rw_paths = entitlements.get(
            "com.apple.security.temporary-exception.files.home-relative-path.read-write", []
        )
        expected_auth_path = (
            "/Library/Application Support/Folio/QuickLookAuth/"
            if self.channel == "release"
            else f"/Library/Application Support/Folio-{self.bundle_id}/QuickLookAuth/"
        )
        self.assertIn(expected_auth_path, rw_paths)


if __name__ == "__main__":
    (
        AppIdentityTest.channel,
        AppIdentityTest.bundle_id,
        AppIdentityTest.bundle_name,
        AppIdentityTest.handler_rank,
        AppIdentityTest.release_bundle_id,
        *bundle_paths,
    ) = sys.argv[1:]
    AppIdentityTest.app_path = next(Path(path) for path in bundle_paths if path.endswith(".app"))
    unittest.main(argv=sys.argv[:1])
