#!/bin/sh
#
# Helper for 04-external-signing.t. Runs inside a container from local/master
# to verify apk-tools MR !444 --sign-cmd, openwrt-signer daemon,
# dual-signing key rotation, fail-closed signall.sh behavior, and master.cfg
# enablement/validation gates.

set -eu

verify_index() {
	_idx="$1"
	_keys="$2"
	apk verify --keys-dir "$_keys" "$_idx" > /dev/null
}

make_tampered_index() {
	_src="$1"
	_dst="$2"
	python3 - "$_src" "$_dst" <<'PYTHON'
import sys, zlib
src, dst = sys.argv[1], sys.argv[2]
with open(src, "rb") as fh:
    data = fh.read()
magic = data[:4]
if magic == b"ADB.":
    raw = bytearray(data)
elif magic == b"ADBd":
    raw = bytearray(zlib.decompress(data[4:], -15))
else:
    sys.exit(f"unsupported adb magic {magic!r}")
if raw[:4] != b"ADB.":
    sys.exit("decompressed payload is not ADB")
raw[16] ^= 0xFF
with open(dst, "wb") as fh:
    fh.write(raw)
PYTHON
}

test_adbsign() {
	work_dir="$1"
	mkdir -p "$work_dir"
	cd "$work_dir"

	openssl ecparam -name prime256v1 -genkey -noout -out k1.pem
	openssl ec -in k1.pem -pubout -out k1.pub 2> /dev/null
	openssl ecparam -name prime256v1 -genkey -noout -out k2.pem
	openssl ec -in k2.pem -pubout -out k2.pub 2> /dev/null

	mkdir -p keys1 keys2 keys_both pkgroot/etc
	cp k1.pub keys1/
	cp k2.pub keys2/
	cp k1.pub k2.pub keys_both/
	echo "hello" > pkgroot/etc/hello.txt

	apk mkpkg --info "name:dummy" --info "version:1.0-r0" --info "arch:x86_64" \
		--files pkgroot --output dummy-1.0-r0.apk --sign-key k1.pem > /dev/null
	apk mkndx --allow-untrusted --output idx-deflate.adb --compression deflate dummy-1.0-r0.apk > /dev/null
	apk mkndx --allow-untrusted --output idx-zstd.adb --compression zstd dummy-1.0-r0.apk > /dev/null

	# Local PEM signing supports multiple indexes in one invocation.
	apk adbsign --allow-untrusted --sign-key k1.pem idx-deflate.adb idx-zstd.adb
	verify_index idx-deflate.adb "$work_dir/keys1"
	verify_index idx-zstd.adb "$work_dir/keys1"

	cat > helper-ok-k2.sh <<EOF
#!/bin/sh
set -eu
echo "diagnostic stderr noise that must not corrupt stdout" >&2
exec openssl dgst -sha512 -sign "$work_dir/k2.pem"
EOF
	cat > helper-empty.sh <<'EOF'
#!/bin/sh
exit 0
EOF
	cat > helper-ok-k1.sh <<EOF
#!/bin/sh
set -eu
exec openssl dgst -sha512 -sign "$work_dir/k1.pem"
EOF
	cat > helper-garbage.sh <<'EOF'
#!/bin/sh
printf 'not-a-valid-der-signature'
exit 0
EOF
	cat > helper-fail.sh <<'EOF'
#!/bin/sh
echo "simulated signer error" >&2
exit 42
EOF
	cat > helper-valid-then-fail.sh <<EOF
#!/bin/sh
set -eu
openssl dgst -sha512 -sign "$work_dir/k2.pem"
exit 42
EOF
	cat > helper-huge.sh <<'EOF'
#!/bin/sh
dd if=/dev/zero bs=10000 count=1 2> /dev/null
exit 0
EOF
	cat > helper-nonexec.sh <<'EOF'
#!/bin/sh
exit 0
EOF
	chmod +x helper-ok-k2.sh helper-empty.sh helper-ok-k1.sh \
		helper-garbage.sh helper-fail.sh helper-valid-then-fail.sh helper-huge.sh
	chmod 0644 helper-nonexec.sh

	# Non-executable and missing --sign-cmd must be rejected cleanly.
	if apk adbsign --allow-untrusted --keys-dir "$work_dir/keys2" \
		--sign-cmd "k2.pub:$work_dir/helper-nonexec.sh" idx-deflate.adb 2> /dev/null; then
		echo "FAIL: non-executable --sign-cmd accepted" >&2
		exit 1
	fi
	if apk adbsign --allow-untrusted --keys-dir "$work_dir/keys2" \
		--sign-cmd "k2.pub:$work_dir/no-such-helper.sh" idx-deflate.adb 2> /dev/null; then
		echo "FAIL: missing --sign-cmd accepted" >&2
		exit 1
	fi

	# Empty output for 1 of 2 keys must be rejected (required-key semantics).
	cp idx-deflate.adb partial-two.adb
	orig_sha="$(sha256sum partial-two.adb | awk '{print $1}')"
	if apk adbsign --allow-untrusted --keys-dir "$work_dir/keys_both" \
		--sign-cmd "k1.pub:$work_dir/helper-ok-k1.sh" \
		--sign-cmd "k2.pub:$work_dir/helper-empty.sh" partial-two.adb 2> /dev/null; then
		echo "FAIL: partial empty helper output accepted" >&2
		exit 1
	fi
	test "$(sha256sum partial-two.adb | awk '{print $1}')" = "$orig_sha"

	# B1: deflate & zstd x dual/single x 4 failure modes preserve original byte-for-byte.
	for comp in deflate zstd; do
		src="idx-${comp}.adb"
		for mode in dual single; do
			for helper in helper-empty.sh helper-garbage.sh helper-fail.sh helper-valid-then-fail.sh helper-huge.sh; do
				d="$work_dir/b1-${comp}-${mode}-${helper}"
				mkdir -p "$d"
				cp "$src" "$d/packages.adb"
				orig_sha="$(sha256sum "$d/packages.adb" | awk '{print $1}')"
				rc=0
				if [ "$mode" = "dual" ]; then
					apk adbsign --allow-untrusted --sign-key k1.pem \
						--keys-dir "$work_dir/keys2" \
						--sign-cmd "k2.pub:$work_dir/$helper" \
						"$d/packages.adb" 2> /dev/null || rc=$?
				else
					apk adbsign --allow-untrusted \
						--keys-dir "$work_dir/keys2" \
						--sign-cmd "k2.pub:$work_dir/$helper" \
						"$d/packages.adb" 2> /dev/null || rc=$?
				fi
				test "$rc" -ne 0
				test "$rc" -lt 128
				test "$(sha256sum "$d/packages.adb" | awk '{print $1}')" = "$orig_sha"
				test "$(find "$d" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1
				verify_index "$d/packages.adb" "$work_dir/keys1"
			done
		done

		# Valid dual-sign (with noisy helper stderr) verifies independently under both keys.
		cp "$src" "$work_dir/dual-${comp}.adb"
		apk adbsign --allow-untrusted --sign-key k1.pem \
			--keys-dir "$work_dir/keys2" \
			--sign-cmd "k2.pub:$work_dir/helper-ok-k2.sh" \
			"$work_dir/dual-${comp}.adb" 2> /dev/null
		verify_index "$work_dir/dual-${comp}.adb" "$work_dir/keys1"
		verify_index "$work_dir/dual-${comp}.adb" "$work_dir/keys2"
	done

	# B2a: missing parent directory must fail without segfault.
	rc=0
	apk adbsign --allow-untrusted --sign-key k1.pem "$work_dir/no-such-dir/packages.adb" 2> /dev/null || rc=$?
	test "$rc" -eq 1

	# B2b: mixed batch [valid zstd, missing, malformed, valid deflate]
	mkdir -p "$work_dir/b2"
	cp idx-zstd.adb "$work_dir/b2/first-zstd.adb"
	printf 'not an adb file\n' > "$work_dir/b2/malformed.adb"
	mal_sha="$(sha256sum "$work_dir/b2/malformed.adb" | awk '{print $1}')"
	cp idx-deflate.adb "$work_dir/b2/last-deflate.adb"

	rc=0
	apk adbsign --allow-untrusted --keys-dir "$work_dir/keys2" \
		--sign-cmd "k2.pub:$work_dir/helper-ok-k2.sh" \
		"$work_dir/b2/first-zstd.adb" \
		"$work_dir/b2/does-not-exist.adb" \
		"$work_dir/b2/malformed.adb" \
		"$work_dir/b2/last-deflate.adb" 2> /dev/null || rc=$?
	test "$rc" -eq 2
	test ! -e "$work_dir/b2/does-not-exist.adb"
	test "$(sha256sum "$work_dir/b2/malformed.adb" | awk '{print $1}')" = "$mal_sha"
	verify_index "$work_dir/b2/first-zstd.adb" "$work_dir/keys2"
	verify_index "$work_dir/b2/last-deflate.adb" "$work_dir/keys2"

	orig_hdr_zstd="$(od -An -tx1 -N8 "$work_dir/idx-zstd.adb" | tr -d ' \n')"
	orig_hdr_deflate="$(od -An -tx1 -N8 "$work_dir/idx-deflate.adb" | tr -d ' \n')"
	new_hdr_first="$(od -An -tx1 -N8 "$work_dir/b2/first-zstd.adb" | tr -d ' \n')"
	new_hdr_last="$(od -An -tx1 -N8 "$work_dir/b2/last-deflate.adb" | tr -d ' \n')"
	test "$orig_hdr_zstd" != "$orig_hdr_deflate"
	test "$new_hdr_first" = "$orig_hdr_zstd"
	test "$new_hdr_last" = "$orig_hdr_deflate"

	# --list-keys must list both keys.
	test "$(apk adbsign --keys-dir "$work_dir/keys_both" --list-keys | wc -l)" -eq 2

	echo "adbsign external signing regression suite OK"
}

