#!/usr/bin/env python3
"""Shared INI signing-configuration loader and fail-closed helpers.

Used by phase1/master.cfg, phase2/master.cfg, and scripts/signall.sh so all
three share identical configparser.ConfigParser semantics and strict
validation rules.
"""

import argparse
import base64
import configparser
import hashlib
import os
import posixpath
import re
import stat
import sys

APK_KEY_ID_RE = re.compile(r"^[0-9a-fA-F]{32}$")
SHA256_LINE_RE = re.compile(r"^([0-9a-fA-F]{64}) ([ *])(.+)$")
PACKAGES_ADB_REF_RE = re.compile(r"(?:^|[\s*/])packages\.adb(?:\s|$)")


def load_ini(config_path):
    """Load an INI file with strict ConfigParser semantics and no interpolation."""
    ini = configparser.ConfigParser(strict=True, interpolation=None)
    with open(config_path, "r", encoding="utf-8") as fh:
        ini.read_file(fh, source=config_path)
    return ini


def _read_option(mapping, key, *, strip=True):
    """Read an option with interpolation explicitly disabled, returning (present, value)."""
    if isinstance(mapping, configparser.SectionProxy):
        present = mapping.parser.has_option(mapping.name, key)
        if not present:
            return False, ""
        val = mapping.parser.get(mapping.name, key, raw=True)
    else:
        present = key in mapping
        if not present or mapping[key] is None:
            return present, ""
        val = mapping[key]

    return True, val.strip() if strip else val


def parse_apk_key_ids(raw_value, context):
    """Parse and validate a list of 32-hex APK key IDs."""
    tokens = [tok for tok in re.split(r"[\s,]+", raw_value.strip()) if tok]
    ids = []
    seen = set()
    for tok in tokens:
        if not APK_KEY_ID_RE.match(tok):
            raise ValueError(
                f"{context}: invalid APK key ID {tok!r} (expected 32 hex characters)"
            )
        norm = tok.lower()
        if norm in seen:
            raise ValueError(f"{context}: duplicate APK key ID {norm!r}")
        seen.add(norm)
        ids.append(norm)
    return sorted(ids)


def extract_usign_key_id(usign_key):
    """Extract the 16-hex key ID from a base64-encoded usign/signify secret key."""
    try:
        raw = base64.b64decode(usign_key.strip(), validate=False)
    except Exception as exc:
        raise ValueError("invalid usign key encoding") from exc
    if len(raw) < 40:
        raise ValueError("invalid usign key length")
    return raw[32:40].hex()


