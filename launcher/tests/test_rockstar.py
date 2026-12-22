#!/usr/bin/env python3
"""Tests for the Rockstar launcher's sessions: the pad device they get, and what `hub` leaves out of activation."""

import importlib.machinery
import os
import tempfile
import unittest
from pathlib import Path

hub = importlib.machinery.SourceFileLoader("hub", os.path.join(os.path.dirname(__file__), "..", "hub")).load_module()

MAPPED = {"054C/05C4": 0, "054C/0CE6": 0}   # the prefix as the NFS 2015 recipe leaves it
RAW = {"054C/05C4": 1, "054C/0CE6": 1}
UNSET = {"054C/05C4": None, "054C/0CE6": None}


class PadModeTests(unittest.TestCase):

    def test_a_rockstar_session_gets_the_raw_device(self):
        self.assertEqual(hub.pad_mode_changes("rockstar", MAPPED, None), RAW)
        self.assertEqual(hub.pad_mode_changes("rockstar", UNSET, None), RAW)

    def test_nothing_is_written_when_the_mode_is_already_right(self):
        self.assertEqual(hub.pad_mode_changes("rockstar", RAW, MAPPED), {})
        self.assertEqual(hub.pad_mode_changes("steam", MAPPED, None), {})

    def test_other_launchers_are_left_alone_until_the_hub_has_switched(self):
        self.assertEqual(hub.pad_mode_changes("steam", RAW, None), {})   # raw by the owner's choice, not the hub's

    def test_the_next_session_of_another_launcher_puts_back_what_was_there(self):
        self.assertEqual(hub.pad_mode_changes("steam", RAW, MAPPED), MAPPED)
        self.assertEqual(hub.pad_mode_changes("ea", RAW, UNSET), UNSET)   # None: the value is deleted

    def test_the_values_are_read_from_the_registry_file(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "system.reg").write_text(
                "[System\\\\ControlSet001\\\\Services\\\\winebus] 1790938456\n\"Start\"=dword:00000003\n\n"
                "[System\\\\ControlSet001\\\\Services\\\\winebus\\\\Devices\\\\054C/05C4] 1790938456\n#time=1dd525c5e7cd184\n"
                "\"Hidraw\"=dword:00000001\n\n"
                "[System\\\\ControlSet001\\\\Services\\\\winebus\\\\Devices\\\\054C/0CE6] 1790938456\n#time=1dd525c5e7cd418\n\n"
                "[System\\\\ControlSet001\\\\Services\\\\winehid] 1790938446\n\"Hidraw\"=dword:00000000\n")
            old, hub.PREFIX = hub.PREFIX, Path(d)
            try:
                self.assertEqual(hub.pad_hidraw(), {"054C/05C4": 1, "054C/0CE6": None})
            finally:
                hub.PREFIX = old


class RockstarProcessTests(unittest.TestCase):

    def test_the_launcher_and_its_helpers_are_not_the_game(self):
        rows = [
            (30, "06:00", r"C:\Program Files\Rockstar Games\Launcher\Launcher.exe"),
            (31, "05:50", r"C:\Program Files\Rockstar Games\Social Club\SocialClubHelper.exe --type=renderer"),
            (32, "05:55", r"C:\Program Files\Rockstar Games\Launcher\RockstarService.exe"),
            (40, "02:00", r"C:\Program Files\Rockstar Games\Red Dead Redemption 2\RDR2.exe -fromRGL"),
        ]
        self.assertEqual(hub.activation_candidates(40, rows), [40])