test_daemon_and_rotation() {
	work_dir="$1"
	mkdir -p "$work_dir"
	cd "$work_dir"

	# Verify socket isolation: no host gpg-agent socket present in container.
	test ! -S /home/buildbot/.gnupg/S.gpg-agent

	# Generate old (legacy PEM) and new (daemon-backed) P-256 keys.
	openssl ecparam -name prime256v1 -genkey -noout -out old.pem
	openssl ec -in old.pem -pubout -out old.pub 2> /dev/null
	openssl ecparam -name prime256v1 -genkey -noout -out new.pem
	openssl ec -in new.pem -pubout -out new.pub 2> /dev/null

	mkdir -p keys_old keys_new keys_both
	cp old.pub keys_old/old.pub
	cp new.pub keys_new/new.pub
	cp old.pub keys_both/old.pub
	cp new.pub keys_both/new.pub

	old_id="$(apk adbsign --keys-dir "$work_dir/keys_old" --list-keys | cut -f2)"
	new_id="$(apk adbsign --keys-dir "$work_dir/keys_new" --list-keys | cut -f2)"
	test -n "$old_id"
	test -n "$new_id"

	# Generate an isolated GPG keypair for daemon GpgCliBackend testing.
	mkdir -p "$work_dir/daemon_gnupg" "$work_dir/verify_gnupg"
	chmod 0700 "$work_dir/daemon_gnupg" "$work_dir/verify_gnupg"
	gpg --batch --homedir "$work_dir/daemon_gnupg" --passphrase '' \
		--quick-generate-key "OpenWrt Test Signer <test@openwrt.org>" ed25519 sign 0 > /dev/null 2>&1
	gpg_fpr="$(gpg --batch --homedir "$work_dir/daemon_gnupg" --with-colons --list-secret-keys 2> /dev/null \
		| awk -F: '$1 == "fpr" { print $10; exit }')"
	test -n "$gpg_fpr"
	gpg --batch --homedir "$work_dir/daemon_gnupg" --export "$gpg_fpr" \
		| gpg --batch --homedir "$work_dir/verify_gnupg" --import > /dev/null 2>&1

	# Build test packages: hello + dummy openwrt-keyring delivering new.pub.
	mkdir -p pkg_hello/usr/share pkg_keyring/etc/apk/keys
	echo "hello" > pkg_hello/usr/share/hello
	cp new.pub pkg_keyring/etc/apk/keys/new.pub

	apk mkpkg --info "name:hello" --info "version:1.0-r0" --info "arch:x86_64" \
		--files pkg_hello --output "$work_dir/hello-1.0-r0.apk" > /dev/null
	apk mkpkg --info "name:openwrt-keyring" --info "version:2.0-r0" --info "arch:x86_64" \
		--files pkg_keyring --output "$work_dir/openwrt-keyring-2.0-r0.apk" > /dev/null

	mkdir -p upload
	apk mkndx --allow-untrusted --output upload/packages.adb \
		"$work_dir/hello-1.0-r0.apk" "$work_dir/openwrt-keyring-2.0-r0.apk" > /dev/null
	(
		cd upload
		sha256sum --binary packages.adb > sha256sums
		# Archived kmod entry intentionally absent from tarball must be preserved.
		printf '%064d *kmods/6.1.0-old/packages.adb\n' 0 >> sha256sums
	)
	tar -C upload -czf unsigned.tar.gz .

	# Configure and launch openwrt-signer daemon in a dedicated socket dir.
	mkdir -p "$work_dir/signer-dir"
	chmod 0700 "$work_dir/signer-dir"
	sock="$work_dir/signer-dir/signer.sock"
	cat > "$work_dir/signer.ini" <<EOF
[daemon]
socket_path = $sock
allowed_uids = $(id -u)
gnupghome = $work_dir/daemon_gnupg
gpg_bin = /usr/bin/gpg
allow_software_gpg = true
max_connections = 16
max_total_payload_bytes = 67108864
max_gpg_payload_bytes = 4194304

[apk_key new]
backend = local-pem-p256
pubkey_path = $work_dir/new.pub
private_key_path = $work_dir/new.pem
key_id = $new_id
allowed_schemas = indx,pckg

[apk_key old]
backend = local-pem-p256
pubkey_path = $work_dir/old.pub
private_key_path = $work_dir/old.pem
key_id = $old_id
allowed_schemas = indx

[gpg_key main]
pinned_subkey_fpr = $gpg_fpr
aliases = $gpg_fpr, main-test
EOF

	daemon_pid=""
	cleanup_daemon() {
		if [ -n "$daemon_pid" ]; then
			kill "$daemon_pid" 2> /dev/null || true
			wait "$daemon_pid" 2> /dev/null || true
		fi
		gpgconf --homedir "$work_dir/daemon_gnupg" --kill all 2> /dev/null || true
		gpgconf --homedir "$work_dir/verify_gnupg" --kill all 2> /dev/null || true
	}
	trap cleanup_daemon EXIT

	wait_for_daemon() {
		_i=0
		while ! /usr/local/bin/openwrt-signer status --socket "$sock" > /dev/null 2>&1; do
			_i=$((_i + 1))
			test "$_i" -lt 50
			sleep 0.1
		done
	}

	/usr/local/bin/openwrt-signer serve --config "$work_dir/signer.ini" > "$work_dir/daemon.log" 2>&1 &
	daemon_pid=$!
	wait_for_daemon

	status_out="$(/usr/local/bin/openwrt-signer status --socket "$sock")"
	echo "$status_out" | grep -q "^apk_keys=.*$new_id"
	echo "$status_out" | grep -q "gpg_keys=$gpg_fpr"

	# Exercise the adapter with an individual APK and the Rust software signer.
	cp hello-1.0-r0.apk signed-hello.apk
	ln new.pub "$new_id"
	OPENWRT_APK_SIGN_CMD=/usr/local/bin/openwrt-apk-signer OPENWRT_SIGNER_SOCK="$sock" \
		apk adbsign --allow-untrusted --sign-cmd "$new_id:/scripts/apk-sign-cmd.sh" signed-hello.apk
	apk verify --keys-dir "$work_dir/keys_new" signed-hello.apk > /dev/null

	# 1. Phase 1 external-only APK + daemon GPG (with EOF without trailing newline
	#    and adjacent openwrt-25.12 PEM branch).
	{
		echo "[branch openwrt-25.12]"
		echo "name = openwrt-25.12"
		echo "apk_key = $(head -n 1 "$work_dir/old.pem")"
		tail -n +2 "$work_dir/old.pem" | sed 's/^/\t/'
		echo ""
		echo "[branch main]"
		echo "name = main"
		echo "apk_sign_cmd = /usr/local/bin/openwrt-apk-signer"
		echo "apk_keys_dir = $work_dir/keys_new"
		echo "apk_key_ids = $new_id"
		echo "apk_signer_sock = $sock"
		echo "gpg_keyid = $gpg_fpr"
		echo "gpg_sign_cmd = /usr/local/bin/openwrt-signer"
		echo "gpg_comment = OpenWrt Test Build"
		printf 'gpg_signer_sock = %s' "$sock"
	} > "$work_dir/phase1-ext.ini"

	cp unsigned.tar.gz p1-ext.tar.gz
	CONFIG_INI="$work_dir/phase1-ext.ini" /scripts/signall.sh "$work_dir/p1-ext.tar.gz" main
	mkdir -p out_p1_ext
	tar -C out_p1_ext -xzf p1-ext.tar.gz
	verify_index out_p1_ext/packages.adb "$work_dir/keys_new"
	if verify_index out_p1_ext/packages.adb "$work_dir/keys_old" 2> /dev/null; then
		echo "FAIL: new-only index unexpectedly verified under old key" >&2
		exit 1
	fi
	grep -q 'kmods/6\.1\.0-old/packages\.adb' out_p1_ext/sha256sums
	(cd out_p1_ext && grep -v 'kmods/6\.1\.0-old/packages\.adb' sha256sums | sha256sum --check --quiet)
	gpg --batch --homedir "$work_dir/verify_gnupg" --verify out_p1_ext/sha256sums.asc out_p1_ext/sha256sums 2> /dev/null
	gpg --batch --homedir "$work_dir/verify_gnupg" --verify out_p1_ext/packages.adb.asc out_p1_ext/packages.adb 2> /dev/null

	# Verify adjacent PEM branch openwrt-25.12 still signs with old PEM key only.
	cp unsigned.tar.gz p1-2512.tar.gz
	CONFIG_INI="$work_dir/phase1-ext.ini" /scripts/signall.sh "$work_dir/p1-2512.tar.gz" openwrt-25.12
	mkdir -p out_p1_2512
	tar -C out_p1_2512 -xzf p1-2512.tar.gz
	verify_index out_p1_2512/packages.adb "$work_dir/keys_old"
	if verify_index out_p1_2512/packages.adb "$work_dir/keys_new" 2> /dev/null; then
		echo "FAIL: old-only index unexpectedly verified under new key" >&2
		exit 1
	fi
	test ! -e out_p1_2512/sha256sums.asc

	# 2. Phase 2 external APK + daemon GPG (no branch argument).
	cat > "$work_dir/phase2-ext.ini" <<EOF
[apk]
sign_cmd = /usr/local/bin/openwrt-apk-signer
keys_dir = $work_dir/keys_new
key_ids = $new_id
signer_sock = $sock

[gpg]
keyid = $gpg_fpr
sign_cmd = /usr/local/bin/openwrt-signer
signer_sock = $sock
EOF
	cp unsigned.tar.gz p2-ext.tar.gz
	CONFIG_INI="$work_dir/phase2-ext.ini" /scripts/signall.sh "$work_dir/p2-ext.tar.gz"
	mkdir -p out_p2_ext
	tar -C out_p2_ext -xzf p2-ext.tar.gz
	verify_index out_p2_ext/packages.adb "$work_dir/keys_new"
	gpg --batch --homedir "$work_dir/verify_gnupg" --verify out_p2_ext/sha256sums.asc out_p2_ext/sha256sums 2> /dev/null

	# 3. Transitional dual-signing (rotation overlap: legacy PEM + external daemon key).
	{
		echo "[branch main]"
		echo "name = main"
		echo "apk_key = $(head -n 1 "$work_dir/old.pem")"
		tail -n +2 "$work_dir/old.pem" | sed 's/^/\t/'
		echo "apk_sign_cmd = /usr/local/bin/openwrt-apk-signer"
		echo "apk_keys_dir = $work_dir/keys_new"
		echo "apk_key_ids = $new_id"
		echo "apk_signer_sock = $sock"
	} > "$work_dir/phase1-dual.ini"

	cp unsigned.tar.gz p1-dual.tar.gz
	CONFIG_INI="$work_dir/phase1-dual.ini" /scripts/signall.sh "$work_dir/p1-dual.tar.gz" main
	mkdir -p out_dual
	tar -C out_dual -xzf p1-dual.tar.gz
	verify_index out_dual/packages.adb "$work_dir/keys_old"
	verify_index out_dual/packages.adb "$work_dir/keys_new"
	verify_index out_dual/packages.adb "$work_dir/keys_both"

	# Each external key must contribute a verifiable signature. The original
	# PEM filename may contain a colon even though KEYFILE in --sign-cmd cannot.
	mkdir keys_external
	cp old.pub 'keys_external/old:key.pub'
	cp new.pub keys_external/
	cat > phase2-two-external.ini <<EOF
[apk]
sign_cmd = /usr/local/bin/openwrt-apk-signer
keys_dir = $work_dir/keys_external
key_ids = $old_id, $new_id
signer_sock = $sock
EOF
	cp unsigned.tar.gz p2-two-external.tar.gz
	CONFIG_INI="$work_dir/phase2-two-external.ini" /scripts/signall.sh "$work_dir/p2-two-external.tar.gz"
	mkdir out_two_external
	tar -C out_two_external -xzf p2-two-external.tar.gz
	verify_index out_two_external/packages.adb "$work_dir/keys_old"
	verify_index out_two_external/packages.adb "$work_dir/keys_new"

	# Export artifacts for real OpenWrt rootfs verification + upgrade simulation.
	mkdir -p "$work_dir/verify/keys_old" "$work_dir/verify/keys_new" "$work_dir/verify/keys_both"
	cp "$work_dir/old.pub" "$work_dir/verify/keys_old/old.pub"
	cp "$work_dir/new.pub" "$work_dir/verify/keys_new/new.pub"
	cp "$work_dir/old.pub" "$work_dir/verify/keys_both/old.pub"
	cp "$work_dir/new.pub" "$work_dir/verify/keys_both/new.pub"
	cp out_p1_ext/packages.adb "$work_dir/verify/new_only.adb"
	cp out_dual/packages.adb "$work_dir/verify/dual.adb"
	make_tampered_index out_dual/packages.adb "$work_dir/verify/tampered.adb"
	cp "$work_dir/hello-1.0-r0.apk" "$work_dir/verify/hello-1.0-r0.apk"
	cp "$work_dir/openwrt-keyring-2.0-r0.apk" "$work_dir/verify/openwrt-keyring-2.0-r0.apk"

	# 4. TOCTOU immutable pubkey snapshot test (N1): mutate source apk_keys_dir
	#    immediately after --list-keys completes and BEFORE apk adbsign runs.
	#    Without the immutable snapshot, apk adbsign would see the corrupted dir and fail.
	mkdir -p "$work_dir/toctou_keys"
	cp "$work_dir/new.pub" "$work_dir/toctou_keys/new.pub"
	real_apk="$(command -v apk)"
	cat > "$work_dir/mutating-apk.sh" <<EOF
#!/bin/sh
set -eu
"$real_apk" "\$@"
for arg in "\$@"; do
	if [ "\$arg" = "--list-keys" ]; then
		rm -f "$work_dir/toctou_keys/new.pub"
		echo "corrupt" > "$work_dir/toctou_keys/injected.pub"
		break
	fi
done
EOF
	chmod +x "$work_dir/mutating-apk.sh"
	cat > "$work_dir/toctou.ini" <<EOF
[apk]
sign_cmd = /usr/local/bin/openwrt-apk-signer
keys_dir = $work_dir/toctou_keys
key_ids = $new_id
signer_sock = $sock
EOF
	cp unsigned.tar.gz toctou.tar.gz
	APK_BIN="$work_dir/mutating-apk.sh" CONFIG_INI="$work_dir/toctou.ini" \
		/scripts/signall.sh "$work_dir/toctou.tar.gz"
	test ! -e "$work_dir/toctou_keys/new.pub"
	test -f "$work_dir/toctou_keys/injected.pub"
	mkdir -p out_toctou
	tar -C out_toctou -xzf toctou.tar.gz
	verify_index out_toctou/packages.adb "$work_dir/keys_new"

	# 5. Daemon restart survival (N2: readiness checked via status RPC, not -S):
	#    stopped daemon fails closed & preserves tarball; restarted daemon recovers immediately.
	kill "$daemon_pid"
	wait "$daemon_pid" 2> /dev/null || true
	daemon_pid=""

	cp unsigned.tar.gz restart-fail.tar.gz
	orig_sha="$(sha256sum restart-fail.tar.gz | awk '{print $1}')"
	rc=0
	CONFIG_INI="$work_dir/phase1-ext.ini" /scripts/signall.sh "$work_dir/restart-fail.tar.gz" main 2> /dev/null || rc=$?
	test "$rc" -eq 3
	test "$(sha256sum restart-fail.tar.gz | awk '{print $1}')" = "$orig_sha"

	/usr/local/bin/openwrt-signer serve --config "$work_dir/signer.ini" > "$work_dir/daemon2.log" 2>&1 &
	daemon_pid=$!
	wait_for_daemon
	CONFIG_INI="$work_dir/phase1-ext.ini" /scripts/signall.sh "$work_dir/restart-fail.tar.gz" main
	mkdir -p out_recovered
	tar -C out_recovered -xzf restart-fail.tar.gz
	verify_index out_recovered/packages.adb "$work_dir/keys_new"

	echo "daemon, rotation, TOCTOU snapshot, and restart survival OK"
}