def _validate_and_build(
    context,
    *,
    apk_key,
    apk_sign_cmd_opt,
    apk_keys_dir_opt,
    apk_key_ids_opt,
    apk_signer_sock_opt,
    gpg_key,
    gpg_keyid,
    gpg_passphrase,
    gpg_comment,
    gpg_sign_cmd_opt,
    gpg_signer_sock_opt,
    usign_key,
    usign_comment,
    apk_option_names,
    gpg_option_names,
):
    apk_sign_cmd_present, apk_sign_cmd = apk_sign_cmd_opt
    apk_keys_dir_present, apk_keys_dir = apk_keys_dir_opt
    apk_key_ids_present, apk_key_ids_raw = apk_key_ids_opt
    apk_signer_sock_present, apk_signer_sock = apk_signer_sock_opt

    gpg_sign_cmd_present, gpg_sign_cmd = gpg_sign_cmd_opt
    gpg_signer_sock_present, gpg_signer_sock = gpg_signer_sock_opt

    apk_key_ids = parse_apk_key_ids(apk_key_ids_raw, context)

    ext_apk_fields = {
        apk_option_names["sign_cmd"]: apk_sign_cmd,
        apk_option_names["keys_dir"]: apk_keys_dir,
        apk_option_names["key_ids"]: apk_key_ids,
    }
    any_ext_apk = (
        apk_sign_cmd_present
        or apk_keys_dir_present
        or apk_key_ids_present
        or apk_signer_sock_present
    )
    if any_ext_apk:
        missing = [name for name, val in ext_apk_fields.items() if not val]
        if missing:
            raise ValueError(
                f"{context}: incomplete or empty external APK signing configuration; "
                f"missing {', '.join(missing)}"
            )
        if apk_signer_sock_present and not apk_signer_sock:
            raise ValueError(
                f"{context}: {apk_option_names['signer_sock']} must not be empty when set"
            )

    if gpg_signer_sock_present and not gpg_signer_sock:
        raise ValueError(
            f"{context}: {gpg_option_names['signer_sock']} must not be empty when set"
        )
    if gpg_sign_cmd_present and not gpg_sign_cmd:
        raise ValueError(
            f"{context}: {gpg_option_names['sign_cmd']} must not be empty when set"
        )
    if gpg_signer_sock_present and not gpg_sign_cmd:
        raise ValueError(
            f"{context}: {gpg_option_names['signer_sock']} requires "
            f"{gpg_option_names['sign_cmd']}"
        )
    if gpg_sign_cmd and not gpg_keyid:
        raise ValueError(
            f"{context}: {gpg_option_names['sign_cmd']} requires "
            f"{gpg_option_names['keyid']}"
        )
    if gpg_sign_cmd and gpg_key:
        raise ValueError(
            f"{context}: {gpg_option_names['sign_cmd']} cannot be combined with "
            f"software {gpg_option_names['key']}"
        )
    if gpg_key and not gpg_keyid and "BEGIN PGP PRIVATE KEY BLOCK" not in gpg_key:
        raise ValueError(
            f"{context}: {gpg_option_names['key']} does not contain a "
            f"PGP private key block"
        )

    apk_enabled = bool(apk_key or apk_sign_cmd)
    gpg_enabled = bool(gpg_key or gpg_keyid)
    usign_enabled = bool(usign_key)

    return {
        "apk_key": apk_key,
        "apk_sign_cmd": apk_sign_cmd,
        "apk_keys_dir": apk_keys_dir,
        "apk_key_ids": apk_key_ids,
        "apk_signer_sock": apk_signer_sock,
        "gpg_key": gpg_key,
        "gpg_keyid": gpg_keyid,
        "gpg_passphrase": gpg_passphrase,
        "gpg_comment": gpg_comment,
        "gpg_sign_cmd": gpg_sign_cmd,
        "gpg_signer_sock": gpg_signer_sock,
        "usign_key": usign_key,
        "usign_comment": usign_comment,
        "apk_enabled": apk_enabled,
        "gpg_enabled": gpg_enabled,
        "usign_enabled": usign_enabled,
    }


def parse_branch_section(section, context=None):
    """Parse and validate signing options from a phase1 [branch ...] section."""
    ctx = context or getattr(section, "name", "branch")
    return _validate_and_build(
        ctx,
        apk_key=_read_option(section, "apk_key", strip=True)[1],
        apk_sign_cmd_opt=_read_option(section, "apk_sign_cmd", strip=True),
        apk_keys_dir_opt=_read_option(section, "apk_keys_dir", strip=True),
        apk_key_ids_opt=_read_option(section, "apk_key_ids", strip=True),
        apk_signer_sock_opt=_read_option(section, "apk_signer_sock", strip=True),
        gpg_key=_read_option(section, "gpg_key", strip=True)[1],
        gpg_keyid=_read_option(section, "gpg_keyid", strip=True)[1],
        gpg_passphrase=_read_option(section, "gpg_passphrase", strip=False)[1],
        gpg_comment=_read_option(section, "gpg_comment", strip=False)[1],
        gpg_sign_cmd_opt=_read_option(section, "gpg_sign_cmd", strip=True),
        gpg_signer_sock_opt=_read_option(section, "gpg_signer_sock", strip=True),
        usign_key=_read_option(section, "usign_key", strip=True)[1],
        usign_comment=_read_option(section, "usign_comment", strip=False)[1],
        apk_option_names={
            "sign_cmd": "apk_sign_cmd",
            "keys_dir": "apk_keys_dir",
            "key_ids": "apk_key_ids",
            "signer_sock": "apk_signer_sock",
        },
        gpg_option_names={
            "key": "gpg_key",
            "keyid": "gpg_keyid",
            "sign_cmd": "gpg_sign_cmd",
            "signer_sock": "gpg_signer_sock",
        },
    )


