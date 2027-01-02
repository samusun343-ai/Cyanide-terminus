#!/usr/bin/env python3
"""Extended daemon catalog (GoldenNugget Mobile cross-check).

Every extended group is advanced (shown when disabled, so stopped daemons
can be restored), labels are unique across the whole catalog, legacy
recovery-only labels are not re-offered, and enabling stays allowed while
force-enabled disabling is refused by daemon_catalog_change_is_allowed.
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
CATALOG = (ROOT / "Cyanide/tweaks/daemon_catalog.m").read_text()


class ExtendedCatalogTests(unittest.TestCase):
    def test_extended_groups_present_and_advanced(self):
        self.assertIn("daemon_catalog_extended_groups", CATALOG)
        self.assertIn("arrayByAddingObjectsFromArray:daemon_catalog_extended_groups()", CATALOG)
        rows = re.findall(r'@\[@"gn-[^"]+", @"[^"]+", @"([^"]+)"]', CATALOG)
        self.assertGreaterEqual(len(rows), 270)
        self.assertIn('advanced(row[0], row[1]', CATALOG)

    def test_labels_unique_and_not_legacy(self):
        main, _, rest = CATALOG.partition("daemon_catalog_legacy_labels")
        legacy_block = rest.split("BOOL daemon_catalog_contains_label")[0]
        legacy = set(re.findall(r'@"(com\.apple[^"]+)"', legacy_block))
        labels = []
        for row in re.findall(r'@\[@"gn-[^"]+", @"[^"]+", @"([^"]+)"]', CATALOG):
            labels += row.split(",")
        self.assertEqual(len(labels), len(set(labels)), "duplicate extended labels")
        self.assertFalse(set(labels) & legacy, "legacy label re-offered")
        # main catalog labels (before extended table) must not repeat
        before = CATALOG.split("daemon_catalog_extended_groups")[0]
        main_labels = set(re.findall(r'@"(com\.apple[^"]+)"', before))
        self.assertFalse(set(labels) & main_labels, "extended duplicates main catalog")

    def test_daemons_ui_search_and_cache(self):
        ui = (ROOT / "Cyanide/DaemonsViewController.m").read_text()
        self.assertIn("UISearchController", ui)
        self.assertIn("groupMatchesSearch", ui)
        self.assertIn("cachedSection0", ui)
        # disabled advanced groups stay visible without Show Advanced
        self.assertIn("if (self.showAdvanced || anyOff)", ui)

    def test_restore_path(self):
        body = CATALOG[CATALOG.index("BOOL daemon_catalog_change_is_allowed"):]
        self.assertIn("if (disable && daemon_catalog_label_is_force_enabled(label)) return NO;", body)
        self.assertIn("if (daemon_catalog_contains_label(label)) return YES;", body)


if __name__ == "__main__":
    unittest.main()