test_fail_closed() {
	work_dir="$1"
	mkdir -p "$work_dir"
	cd "$work_dir"

	openssl ecparam -name prime256v1 -genkey -noout -out k1.pem
	openssl ec -in k1.pem -pubout -out k1.pub 2> /dev/null
	openssl ecparam -name prime256v1 -genkey -noout -out k2.pem
	openssl ec -in k2.pem -pubout -out k2.pub 2> /dev/null
	mkdir -p keys1 pkgroot/etc upload
	cp k1.pub keys1/k1.pub
	k1_id="$(apk adbsign --keys-dir "$work_dir/keys1" --list-keys | cut -f2)"

	echo "hi" > pkgroot/etc/hi
	apk mkpkg --info "name:hello" --info "version:1.0-r0" --info "arch:x86_64" \
		--files pkgroot --output hello-1.0-r0.apk > /dev/null
	apk mkndx --allow-untrusted --output upload/packages.adb hello-1.0-r0.apk > /dev/null
	(cd upload && sha256sum --binary packages.adb > sha256sums)
	tar -C upload -czf base.tar.gz .
	base_sha="$(sha256sum base.tar.gz | awk '{print $1}')"

	cat > ok-apk-signer.sh <<EOF
#!/bin/sh
exec openssl dgst -sha512 -sign "$work_dir/k1.pem"
EOF
	cat > fail-cmd.sh <<'EOF'
#!/bin/sh
exit 1
EOF
	cat > empty-cmd.sh <<'EOF'
#!/bin/sh
exit 0
EOF
	chmod +x ok-apk-signer.sh fail-cmd.sh empty-cmd.sh

	assert_fails_preserving_tarball() {
		_case="$1"
		_ini="$2"
		_tb="$work_dir/case-${_case}.tar.gz"
		cp base.tar.gz "$_tb"
		shift 2
		rc=0
		env CONFIG_INI="$_ini" "$@" /scripts/signall.sh "$_tb" 2> /dev/null || rc=$?
		if [ "$rc" -eq 0 ]; then
			echo "FAIL: case $_case succeeded unexpectedly" >&2
			exit 1
		fi
		if [ "$(sha256sum "$_tb" | awk '{print $1}')" != "$base_sha" ]; then
			echo "FAIL: case $_case modified original tarball" >&2
			exit 1
		fi
		# Ensure no temp tarball leftovers
		for leftover in "${_tb}".tmp.*; do
			if [ -e "$leftover" ]; then
				echo "FAIL: case $_case left temp file $leftover" >&2
				exit 1
			fi
		done
	}

	# 1. Extra unexpected pubkey in apk_keys_dir
	mkdir -p bad_extra
	cp k1.pub bad_extra/k1.pub
	cp k2.pub bad_extra/k2.pub
	cat > ini_extra.ini <<EOF
[apk]
sign_cmd = $work_dir/ok-apk-signer.sh
keys_dir = $work_dir/bad_extra
key_ids = $k1_id
EOF
	assert_fails_preserving_tarball extra_key ini_extra.ini

	# 2. Malformed garbage file in apk_keys_dir (skipped by apk, caught by count check)
	mkdir -p bad_malformed
	cp k1.pub bad_malformed/k1.pub
	echo "not a pem key" > bad_malformed/junk.pub
	cat > ini_malformed.ini <<EOF
[apk]
sign_cmd = $work_dir/ok-apk-signer.sh
keys_dir = $work_dir/bad_malformed
key_ids = $k1_id
EOF
	assert_fails_preserving_tarball malformed_key ini_malformed.ini

	# 3. Symlink in apk_keys_dir
	mkdir -p bad_symlink
	ln -s "$work_dir/k1.pub" bad_symlink/k1.pub
	cat > ini_symlink.ini <<EOF
[apk]
sign_cmd = $work_dir/ok-apk-signer.sh
keys_dir = $work_dir/bad_symlink
key_ids = $k1_id
EOF
	assert_fails_preserving_tarball symlink_key ini_symlink.ini

	# 4. Subdirectory in apk_keys_dir
	mkdir -p bad_subdir/nested
	cp k1.pub bad_subdir/k1.pub
	cat > ini_subdir.ini <<EOF
[apk]
sign_cmd = $work_dir/ok-apk-signer.sh
keys_dir = $work_dir/bad_subdir
key_ids = $k1_id
EOF
	assert_fails_preserving_tarball subdir_key ini_subdir.ini

	# 5. Failing apk_sign_cmd
	cat > ini_apk_fail.ini <<EOF
[apk]
sign_cmd = $work_dir/fail-cmd.sh
keys_dir = $work_dir/keys1
key_ids = $k1_id
EOF
	assert_fails_preserving_tarball apk_fail ini_apk_fail.ini

	# 6. Failing gpg_sign_cmd & empty-output gpg_sign_cmd
	cat > ini_gpg_fail.ini <<EOF
[gpg]
keyid = DEADBEEF
sign_cmd = $work_dir/fail-cmd.sh
EOF
	assert_fails_preserving_tarball gpg_cmd_fail ini_gpg_fail.ini

	cat > ini_gpg_empty.ini <<EOF
[gpg]
keyid = DEADBEEF
sign_cmd = $work_dir/empty-cmd.sh
EOF
	assert_fails_preserving_tarball gpg_cmd_empty ini_gpg_empty.ini

	# 7. Legacy gpg_keyid path (verifies -o fix succeeds & failing GPG_BIN fails closed)
	mkdir -p legacy_gnupg
	chmod 0700 legacy_gnupg
	gpg --batch --homedir "$work_dir/legacy_gnupg" --passphrase '' \
		--quick-generate-key "Legacy GPG Test <legacy@openwrt.org>" ed25519 sign 0 > /dev/null 2>&1
	legacy_fpr="$(gpg --batch --homedir "$work_dir/legacy_gnupg" --with-colons --list-secret-keys 2> /dev/null \
		| awk -F: '$1 == "fpr" { print $10; exit }')"
	cat > ini_gpg_legacy.ini <<EOF
[gpg]
keyid = $legacy_fpr
comment = Unattended build signature
EOF
	cp base.tar.gz legacy_ok.tar.gz
	CONFIG_INI="$work_dir/ini_gpg_legacy.ini" GPG_HOMEDIR="$work_dir/legacy_gnupg" \
		/scripts/signall.sh "$work_dir/legacy_ok.tar.gz"
	mkdir -p out_legacy_ok
	tar -C out_legacy_ok -xzf legacy_ok.tar.gz
	gpg --batch --homedir "$work_dir/legacy_gnupg" --verify out_legacy_ok/sha256sums.asc out_legacy_ok/sha256sums 2> /dev/null
	assert_fails_preserving_tarball gpg_legacy_fail ini_gpg_legacy.ini GPG_BIN="$work_dir/fail-cmd.sh"

	# 8. Software gpg_key path (with spaces in comment) succeeds & failing GPG_BIN fails closed
	gpg --batch --homedir "$work_dir/legacy_gnupg" --armor --export-secret-keys "$legacy_fpr" > "$work_dir/soft.gpg" 2> /dev/null
	{
		echo "[gpg]"
		echo "key = $(head -n 1 "$work_dir/soft.gpg")"
		tail -n +2 "$work_dir/soft.gpg" | sed 's/^/\t/'
		echo "comment = Unattended build signature"
	} > ini_gpg_soft.ini
	cp base.tar.gz soft_ok.tar.gz
	CONFIG_INI="$work_dir/ini_gpg_soft.ini" /scripts/signall.sh "$work_dir/soft_ok.tar.gz" 2> /dev/null
	mkdir -p out_soft_ok
	tar -C out_soft_ok -xzf soft_ok.tar.gz
	gpg --batch --homedir "$work_dir/legacy_gnupg" --verify out_soft_ok/sha256sums.asc out_soft_ok/sha256sums 2> /dev/null
	assert_fails_preserving_tarball gpg_soft_fail ini_gpg_soft.ini GPG_BIN="$work_dir/fail-cmd.sh"
	gpgconf --homedir "$work_dir/legacy_gnupg" --kill all 2> /dev/null || true

	# 9. Usign real signing + verification (B1) AND failure preserves original tarball
	signify-openbsd -G -n -p "$work_dir/usign.pub" -s "$work_dir/usign.sec"
	real_usign_key="$(tail -n +2 "$work_dir/usign.sec")"
	cat > ini_usign.ini <<EOF
[usign]
key = $real_usign_key
comment = Test usign
EOF
	cp base.tar.gz usign_ok.tar.gz
	CONFIG_INI="$work_dir/ini_usign.ini" /scripts/signall.sh "$work_dir/usign_ok.tar.gz"
	mkdir -p out_usign_ok
	tar -C out_usign_ok -xzf usign_ok.tar.gz
	signify-openbsd -V -p "$work_dir/usign.pub" -m out_usign_ok/sha256sums > /dev/null
	signify-openbsd -V -p "$work_dir/usign.pub" -m out_usign_ok/packages.adb > /dev/null
	assert_fails_preserving_tarball usign_fail ini_usign.ini SIGNIFY_BIN="$work_dir/fail-cmd.sh"

	# 9b. Zero enabled signing methods must fail closed & preserve tarball (B3)
	cat > ini_no_signers.ini <<'EOF'
[apk]
EOF
	assert_fails_preserving_tarball zero_signers ini_no_signers.ini

	# 9c. Malformed packages.adb entry in sha256sums must fail closed & preserve tarball (B4)
	mkdir -p malformed_sums
	cp upload/packages.adb malformed_sums/packages.adb
	printf 'broken *packages.adb\n' > malformed_sums/sha256sums
	tar -C malformed_sums -czf malformed_sums.tar.gz .
	malformed_sums_sha="$(sha256sum malformed_sums.tar.gz | awk '{print $1}')"
	cat > ini_apk_ok.ini <<EOF
[apk]
sign_cmd = $work_dir/ok-apk-signer.sh
keys_dir = $work_dir/keys1
key_ids = $k1_id
EOF
	rc=0
	CONFIG_INI="$work_dir/ini_apk_ok.ini" /scripts/signall.sh "$work_dir/malformed_sums.tar.gz" 2> /dev/null || rc=$?
	test "$rc" -eq 3
	test "$(sha256sum malformed_sums.tar.gz | awk '{print $1}')" = "$malformed_sums_sha"

	# 10. Zero packages.adb in tarball when APK signing enabled
	mkdir -p no_adb
	echo "only sums" > no_adb/sha256sums
	tar -C no_adb -czf no_adb.tar.gz .
	no_adb_sha="$(sha256sum no_adb.tar.gz | awk '{print $1}')"
	rc=0
	CONFIG_INI="$work_dir/ini_apk_ok.ini" /scripts/signall.sh "$work_dir/no_adb.tar.gz" 2> /dev/null || rc=$?
	test "$rc" -eq 3
	test "$(sha256sum no_adb.tar.gz | awk '{print $1}')" = "$no_adb_sha"

	# 11. Missing non-kmods packages.adb referenced in sha256sums
	mkdir -p bad_sums
	cp upload/packages.adb bad_sums/packages.adb
	(
		cd bad_sums
		sha256sum --binary packages.adb > sha256sums
		printf '%064d *packages/missing/packages.adb\n' 0 >> sha256sums
	)
	tar -C bad_sums -czf bad_sums.tar.gz .
	bad_sums_sha="$(sha256sum bad_sums.tar.gz | awk '{print $1}')"
	rc=0
	CONFIG_INI="$work_dir/ini_apk_ok.ini" /scripts/signall.sh "$work_dir/bad_sums.tar.gz" 2> /dev/null || rc=$?
	test "$rc" -eq 3
	test "$(sha256sum bad_sums.tar.gz | awk '{print $1}')" = "$bad_sums_sha"

	# 12. File enumeration failure (failing find via PATH wrapper)
	mkdir -p fake_bin
	cat > fake_bin/find <<'EOF'
#!/bin/sh
exit 1
EOF
	chmod +x fake_bin/find
	assert_fails_preserving_tarball find_fail ini_apk_ok.ini PATH="$work_dir/fake_bin:$PATH"

	# 13. Archive creation failure (failing tar on -czf via PATH wrapper)
	real_tar="$(command -v tar)"
	mkdir -p fake_tar_bin
	cat > fake_tar_bin/tar <<EOF
#!/bin/sh
for arg in "\$@"; do
	case "\$arg" in
		-czf) exit 1 ;;
	esac