def parse_phase2_ini(ini):
    """Parse and validate signing options from a phase2 ConfigParser instance."""
    apk_sec = ini["apk"] if ini.has_section("apk") else {}
    gpg_sec = ini["gpg"] if ini.has_section("gpg") else {}
    usign_sec = ini["usign"] if ini.has_section("usign") else {}

    return _validate_and_build(
        "phase2",
        apk_key=_read_option(apk_sec, "key", strip=True)[1],
        apk_sign_cmd_opt=_read_option(apk_sec, "sign_cmd", strip=True),
        apk_keys_dir_opt=_read_option(apk_sec, "keys_dir", strip=True),
        apk_key_ids_opt=_read_option(apk_sec, "key_ids", strip=True),
        apk_signer_sock_opt=_read_option(apk_sec, "signer_sock", strip=True),
        gpg_key=_read_option(gpg_sec, "key", strip=True)[1],
        gpg_keyid=_read_option(gpg_sec, "keyid", strip=True)[1],
        gpg_passphrase=_read_option(gpg_sec, "passphrase", strip=False)[1],
        gpg_comment=_read_option(gpg_sec, "comment", strip=False)[1],
        gpg_sign_cmd_opt=_read_option(gpg_sec, "sign_cmd", strip=True),
        gpg_signer_sock_opt=_read_option(gpg_sec, "signer_sock", strip=True),
        usign_key=_read_option(usign_sec, "key", strip=True)[1],
        usign_comment=_read_option(usign_sec, "comment", strip=False)[1],
        apk_option_names={
            "sign_cmd": "[apk] sign_cmd",
            "keys_dir": "[apk] keys_dir",
            "key_ids": "[apk] key_ids",
            "signer_sock": "[apk] signer_sock",
        },
        gpg_option_names={
            "key": "[gpg] key",
            "keyid": "[gpg] keyid",
            "sign_cmd": "[gpg] sign_cmd",
            "signer_sock": "[gpg] signer_sock",
        },
    )


def find_branch_section(ini, branch):
    """Locate the phase1 [branch ...] section for `branch`."""
    matches = []
    for sec_name in ini.sections():
        if not sec_name.startswith("branch "):
            continue
        sec = ini[sec_name]
        explicit_name = _read_option(sec, "name", strip=True)[1]
        if explicit_name == branch:
            matches.append(sec)

    if len(matches) > 1:
        raise ValueError(f"duplicate branch configuration for {branch!r}")
    if len(matches) == 1:
        return matches[0]

    exact_sec = f"branch {branch}"
    if ini.has_section(exact_sec):
        sec = ini[exact_sec]
        explicit_name = _read_option(sec, "name", strip=True)[1]
        if not explicit_name or explicit_name == branch:
            return sec

    raise ValueError(f"branch {branch!r} not found in configuration")


def load_signing_config(config_path, branch=None):
    """Load and validate signing configuration for phase1 (branch) or phase2."""
    ini = load_ini(config_path)
    if branch:
        section = find_branch_section(ini, branch)
        return parse_branch_section(section, context=f"[{section.name}]")
    return parse_phase2_ini(ini)


