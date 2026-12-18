#!/usr/bin/env python3
"""Unit tests for scripts/signconfig.py."""

import configparser
import hashlib
import importlib.util
import os
import tempfile
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SIGNCONFIG_PATH = os.path.join(REPO_ROOT, "scripts", "signconfig.py")

_SPEC = importlib.util.spec_from_file_location("signconfig", SIGNCONFIG_PATH)
signconfig = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(signconfig)

KEY_ID_A = "04fc989a44449ce3c32edd61bfc5ddd0"
KEY_ID_B = "6cfcff1ebe78cea4230cb02d3ac42c4e"
SAMPLE_PEM = (
    "-----BEGIN EC PRIVATE KEY-----\n"
    "MHcCAQEEIIP54p1G0UgCleLObh07Gxq0S0Iz22OQpkUj8S1AzXB9oAoGCCqGSM49\n"
    "-----END EC PRIVATE KEY-----"
)
SAMPLE_PGP = (
    "-----BEGIN PGP PRIVATE KEY BLOCK-----\n"
    "Version: GnuPG v2\n"
    "\n"
    "mQGNBFX4kxkBDACcTUVUl6zbn4r9tDap0\n"
    "-----END PGP PRIVATE KEY BLOCK-----"
)


class SignConfigTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmpdir = self._tmp.name

    def tearDown(self):
        self._tmp.cleanup()

    def write_ini(self, content):
        path = os.path.join(self.tmpdir, "config.ini")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(content)
        return path

    def test_eof_without_trailing_newline(self):
        # Old sed-based iniget() dropped options at EOF without a trailing newline.
        ini_text = (
            "[branch main]\n"
            "name = main\n"
            "apk_key = -----BEGIN EC PRIVATE KEY-----\n"
            "\tAAAA\n"
            "\t-----END EC PRIVATE KEY-----"
        )
        self.assertFalse(ini_text.endswith("\n"))
        cfg = signconfig.load_signing_config(self.write_ini(ini_text), branch="main")
        self.assertTrue(cfg["apk_enabled"])
        self.assertIn("-----END EC PRIVATE KEY-----", cfg["apk_key"])

    def test_adjacent_branches_both_orderings_no_section_bleed(self):
        branch_main = (
            "[branch main]\n"
            "name = main\n"
            "apk_sign_cmd = /usr/local/bin/openwrt-apk-signer\n"
            "apk_keys_dir = /config/apk-keys/main\n"
            f"apk_key_ids = {KEY_ID_A}\n"
            "gpg_keyid = E2D317B7649F3433A7AEB3E16F7EF4547F3C46E9\n"
            "gpg_sign_cmd = /usr/local/bin/openwrt-signer\n"
        )
        branch_2512 = (
            "[branch openwrt-25.12]\n"
            "name = openwrt-25.12\n"
            "apk_key = -----BEGIN EC PRIVATE KEY-----\n"
            "\tBBBB\n"
            "\t-----END EC PRIVATE KEY-----\n"
            "# comment line\n"
            "; semicolon comment\n"
            "gpg_key = -----BEGIN PGP PRIVATE KEY BLOCK-----\n"
            "\tVersion: GnuPG v2\n"
            "\n"
            "\tCCCC\n"
            "\t-----END PGP PRIVATE KEY BLOCK-----\n"
        )

        for combined in (
            branch_main + "\n" + branch_2512,
            branch_2512 + "\n" + branch_main,
        ):
            path = self.write_ini(combined)
            cfg_main = signconfig.load_signing_config(path, branch="main")
            cfg_2512 = signconfig.load_signing_config(path, branch="openwrt-25.12")

            self.assertEqual(cfg_main["apk_key"], "")
            self.assertEqual(
                cfg_main["apk_sign_cmd"], "/usr/local/bin/openwrt-apk-signer"
            )
            self.assertEqual(cfg_main["apk_key_ids"], [KEY_ID_A])
            self.assertEqual(cfg_main["gpg_key"], "")
            self.assertEqual(cfg_main["gpg_sign_cmd"], "/usr/local/bin/openwrt-signer")

            self.assertIn("BBBB", cfg_2512["apk_key"])
            self.assertEqual(cfg_2512["apk_sign_cmd"], "")
            self.assertEqual(cfg_2512["apk_keys_dir"], "")
            self.assertEqual(cfg_2512["apk_key_ids"], [])
            self.assertEqual(cfg_2512["gpg_keyid"], "")
            self.assertEqual(cfg_2512["gpg_sign_cmd"], "")
            self.assertIn("BEGIN PGP PRIVATE KEY BLOCK", cfg_2512["gpg_key"])

    def test_branch_without_explicit_name_option_fallback(self):
        path = self.write_ini(
            "[branch main]\n"
            "apk_key = -----BEGIN EC PRIVATE KEY-----\n"
            "\tDATA\n"
            "\t-----END EC PRIVATE KEY-----\n"
        )
        cfg = signconfig.load_signing_config(path, branch="main")
        self.assertTrue(cfg["apk_enabled"])

    def test_unknown_branch_rejected(self):
        path = self.write_ini("[branch main]\nname = main\n")
        with self.assertRaises(ValueError):
            signconfig.load_signing_config(path, branch="openwrt-99.99")

    def test_duplicate_options_and_sections_rejected(self):
        dup_opt = self.write_ini(
            "[branch main]\nname = main\napk_key = a\napk_key = b\n"
        )
        with self.assertRaises(configparser.DuplicateOptionError):
            signconfig.load_signing_config(dup_opt, branch="main")

        dup_sec = self.write_ini(
            "[branch main]\nname = main\n\n[branch main]\nname = main\n"
        )
        with self.assertRaises(configparser.DuplicateSectionError):
            signconfig.load_signing_config(dup_sec, branch="main")

    def test_incomplete_external_apk_rejected_phase1_and_phase2(self):
        subsets = [
            {"sign_cmd": "/bin/true"},
            {"keys_dir": "/tmp/keys"},
            {"key_ids": KEY_ID_A},
            {"signer_sock": "/run/signer/signer.sock"},
            {"sign_cmd": "/bin/true", "keys_dir": "/tmp/keys"},
            {"sign_cmd": "/bin/true", "key_ids": KEY_ID_A},
            {"keys_dir": "/tmp/keys", "key_ids": KEY_ID_A},
            {"sign_cmd": "/bin/true", "signer_sock": "/run/signer/signer.sock"},
        ]
        for sub in subsets:
            # Phase 1
            p1_lines = ["[branch main]", "name = main"]
            for k, v in sub.items():
                p1_lines.append(f"apk_{k} = {v}")
            p1_path = self.write_ini("\n".join(p1_lines) + "\n")
            with self.assertRaises(ValueError, msg=f"phase1 subset {sub}"):
                signconfig.load_signing_config(p1_path, branch="main")

            # Phase 2
            p2_lines = ["[apk]"]
            for k, v in sub.items():
                p2_lines.append(f"{k} = {v}")
            p2_path = self.write_ini("\n".join(p2_lines) + "\n")
            with self.assertRaises(ValueError, msg=f"phase2 subset {sub}"):
                signconfig.load_signing_config(p2_path)

    def test_invalid_and_duplicate_apk_key_ids_rejected(self):
        for bad in ("not-hex", "04fc989a", f"{KEY_ID_A}, {KEY_ID_A.upper()}", "z" * 32):
            path = self.write_ini(
                "[branch main]\n"
                "name = main\n"
                "apk_sign_cmd = /usr/local/bin/openwrt-apk-signer\n"
                "apk_keys_dir = /config/apk-keys/main\n"
                f"apk_key_ids = {bad}\n"
            )
            with self.assertRaises(ValueError, msg=f"bad key_ids {bad!r}"):
                signconfig.load_signing_config(path, branch="main")

    def test_dual_signing_config_accepted_phase1_and_phase2(self):
        p1 = self.write_ini(
            "[branch main]\n"
            "name = main\n"
            "apk_key = -----BEGIN EC PRIVATE KEY-----\n"
            "\tAAAA\n"
            "\t-----END EC PRIVATE KEY-----\n"
            "apk_sign_cmd = /usr/local/bin/openwrt-apk-signer\n"
            "apk_keys_dir = /config/apk-keys/main\n"
            f"apk_key_ids = {KEY_ID_B.upper()}, {KEY_ID_A}\n"
        )
        cfg1 = signconfig.load_signing_config(p1, branch="main")
        self.assertTrue(cfg1["apk_enabled"])
        self.assertEqual(cfg1["apk_key_ids"], sorted([KEY_ID_A, KEY_ID_B]))
        self.assertIn("AAAA", cfg1["apk_key"])

        p2 = self.write_ini(
            "[apk]\n"
            "key = -----BEGIN EC PRIVATE KEY-----\n"
            "\tAAAA\n"
            "\t-----END EC PRIVATE KEY-----\n"
            "sign_cmd = /usr/local/bin/openwrt-apk-signer\n"
            "keys_dir = /config/apk-keys/main\n"
            f"key_ids = {KEY_ID_A}\n\t{KEY_ID_B}\n"
        )
        cfg2 = signconfig.load_signing_config(p2)
        self.assertTrue(cfg2["apk_enabled"])
        self.assertEqual(cfg2["apk_key_ids"], sorted([KEY_ID_A, KEY_ID_B]))

    def test_incomplete_or_conflicting_gpg_config_rejected(self):
        cases = [
            "[gpg]\nsign_cmd = /usr/local/bin/openwrt-signer\n",
            "[gpg]\nsigner_sock = /run/signer/signer.sock\n",
            "[gpg]\nkeyid = DEADBEEF\nsigner_sock = /run/signer/signer.sock\n",
            (
                "[gpg]\n"
                "key = -----BEGIN PGP PRIVATE KEY BLOCK-----\n"
                "\tx\n"
                "\t-----END PGP PRIVATE KEY BLOCK-----\n"
                "keyid = DEADBEEF\n"
                "sign_cmd = /usr/local/bin/openwrt-signer\n"
            ),
            "[gpg]\nkey = not-a-pgp-key\n",
        ]
        for content in cases:
            with self.assertRaises(ValueError, msg=content):
                signconfig.load_signing_config(self.write_ini(content))

    def test_explicitly_empty_external_signing_options_rejected(self):
        # B3: explicitly present but empty external options must fail closed,
        # even when legacy PEM or hardware GPG keyid is also configured.
        p1_cases = [
            "[branch main]\nname = main\napk_sign_cmd =\n",
            "[branch main]\nname = main\napk_keys_dir =\n",
            "[branch main]\nname = main\napk_key_ids =\n",
            "[branch main]\nname = main\napk_signer_sock =\n",
            (
                "[branch main]\nname = main\n"
                "apk_key = -----BEGIN EC PRIVATE KEY-----\n\tA\n\t-----END EC PRIVATE KEY-----\n"
                "apk_sign_cmd =\n"
            ),
            (
                "[branch main]\nname = main\n"
                "apk_sign_cmd = /usr/local/bin/openwrt-apk-signer\n"
                "apk_keys_dir = /config/apk-keys/main\n"
                f"apk_key_ids = {KEY_ID_A}\n"
                "apk_signer_sock =\n"
            ),
            "[branch main]\nname = main\ngpg_keyid = DEADBEEF\ngpg_sign_cmd =\n",
            (
                "[branch main]\nname = main\n"
                "gpg_keyid = DEADBEEF\n"
                "gpg_sign_cmd = /usr/local/bin/openwrt-signer\n"
                "gpg_signer_sock =\n"
            ),
        ]
        for content in p1_cases:
            with self.assertRaises(ValueError, msg=f"phase1 empty opt:\n{content}"):
                signconfig.load_signing_config(self.write_ini(content), branch="main")

        p2_cases = [
            "[apk]\nsign_cmd =\n",
            (
                "[apk]\n"
                "key = -----BEGIN EC PRIVATE KEY-----\n\tA\n\t-----END EC PRIVATE KEY-----\n"
                "sign_cmd =\n"
            ),
            (
                "[apk]\n"
                "sign_cmd = /usr/local/bin/openwrt-apk-signer\n"
                "keys_dir = /config/apk-keys/main\n"
                f"key_ids = {KEY_ID_A}\n"
                "signer_sock =\n"
            ),
            "[gpg]\nkeyid = DEADBEEF\nsign_cmd =\n",
            (
                "[gpg]\n"
                "keyid = DEADBEEF\n"
                "sign_cmd = /usr/local/bin/openwrt-signer\n"
                "signer_sock =\n"
            ),
        ]
        for content in p2_cases:
            with self.assertRaises(ValueError, msg=f"phase2 empty opt:\n{content}"):
                signconfig.load_signing_config(self.write_ini(content))

    def test_gpg_passphrase_percent_not_interpolated(self):
        # B2: literal %, %%, and %(var)s in passphrases must work without
        # interpolation errors in both signconfig.load_signing_config() and
        # default-interpolation ConfigParser() (as used by master.cfg).
        for secret in ("p%ass", "p%%ass", "pre%(missing)spost"):
            p1_text = (
                "[branch main]\n"
                "name = main\n"
                "gpg_key = -----BEGIN PGP PRIVATE KEY BLOCK-----\n"
                "\tBODY\n"
                "\t-----END PGP PRIVATE KEY BLOCK-----\n"
                f"gpg_passphrase = {secret}\n"
            )
            cfg1 = signconfig.load_signing_config(
                self.write_ini(p1_text), branch="main"
            )
            self.assertEqual(cfg1["gpg_passphrase"], secret)

            default_ini1 = configparser.ConfigParser()
            default_ini1.read_string(p1_text)
            cfg1_master = signconfig.parse_branch_section(default_ini1["branch main"])
            self.assertEqual(cfg1_master["gpg_passphrase"], secret)

            p2_text = (
                "[gpg]\n"
                "key = -----BEGIN PGP PRIVATE KEY BLOCK-----\n"
                "\tBODY\n"
                "\t-----END PGP PRIVATE KEY BLOCK-----\n"
                f"passphrase = {secret}\n"
            )
            cfg2 = signconfig.load_signing_config(self.write_ini(p2_text))
            self.assertEqual(cfg2["gpg_passphrase"], secret)

            default_ini2 = configparser.ConfigParser()
            default_ini2.read_string(p2_text)
            cfg2_master = signconfig.parse_phase2_ini(default_ini2)
            self.assertEqual(cfg2_master["gpg_passphrase"], secret)

    def test_extract_usign_key_id(self):
        import base64

        raw = b"Ed" + b"\x00" * 30 + bytes.fromhex("0123456789abcdef") + b"\x11" * 64
        encoded = base64.b64encode(raw).decode("ascii")
        self.assertEqual(signconfig.extract_usign_key_id(encoded), "0123456789abcdef")

        with self.assertRaises(ValueError):
            signconfig.extract_usign_key_id(base64.b64encode(b"too-short").decode())

    def test_snapshot_apk_keys_validation(self):
        src = os.path.join(self.tmpdir, "src_keys")
        dst = os.path.join(self.tmpdir, "dst_keys")
        os.mkdir(src)

        # Empty dir rejected
        with self.assertRaises(ValueError):
            signconfig.snapshot_apk_keys(src, dst)

        # Valid regular file copied
        with open(os.path.join(src, "a.pub"), "wb") as fh:
            fh.write(b"pubkey-a\n")
        count = signconfig.snapshot_apk_keys(src, dst)
        self.assertEqual(count, 1)
        with open(os.path.join(dst, "a.pub"), "rb") as fh:
            self.assertEqual(fh.read(), b"pubkey-a\n")

        # Symlink inside src_dir rejected
        dst2 = os.path.join(self.tmpdir, "dst_keys2")
        os.symlink(os.path.join(src, "a.pub"), os.path.join(src, "link.pub"))
        with self.assertRaises(ValueError):
            signconfig.snapshot_apk_keys(src, dst2)
        os.unlink(os.path.join(src, "link.pub"))

        # Subdirectory inside src_dir rejected
        dst3 = os.path.join(self.tmpdir, "dst_keys3")
        os.mkdir(os.path.join(src, "sub"))
        with self.assertRaises(ValueError):
            signconfig.snapshot_apk_keys(src, dst3)
        os.rmdir(os.path.join(src, "sub"))

        # Symlink as src_dir itself rejected (even with trailing slash)
        src_link = os.path.join(self.tmpdir, "src_link")
        os.symlink(src, src_link)
        with self.assertRaises(ValueError):
            signconfig.snapshot_apk_keys(
                src_link + "/", os.path.join(self.tmpdir, "dst4")
            )

    def test_verify_listed_keys(self):
        listing = f"a.pub\t{KEY_ID_A}\nb.pub\t{KEY_ID_B}\n"
        signconfig.verify_listed_keys(listing, 2, [KEY_ID_B, KEY_ID_A])

        # Count mismatch (malformed file silently skipped by apk)
        with self.assertRaises(ValueError):
            signconfig.verify_listed_keys(f"a.pub\t{KEY_ID_A}\n", 2, [KEY_ID_A])

        # Extra unexpected key
        with self.assertRaises(ValueError):
            signconfig.verify_listed_keys(listing, 2, [KEY_ID_A])

        # Duplicate key ID across two files
        with self.assertRaises(ValueError):
            signconfig.verify_listed_keys(
                f"a.pub\t{KEY_ID_A}\nb.pub\t{KEY_ID_A}\n", 2, [KEY_ID_A]
            )

    def test_update_sha256sums_preserves_archived_kmods_and_fails_missing(self):
        work = os.path.join(self.tmpdir, "sums")
        os.makedirs(os.path.join(work, "packages"))
        os.makedirs(os.path.join(work, "kmods", "6.6.1"))

        pkg_adb = os.path.join(work, "packages", "packages.adb")
        kmod_adb = os.path.join(work, "kmods", "6.6.1", "packages.adb")
        with open(pkg_adb, "wb") as fh:
            fh.write(b"signed-pkg-index")
        with open(kmod_adb, "wb") as fh:
            fh.write(b"signed-kmod-index")

        old_zero = "0" * 64
        archived_hash = "a" * 64
        other_hash = "b" * 64
        sums_path = os.path.join(work, "sha256sums")
        with open(sums_path, "w", encoding="utf-8") as fh:
            fh.write(
                f"{other_hash} *openwrt-image.bin\n"
                f"{old_zero} *packages/packages.adb\n"
                f"{old_zero} *kmods/6.6.1/packages.adb\n"
                f"{archived_hash} *kmods/6.1.0-old/packages.adb\n"
            )

        signconfig.update_sha256sums(sums_path)

        with open(sums_path, "r", encoding="utf-8") as fh:
            lines = fh.read().splitlines()

        expected_pkg = hashlib.sha256(b"signed-pkg-index").hexdigest()
        expected_kmod = hashlib.sha256(b"signed-kmod-index").hexdigest()
        self.assertEqual(
            lines,
            [
                f"{other_hash} *openwrt-image.bin",
                f"{expected_pkg} *packages/packages.adb",
                f"{expected_kmod} *kmods/6.6.1/packages.adb",
                f"{archived_hash} *kmods/6.1.0-old/packages.adb",
            ],
        )

        # Missing non-kmods packages.adb must fail closed and preserve file
        with open(sums_path, "w", encoding="utf-8") as fh:
            fh.write(f"{old_zero} *packages/missing/packages.adb\n")
        with self.assertRaises(ValueError):
            signconfig.update_sha256sums(sums_path)

        # Path traversal rejected
        with open(sums_path, "w", encoding="utf-8") as fh:
            fh.write(f"{old_zero} *../packages.adb\n")
        with self.assertRaises(ValueError):
            signconfig.update_sha256sums(sums_path)

        # B4: malformed sha256sums entries referencing packages.adb must fail closed
        for bad_line in (
            "broken *packages.adb\n",
            "broken *packages/packages.adb\n",
            "deadbeef  kmods/6.6.1/packages.adb\n",
        ):
            with open(sums_path, "w", encoding="utf-8") as fh:
                fh.write(bad_line)
            with self.assertRaises(
                ValueError, msg=f"bad sha256sums line: {bad_line!r}"
            ):
                signconfig.update_sha256sums(sums_path)
            with open(sums_path, "r", encoding="utf-8") as fh:
                self.assertEqual(fh.read(), bad_line)


if __name__ == "__main__":
    unittest.main()