done
exec "$real_tar" "\$@"
EOF
	chmod +x fake_tar_bin/tar
	assert_fails_preserving_tarball tar_fail ini_apk_ok.ini PATH="$work_dir/fake_tar_bin:$PATH"

	echo "signall.sh fail-closed suite OK"
}

test_master_cfg_gates() {
	work_dir="$1"
	mkdir -p "$work_dir"

	/opt/venv/bin/python3 - "$work_dir" <<'PYTHON'
import os
import subprocess
import sys

from buildbot.process.properties import Properties

work_dir = sys.argv[1]
key_id = "04fc989a44449ce3c32edd61bfc5ddd0"


def render_sync(props, renderable):
    d = props.render(renderable)
    assert d.called, "expected synchronous renderer result"
    return d.result


def exec_cfg(cfg_path, ini_path, cwd):
    old_cwd = os.getcwd()
    old_env = os.environ.get("BUILDMASTER_CONFIG")
    os.environ["BUILDMASTER_CONFIG"] = ini_path
    os.chdir(cwd)
    ns = {"__file__": cfg_path}
    try:
        with open(cfg_path, "r", encoding="utf-8") as fh:
            exec(compile(fh.read(), cfg_path, "exec"), ns)
        return ns
    finally:
        os.chdir(old_cwd)
        if old_env is None:
            os.environ.pop("BUILDMASTER_CONFIG", None)
        else:
            os.environ["BUILDMASTER_CONFIG"] = old_env


# --- Phase 1 tests ---
p1_work = os.path.join(work_dir, "p1_work")
os.makedirs(p1_work, exist_ok=True)
p1_ini = os.path.join(work_dir, "p1.ini")
with open(p1_ini, "w", encoding="utf-8") as fh:
    fh.write(
        f"""[general]
title = Test
title_url = http://example.invalid/
workdir = {p1_work}

[phase1]
buildbot_url = http://example.invalid/
status_bind = tcp:8010:interface=127.0.0.1
status_user = u
status_password = p
port = 9989

[repo]
url = https://example.invalid/openwrt.git

[branch main]
name = main
build_targets = x86/64
apk_sign_cmd = /usr/local/bin/openwrt-apk-signer
apk_keys_dir = /tmp/keys
apk_key_ids = {key_id}
gpg_keyid = E2D317B7649F3433A7AEB3E16F7EF4547F3C46E9
gpg_sign_cmd = /usr/local/bin/openwrt-signer

[branch unsigned]
name = unsigned
build_targets = x86/64

[worker 1]
phase = 1
name = w1
password = pw
"""
    )

ns1 = exec_cfg("/phase1/master.cfg", p1_ini, "/phase1")
main_step = Properties(branch="main")
unsigned_step = Properties(branch="unsigned")

assert ns1["IsApkSigningEnabled"](main_step) is True
assert ns1["IsGpgSigningEnabled"](main_step) is True
assert ns1["IsSignEnabled"](main_step) is True
assert render_sync(main_step, ns1["IsSignedPackagesEnabled"]) is True

assert ns1["IsApkSigningEnabled"](unsigned_step) is False
assert ns1["IsGpgSigningEnabled"](unsigned_step) is False
assert ns1["IsSignEnabled"](unsigned_step) is False
assert render_sync(unsigned_step, ns1["IsSignedPackagesEnabled"]) is False

# Phase 1 incomplete external APK config must fail at load time.
p1_bad = os.path.join(work_dir, "p1_bad.ini")
with open(p1_bad, "w", encoding="utf-8") as fh:
    fh.write(
        open(p1_ini, "r", encoding="utf-8").read().replace(f"apk_key_ids = {key_id}\n", "")
    )
try:
    exec_cfg("/phase1/master.cfg", p1_bad, "/phase1")
    sys.exit("FAIL: phase1 accepted incomplete external APK config")
except ValueError:
    pass

# --- Phase 2 tests ---
p2_work = os.path.join(work_dir, "p2_work")
origin_repo = os.path.join(work_dir, "origin_repo")
os.makedirs(os.path.join(origin_repo, "scripts"), exist_ok=True)
os.makedirs(os.path.join(origin_repo, "target", "sdk"), exist_ok=True)
dump_pl = os.path.join(origin_repo, "scripts", "dump-target-info.pl")
with open(dump_pl, "w", encoding="utf-8") as fh:
    fh.write("#!/bin/sh\necho 'x86_64 x86/64'\n")
os.chmod(dump_pl, 0o755)
with open(os.path.join(origin_repo, "target", "sdk", "Makefile"), "w", encoding="utf-8") as fh:
    fh.write("val.BASE_FEED:\n\t@true\n")
with open(os.path.join(origin_repo, "feeds.conf.default"), "w", encoding="utf-8") as fh:
    fh.write(f"src-git packages file://{origin_repo};main\n")
subprocess.run(["git", "init", "-b", "main", origin_repo], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
subprocess.run(["git", "-C", origin_repo, "config", "user.email", "test@openwrt.org"], check=True)
subprocess.run(["git", "-C", origin_repo, "config", "user.name", "Test"], check=True)
subprocess.run(["git", "-C", origin_repo, "add", "."], check=True)
subprocess.run(["git", "-C", origin_repo, "commit", "-m", "init"], check=True, stdout=subprocess.DEVNULL)

p2_ini = os.path.join(work_dir, "p2.ini")
with open(p2_ini, "w", encoding="utf-8") as fh:
    fh.write(
        f"""[general]
title = Test
title_url = http://example.invalid/
workdir = {p2_work}

[phase2]
buildbot_url = http://example.invalid/
status_bind = tcp:8011:interface=127.0.0.1
status_user = u
status_password = p
port = 9990

[repo]
url = file://{origin_repo}
branch = main

[rsync]
binary_url = user@example.invalid::bin
binary_password = pw

[apk]
sign_cmd = /usr/local/bin/openwrt-apk-signer
keys_dir = /tmp/keys
key_ids = {key_id}

[gpg]
keyid = E2D317B7649F3433A7AEB3E16F7EF4547F3C46E9
sign_cmd = /usr/local/bin/openwrt-signer

[worker 1]
phase = 2
name = w2
password = pw
"""
    )

ns2 = exec_cfg("/phase2/master.cfg", p2_ini, "/phase2")
assert ns2["IsApkSigningEnabled"](None) is True
assert ns2["IsGpgSigningEnabled"](None) is True
assert ns2["IsUsignEnabled"](None) is False
assert ns2["IsSignEnabled"](None) is True

# Phase 2 incomplete external GPG config must fail at load time.
p2_bad = os.path.join(work_dir, "p2_bad.ini")
with open(p2_bad, "w", encoding="utf-8") as fh:
    fh.write(
        open(p2_ini, "r", encoding="utf-8").read().replace("keyid = E2D317B7649F3433A7AEB3E16F7EF4547F3C46E9\n", "")
    )
try:
    exec_cfg("/phase2/master.cfg", p2_bad, "/phase2")
    sys.exit("FAIL: phase2 accepted incomplete external GPG config")
except ValueError:
    pass

print("master.cfg gates and validation OK")
PYTHON
}

command="${1:-}"
work_dir="${2:-}"

if [ -z "$command" ] || [ -z "$work_dir" ]; then
	echo "usage: $0 test-adbsign|test-daemon-and-rotation|test-fail-closed|test-master-cfg-gates <work_dir>" >&2
	exit 1
fi

case "$command" in
	test-adbsign) test_adbsign "$work_dir" ;;
	test-daemon-and-rotation) test_daemon_and_rotation "$work_dir" ;;
	test-fail-closed) test_fail_closed "$work_dir" ;;
	test-master-cfg-gates) test_master_cfg_gates "$work_dir" ;;
	*)
		echo "unknown command: $command" >&2
		exit 1
		;;
esac