def snapshot_apk_keys(src_dir, dst_dir):
    """Copy regular files from src_dir to dst_dir without following symlinks.

    Rejects missing/empty directories, symlinks, subdirectories, and any
    non-regular directory entries. Returns the count of regular files copied.
    """
    src_check = src_dir.rstrip("/") or "/"
    try:
        src_st = os.lstat(src_check)
    except OSError as exc:
        raise ValueError(f"apk_keys_dir {src_dir!r} is not accessible: {exc}") from exc

    if stat.S_ISLNK(src_st.st_mode) or not stat.S_ISDIR(src_st.st_mode):
        raise ValueError(f"apk_keys_dir {src_dir!r} must be a real directory")

    os.makedirs(dst_dir, mode=0o700, exist_ok=True)

    dir_fd = os.open(src_check, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        entries = sorted(os.listdir(dir_fd))
        if not entries:
            raise ValueError(f"apk_keys_dir {src_dir!r} is empty")

        count = 0
        for name in entries:
            if name in (".", "..") or "/" in name:
                raise ValueError(f"invalid entry {name!r} in apk_keys_dir")
            try:
                entry_st = os.lstat(name, dir_fd=dir_fd)
            except OSError as exc:
                raise ValueError(
                    f"failed to stat {name!r} in apk_keys_dir: {exc}"
                ) from exc

            if stat.S_ISLNK(entry_st.st_mode):
                raise ValueError(
                    f"symlink {name!r} is not allowed in apk_keys_dir {src_dir!r}"
                )
            if not stat.S_ISREG(entry_st.st_mode):
                raise ValueError(
                    f"non-regular entry {name!r} is not allowed in "
                    f"apk_keys_dir {src_dir!r}"
                )

            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dir_fd)
            try:
                fd_st = os.fstat(fd)
                if not stat.S_ISREG(fd_st.st_mode):
                    raise ValueError(
                        f"entry {name!r} changed to non-regular file during snapshot"
                    )
                with os.fdopen(fd, "rb") as src_fh:
                    fd = -1
                    data = src_fh.read()
            finally:
                if fd >= 0:
                    os.close(fd)

            dst_path = os.path.join(dst_dir, name)
            dst_fd = os.open(dst_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            try:
                with os.fdopen(dst_fd, "wb") as dst_fh:
                    dst_fd = -1
                    dst_fh.write(data)
            finally:
                if dst_fd >= 0:
                    os.close(dst_fd)
            count += 1
    finally:
        os.close(dir_fd)

    return count


def verify_listed_keys(list_keys_output, expected_file_count, expected_key_ids):
    """Validate `apk adbsign --list-keys` output against snapshot and config."""
    lines = [line for line in list_keys_output.splitlines() if line.strip()]
    if len(lines) != expected_file_count:
        raise ValueError(
            f"apk --list-keys loaded {len(lines)} key(s) from snapshot containing "
            f"{expected_file_count} file(s); refusing malformed or skipped key file"
        )

    listed_ids = []
    seen = set()
    for line in lines:
        parts = line.split("\t")
        if len(parts) != 2:
            raise ValueError(f"unexpected apk --list-keys output line: {line!r}")
        filename, key_id = parts[0], parts[1].strip()
        if not APK_KEY_ID_RE.match(key_id):
            raise ValueError(
                f"invalid key ID {key_id!r} for {filename!r} in apk --list-keys output"
            )
        norm = key_id.lower()
        if norm in seen:
            raise ValueError(
                f"duplicate key ID {norm!r} in apk_keys_dir (file {filename!r})"
            )
        seen.add(norm)
        listed_ids.append(norm)

    listed_sorted = sorted(listed_ids)
    expected_sorted = sorted(k.lower() for k in expected_key_ids)
    if listed_sorted != expected_sorted:
        raise ValueError(
            f"apk_keys_dir key IDs {listed_sorted} do not match configured "
            f"apk_key_ids {expected_sorted}"
        )


def update_sha256sums(sha256sums_path):
    """Recompute sha256sums entries for signed packages.adb files in place."""
    base_dir = os.path.dirname(os.path.abspath(sha256sums_path))
    with open(sha256sums_path, "r", encoding="utf-8") as fh:
        orig_lines = fh.readlines()

    new_lines = []
    changed = False

    for lineno, raw_line in enumerate(orig_lines, 1):
        if raw_line.endswith("\r\n"):
            line_ending = "\r\n"
        elif raw_line.endswith("\n"):
            line_ending = "\n"
        else:
            line_ending = ""
        stripped = raw_line.rstrip("\r\n")
        match = SHA256_LINE_RE.match(stripped)
        if not match:
            if PACKAGES_ADB_REF_RE.search(stripped):
                raise ValueError(
                    f"{sha256sums_path}:{lineno}: malformed sha256sums entry "
                    f"referencing packages.adb"
                )
            new_lines.append(raw_line)
            continue

        _old_hash, marker, filename = match.groups()
        if filename.startswith("/"):
            raise ValueError(
                f"{sha256sums_path}:{lineno}: absolute path not allowed: {filename!r}"
            )
        norm = posixpath.normpath(filename)
        if norm == ".." or norm.startswith("../"):
            raise ValueError(
                f"{sha256sums_path}:{lineno}: path traversal not allowed: {filename!r}"
            )

        if posixpath.basename(norm) != "packages.adb":
            new_lines.append(raw_line)
            continue

        target_path = os.path.join(base_dir, norm)
        if not os.path.lexists(target_path):
            # Preserve existing exception: archived kmods/* entries already signed
            # in previous builds are intentionally absent from the signing tarball.
            if norm.startswith("kmods/"):
                new_lines.append(raw_line)
                continue
            raise ValueError(
                f"{sha256sums_path}:{lineno}: referenced packages.adb missing: {filename!r}"
            )

        try:
            fd = os.open(target_path, os.O_RDONLY | os.O_NOFOLLOW)
        except OSError as exc:
            raise ValueError(
                f"{sha256sums_path}:{lineno}: cannot open {filename!r}: {exc}"
            ) from exc

        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode):
                raise ValueError(
                    f"{sha256sums_path}:{lineno}: {filename!r} is not a regular file"
                )
            hasher = hashlib.sha256()
            with os.fdopen(fd, "rb") as target_fh:
                fd = -1
                while True:
                    chunk = target_fh.read(65536)
                    if not chunk:
                        break
                    hasher.update(chunk)
        finally:
            if fd >= 0:
                os.close(fd)

        updated_line = f"{hasher.hexdigest()} {marker}{filename}{line_ending}"
        if updated_line != raw_line:
            changed = True
        new_lines.append(updated_line)

    if changed:
        tmp_path = f"{sha256sums_path}.tmp.{os.getpid()}"
        try:
            with open(tmp_path, "w", encoding="utf-8") as out_fh:
                out_fh.writelines(new_lines)
            os.replace(tmp_path, sha256sums_path)
        except Exception:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            raise