class RockstarSignInTests(unittest.TestCase):

    LOG = ('[2026-11-14 22:32:37.052] [DISPLAY] [Main ] [minmode] Starting up normally.\n'
           '[2026-11-14 22:32:54.364] [DISPLAY] [Main ] [rline_presence] Gamer:"x"[handle=SC 1] SIGNED ONLINE\n')

    READY_LOG = (
        '[2026-12-06 02:57:27.449] [DISPLAY] [Main ] [ui_window_controller] UiWindowController::SetState: WaitForWindow -> Active\n'
        '[2026-12-06 02:57:30.092] [DISPLAY] [Main ] [ui_window_controller] UiWindowController::SetContext: Auth -> MainWindow\n'
        '[2026-12-06 02:57:30.092] [DISPLAY] [Main ] [ui_window_controller] UiWindowController::SetState: Active -> WaitForBrowser\n'
        '[2026-12-06 02:57:30.197] [DISPLAY] [Main ] [rline_presence] Gamer:"x"[handle=SC 1] SIGNED ONLINE\n'
        '[2026-12-06 02:57:30.207] [DISPLAY] [Main ] [ui_window_controller] UiWindowController::SetState: WaitForWindow -> Active\n'
    )

    READY_LOG_111 = (
        '[2026-12-20 02:51:08.224] [DISPLAY] [Main ] [ui_window_controller] UiWindowController SetContext: Invalid -> Auth\n'
        '[2026-12-20 02:51:15.583] [DISPLAY] [Main ] [ui_window_controller] UiWindowController SetContext: Auth -> MainWindow\n'
        '[2026-12-20 02:51:15.583] [DISPLAY] [Main ] [ui_window_controller] UiWindowController SetState: Active -> WaitForBrowser\n'
        '[2026-12-20 02:51:15.690] [DISPLAY] [Main ] [rline_presence] Gamer:"x"[handle=SC 1] SIGNED ONLINE\n'
        '[2026-12-20 02:51:15.701] [DISPLAY] [Main ] [ui_window_controller] UiWindowController SetState: WaitForWindow -> Active\n'
    )

    STUCK_LOG = (
        '[2026-12-06 02:43:33.584] [DISPLAY] [Main ] [ui_window_controller] UiWindowController::SetContext: Auth -> MainWindow\n'
        '[2026-12-06 02:43:33.660] [DISPLAY] [Main ] [rline_presence] Gamer:"x"[handle=SC 1] SIGNED ONLINE\n'
        '[2026-12-06 02:43:33.666] [DISPLAY] [Main ] [ui_window_controller] UiWindowController::SetState: WaitForWindow -> Active\n'
        '[2026-12-06 02:43:36.612] [DISPLAY] [Main ] [ui_window_controller] UiWindowController::SetState: Active -> WaitForBrowser\n'
    )

    def test_a_sign_in_of_this_start_counts(self):
        self.assertTrue(hub.rockstar_online(self.LOG, "2026-11-14 22:32:30"))

    def test_the_previous_sessions_sign_in_does_not(self):
        self.assertFalse(hub.rockstar_online(self.LOG, "2026-11-14 22:40:00"))
        self.assertFalse(hub.rockstar_online("", "2026-11-14 22:40:00"))

    def test_ui_active_requires_signed_online_and_active_main_window(self):
        self.assertTrue(hub.rockstar_ui_active(self.READY_LOG, "2026-12-06 02:57:20"))
        self.assertTrue(hub.rockstar_ui_active(self.READY_LOG_111, "2026-12-20 02:51:00"))
        self.assertFalse(hub.rockstar_ui_active(self.LOG, "2026-11-14 22:32:30"))
        self.assertFalse(hub.rockstar_ui_active(self.STUCK_LOG, "2026-12-06 02:43:20"))
        self.assertFalse(hub.rockstar_ui_active(self.READY_LOG, "2026-12-06 03:00:00"))

    def test_rdr2_display_and_settings_adapter(self):
        xml = (
            '    <screenWidth value="3840" />\n'
            '    <screenHeight value="2160" />\n'
            '    <screenWidthWindowed value="3840" />\n'
            '    <screenHeightWindowed value="2160" />\n'
            '    <refreshRateNumerator value="60000" />\n'
            '    <refreshRateDenominator value="1000" />\n'
        )
        out = hub.update_rdr2_settings_text(xml, 2560, 1440, 120)
        self.assertIn('<screenWidth value="2560"', out)
        self.assertIn('<screenHeight value="1440"', out)
        self.assertIn('<screenWidthWindowed value="2560"', out)
        self.assertIn('<screenHeightWindowed value="1440"', out)
        self.assertIn('<refreshRateNumerator value="120000"', out)
        self.assertEqual(hub.GAME_RETINA_MODE["Red Dead Redemption 2"], "n")
        self.assertEqual(hub.GAME_DISPLAY_ADAPTERS["Red Dead Redemption 2"][0], "rdr2")
        self.assertTrue(hub.GAME_DISPLAY_ADAPTERS["Red Dead Redemption 2"][2])
        if hasattr(hub, "cap_render_size"):
            self.assertEqual(hub.cap_render_size("Red Dead Redemption 2", 3840, 2160), (2560, 1440))

    def test_clear_rockstar_renderer_cache_keeps_cookies(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d) / "drive_c/users/crossover/AppData/Local/Rockstar Games/Social Club/Launcher/Renderer"
            (base / "GrShaderCache").mkdir(parents=True)
            (base / "GrShaderCache/blob").write_text("x")
            (base / "Default/GPUCache").mkdir(parents=True)
            (base / "Default/GPUCache/idx").write_text("y")
            (base / "Default/Cookies").write_text("auth-cookie")
            old, hub.PREFIX = hub.PREFIX, Path(d)
            try:
                hub.clear_rockstar_renderer_cache()
            finally:
                hub.PREFIX = old
            self.assertFalse((base / "GrShaderCache").exists())
            self.assertFalse((base / "Default/GPUCache").exists())
            self.assertTrue((base / "Default/Cookies").is_file())

    def test_ensure_rockstar_socialclub_config_self_heals(self):
        with tempfile.TemporaryDirectory() as d:
            sc = Path(d) / "drive_c/Program Files/Rockstar Games/Social Club"
            sc.mkdir(parents=True)
            old, hub.PREFIX = hub.PREFIX, Path(d)
            try:
                self.assertTrue(hub.ensure_rockstar_socialclub_config())
                self.assertFalse(hub.ensure_rockstar_socialclub_config())
                txt = (sc / "dxmt.conf").read_text()
                self.assertIn("dxgi.customVendorId", txt)
            finally:
                hub.PREFIX = old

    def test_upscaler_env_and_trim_patterns(self):
        with tempfile.TemporaryDirectory() as d:
            fake_dylib = Path(d) / "libMFXSwitchRuntime.dylib"
            fake_dylib.write_bytes(b"")
            old_dylib = hub.OMNISCALE_DYLIB
            hub.OMNISCALE_DYLIB = fake_dylib
            try:
                env = {}
                hub.apply_upscaler_env(env, "fsr4-full-rg")
                self.assertEqual(env["D3DM_ENABLE_METALFX"], "1")
                self.assertEqual(env["MFXSWITCH_BUNDLED_DEFAULT"], "fsr.4.1.1.rg")
                self.assertIn(str(fake_dylib), env["DYLD_INSERT_LIBRARIES"])
                env2 = {}
                hub.apply_upscaler_env(env2, "metalfx")
                self.assertEqual(env2, {"D3DM_ENABLE_METALFX": "1"})
            finally:
                hub.OMNISCALE_DYLIB = old_dylib
        for prov in ("epic", "rockstar", "steam", "ea", "ubisoft"):
            self.assertIn(prov, hub.TRIM_PATTERNS)
            self.assertIn(prov, hub.TRIM_MODE)
        self.assertTrue({"epic", "rockstar", "steam"}.issubset(hub.AUTO_TRIM_PROVIDERS))
        self.assertEqual(hub.TRIM_MODE["steam"], "suspend")
        self.assertEqual(hub.TRIM_MODE["rockstar"], "kill")
        import re
        steam_pat = re.compile(hub.TRIM_PATTERNS["steam"])
        self.assertTrue(steam_pat.search(r"C:\Steam\bin\cef\steamwebhelper.exe"))
        self.assertFalse(steam_pat.search(r"E:\Library\Steam\steam.exe"))
        sample_rows = [
            (10, "Ts", r"E:\Library\Steam\bin\cef\cef.win64\steamwebhelper.exe"),
            (11, "Rs", r"E:\Library\Steam\bin\cef\cef.win64\steamwebhelper.exe --type=renderer"),
            (12, "Ss", r"E:\Library\Steam\steam.exe"),
            (13, "Ss", r"C:\Program Files\Rockstar Games\Launcher\Launcher.exe"),
        ]
        st = hub.trim_helper_states(sample_rows)
        self.assertEqual(st["steam"], (1, 1))
        self.assertEqual(st["rockstar"], (1, 0))

    def test_uma_memory_summary_returns_metrics(self):
        mem = hub.uma_memory_summary()
        self.assertIsNotNone(mem)
        self.assertGreater(mem["total_gb"], 4.0)
        self.assertGreaterEqual(mem["wired_gb"], 0.0)

    def test_discover_skips_social_club_and_finds_gtaiv(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rg = root / "Prefix/drive_c/Program Files/Rockstar Games"
            (rg / "Launcher").mkdir(parents=True)
            (rg / "Social Club").mkdir(parents=True)
            (rg / "Red Dead Redemption 2").mkdir(parents=True)
            (rg / "Red Dead Redemption 2/RDR2.exe").write_bytes(b"")
            gta4 = root / "Library/GTAIV/app/GTA-IV"
            gta4.mkdir(parents=True)
            (gta4 / "GTAIV.exe").write_bytes(b"")
            old_root, old_prefix, old_ubi = hub.ROOT, hub.PREFIX, hub.UBISOFT
            hub.ROOT, hub.PREFIX, hub.UBISOFT = root, root / "Prefix", root / "Library/Ubisoft"
            try:
                r_games = hub.discover_rockstar()
                o_games = hub.discover_other()
            finally:
                hub.ROOT, hub.PREFIX, hub.UBISOFT = old_root, old_prefix, old_ubi
            self.assertEqual([g.name for g in r_games], ["Red Dead Redemption 2"])
            self.assertEqual([g.name for g in o_games], ["Grand Theft Auto IV"])
            self.assertEqual(o_games[0].provider, "direct")
            self.assertEqual(o_games[0].extra.get("user"), "Player")
            self.assertTrue(o_games[0].installed)


if __name__ == "__main__":
    unittest.main()
