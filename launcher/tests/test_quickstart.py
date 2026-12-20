#!/usr/bin/env python3
"""Tests for GameHub registered quick starts and toggleable game mod modes (e.g. GTA V vanilla vs GTBikeV)."""

import importlib.machinery
import os
import tempfile
import unittest
from pathlib import Path

hub = importlib.machinery.SourceFileLoader("hub", os.path.join(os.path.dirname(__file__), "..", "hub")).load_module()


class QuickStartTests(unittest.TestCase):

    def test_gtav_vanilla_quickstart_resolves_and_disables_mods(self):
        for query in ("gtav", "gta5", "gtav-vanilla", "gta5-vanilla"):
            key, spec = hub.resolve_quickstart(query)
            self.assertEqual(key, "gtav")
            self.assertEqual(spec["game"], "GTAV")
            self.assertIsNone(spec["mod"])
            self.assertFalse(spec["ble_bridge"])

    def test_gtav_bike_quickstart_resolves_by_name_and_aliases(self):
        for query in ("gtav-bike", "gtbikev", "gtabike", "gta5-bike", "GTAV_Bike"):
            key, spec = hub.resolve_quickstart(query)
            self.assertEqual(key, "gtav-bike")
            self.assertEqual(spec["game"], "GTAV")
            self.assertEqual(spec["mod"], "gtbikev")
            self.assertTrue(spec["ble_bridge"])

    def test_gtav_bike_swift_quickstart_resolves_and_enables_swift_daemon(self):
        for query in ("gtav-bike-swift", "gtbikev-swift", "gta5-bike-swift"):
            key, spec = hub.resolve_quickstart(query)
            self.assertEqual(key, "gtav-bike-swift")
            self.assertEqual(spec["game"], "GTAV")
            self.assertEqual(spec["mod"], "gtbikevswift")
            self.assertFalse(spec["ble_bridge"])
            self.assertTrue(spec["swift_daemon"])
            self.assertTrue(hub.GAME_MODS["GTAV"]["gtbikevswift"]["swift_daemon"])

    def test_unknown_quickstart_returns_none(self):
        self.assertEqual(hub.resolve_quickstart("nonexistent"), (None, None))

    def test_quickstart_missing_checks_required_mod_files(self):
        _, spec = hub.resolve_quickstart("gtav-bike")
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            missing = hub.quickstart_missing(root, spec)
            self.assertEqual(set(missing), set(spec["requires"]))
            for rel in spec["requires"]:
                p = root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(b"ok")
            self.assertEqual(hub.quickstart_missing(root, spec), [])

    def test_gtav_mod_override_changes_toggle_dinput8_cleanly(self):
        self.assertEqual(
            hub.game_mod_override_changes("GTAV", None),
            [("GTA5.exe", "dinput8", "builtin")],
        )
        self.assertEqual(
            hub.game_mod_override_changes("GTAV", "gtbikev"),
            [("GTA5.exe", "dinput8", "native,builtin")],
        )
        self.assertEqual(
            hub.game_mod_override_changes("GTAV", "gtbikevswift"),
            [("GTA5.exe", "dinput8", "native,builtin")],
        )
        self.assertEqual(hub.game_mod_override_changes("Red Dead Redemption 2", None), [])


if __name__ == "__main__":
    unittest.main()