def _emit_nul(cfg):
    items = [
        ("GPGKEY", cfg["gpg_key"]),
        ("GPGKEYID", cfg["gpg_keyid"]),
        ("GPGPASS", cfg["gpg_passphrase"]),
        ("GPGCOMMENT", cfg["gpg_comment"]),
        ("GPGSIGNCMD", cfg["gpg_sign_cmd"]),
        ("GPGSIGNERSOCK", cfg["gpg_signer_sock"]),
        ("USIGNKEY", cfg["usign_key"]),
        ("USIGNCOMMENT", cfg["usign_comment"]),
        ("APKSIGNKEY", cfg["apk_key"]),
        ("APKSIGNCMD", cfg["apk_sign_cmd"]),
        ("APKKEYSDIR", cfg["apk_keys_dir"]),
        ("APKKEYIDS", "\n".join(cfg["apk_key_ids"])),
        ("APKSIGNERSOCK", cfg["apk_signer_sock"]),
    ]
    out = sys.stdout.buffer
    for key, val in items:
        if "\0" in val:
            raise ValueError(f"NUL byte not allowed in configuration option {key}")
        out.write(key.encode("utf-8"))
        out.write(b"\0")
        out.write(val.encode("utf-8"))
        out.write(b"\0")
    out.flush()


def main(argv=None):
    parser = argparse.ArgumentParser(description="OpenWrt buildbot signing helper")
    parser.add_argument("--config", help="Path to config.ini")
    parser.add_argument("--branch", default=None, help="Phase 1 branch name")
    parser.add_argument(
        "--nul",
        action="store_true",
        help="Emit NUL-delimited KEY/VALUE pairs for shell consumption",
    )
    parser.add_argument(
        "--snapshot-keys",
        nargs=2,
        metavar=("SRC_DIR", "DST_DIR"),
        help="Snapshot regular files from SRC_DIR into DST_DIR and print file count",
    )
    parser.add_argument(
        "--verify-listed-keys",
        nargs=2,
        metavar=("LIST_FILE", "EXPECTED_COUNT"),
        help="Verify apk adbsign --list-keys output against EXPECTED_COUNT and --expected-ids",
    )
    parser.add_argument(
        "--expected-ids",
        default="",
        help="Comma/newline-separated expected 32-hex APK key IDs",
    )
    parser.add_argument(
        "--update-sha256sums",
        metavar="PATH",
        help="Update packages.adb entries in sha256sums fail-closed",
    )
    parser.add_argument(
        "--extract-usign-id",
        action="store_true",
        help="Read base64 usign secret key from stdin and print its 16-hex key ID",
    )
    args = parser.parse_args(argv)

    try:
        if args.extract_usign_id:
            print(extract_usign_key_id(sys.stdin.read()))
            return 0
        if args.snapshot_keys:
            count = snapshot_apk_keys(args.snapshot_keys[0], args.snapshot_keys[1])
            print(count)
            return 0
        if args.verify_listed_keys:
            list_file, count_str = args.verify_listed_keys
            expected_count = int(count_str)
            expected_ids = parse_apk_key_ids(args.expected_ids, "expected_ids")
            with open(list_file, "r", encoding="utf-8") as fh:
                content = fh.read()
            verify_listed_keys(content, expected_count, expected_ids)
            return 0
        if args.update_sha256sums:
            update_sha256sums(args.update_sha256sums)
            return 0
        if args.config:
            cfg = load_signing_config(args.config, branch=args.branch)
            if args.nul:
                _emit_nul(cfg)
            return 0
        parser.error(
            "one of --config, --snapshot-keys, --verify-listed-keys, "
            "--update-sha256sums, or --extract-usign-id is required"
        )
    except Exception as exc:
        print(f"signconfig.py: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
