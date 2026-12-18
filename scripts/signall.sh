#!/usr/bin/env bash
set -o pipefail

tarball_arg="${1:-}"
branch="${2:-}"
config_ini="${CONFIG_INI:-config.ini}"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
signconfig="$script_dir/signconfig.py"

tmpdir=""
tmp_tarball=""

finish() {
	local rc="$1"
	if [ -n "$tmp_tarball" ]; then
		rm -f -- "$tmp_tarball"
	fi
	if [ -n "$tmpdir" ]; then
		rm -rf -- "$tmpdir"
	fi
	exit "$rc"
}

trap 'finish 255' HUP INT TERM

if [ -z "$tarball_arg" ] || [ ! -f "$tarball_arg" ] || [ ! -f "$config_ini" ]; then
	echo "Usage: [CONFIG_INI=...] $0 <tarball> [branch]" >&2
	finish 1
fi

tarball="$(readlink -f -- "$tarball_arg")"
if [ -z "$tarball" ] || [ ! -f "$tarball" ]; then
	echo "signall.sh: tarball not found: $tarball_arg" >&2
	finish 1
fi

umask 077
tmpdir="$(mktemp -d "$PWD/signall.XXXXXX")" || finish 2
tmp_tarball="${tarball}.tmp.$$"

mkdir -p "$tmpdir/tar" "$tmpdir/gpg" "$tmpdir/gpg/private-keys-v1.d" || finish 2

cfg_nul="$tmpdir/config.nul"
if [ -n "$branch" ]; then
	python3 "$signconfig" --config "$config_ini" --branch "$branch" --nul > "$cfg_nul" || finish 1
else
	python3 "$signconfig" --config "$config_ini" --nul > "$cfg_nul" || finish 1
fi

GPGKEY=""
GPGKEYID=""
GPGPASS=""
GPGCOMMENT=""
GPGSIGNCMD=""
GPGSIGNERSOCK=""
USIGNKEY=""
USIGNCOMMENT=""
APKSIGNKEY=""
APKSIGNCMD=""
APKKEYSDIR=""
APKKEYIDS=""
APKSIGNERSOCK=""

cfg_entries=0
while IFS= read -r -d '' cfg_key && IFS= read -r -d '' cfg_val; do
	cfg_entries=$((cfg_entries + 1))
	case "$cfg_key" in
		GPGKEY) GPGKEY="$cfg_val" ;;
		GPGKEYID) GPGKEYID="$cfg_val" ;;
		GPGPASS) GPGPASS="$cfg_val" ;;
		GPGCOMMENT) GPGCOMMENT="$cfg_val" ;;
		GPGSIGNCMD) GPGSIGNCMD="$cfg_val" ;;
		GPGSIGNERSOCK) GPGSIGNERSOCK="$cfg_val" ;;
		USIGNKEY) USIGNKEY="$cfg_val" ;;
		USIGNCOMMENT) USIGNCOMMENT="$cfg_val" ;;
		APKSIGNKEY) APKSIGNKEY="$cfg_val" ;;
		APKSIGNCMD) APKSIGNCMD="$cfg_val" ;;
		APKKEYSDIR) APKKEYSDIR="$cfg_val" ;;
		APKKEYIDS) APKKEYIDS="$cfg_val" ;;
		APKSIGNERSOCK) APKSIGNERSOCK="$cfg_val" ;;
		*)
			echo "signall.sh: unexpected config key: $cfg_key" >&2
			finish 1
			;;
	esac
done < "$cfg_nul"

if [ "$cfg_entries" -eq 0 ]; then
	echo "signall.sh: failed to read signing configuration" >&2
	finish 1
fi

if [ -z "$APKSIGNKEY" ] && [ -z "$APKSIGNCMD" ] && [ -z "$GPGSIGNCMD" ] && [ -z "$GPGKEYID" ] && [ -z "$GPGKEY" ] && [ -z "$USIGNKEY" ]; then
	echo "signall.sh: no signing methods enabled in configuration" >&2
	finish 1
fi

umask 022
chmod 0755 "$tmpdir/tar" || finish 2
tar -C "$tmpdir/tar/" -xzf "$tarball" || finish 3

if [ -n "$APKSIGNKEY" ] || [ -n "$APKSIGNCMD" ]; then
	apk_bin="${APK_BIN:-apk}"
	apk_args=(adbsign --allow-untrusted)
	apk_env=()

	if [ -n "$APKSIGNKEY" ]; then
		umask 077
		printf '%s\n' "$APKSIGNKEY" > "$tmpdir/apk.pem" || finish 3
		umask 022
		apk_args+=(--sign-key "$tmpdir/apk.pem")
	fi

	if [ -n "$APKSIGNCMD" ]; then
		if [ ! -x "$APKSIGNCMD" ]; then
			echo "signall.sh: apk_sign_cmd is not executable: $APKSIGNCMD" >&2
			finish 3
		fi

		key_count="$(python3 "$signconfig" --snapshot-keys "$APKKEYSDIR" "$tmpdir/apk-keys")" || finish 3
		"$apk_bin" adbsign --keys-dir "$tmpdir/apk-keys" --list-keys > "$tmpdir/apk-list-keys.out" || finish 3
		python3 "$signconfig" --verify-listed-keys "$tmpdir/apk-list-keys.out" "$key_count" --expected-ids "$APKKEYIDS" || finish 3

		apk_args+=(--keys-dir "$tmpdir/apk-keys")

		mkdir "$tmpdir/apk-signers" || finish 3
		apk_env+=(OPENWRT_APK_SIGN_CMD="$APKSIGNCMD")
		while IFS=$'\t' read -r filename key_id; do
			# Use the key ID as the filename and keep KEYFILE relative so
			# apk can split the argument at the first colon.
			keyfile="${tmpdir##*/}/apk-signers/$key_id"
			ln -- "$tmpdir/apk-keys/$filename" "$keyfile" || finish 3
			apk_args+=(--sign-cmd "$keyfile:$script_dir/apk-sign-cmd.sh")
		done < "$tmpdir/apk-list-keys.out"

		if [ -n "$APKSIGNERSOCK" ]; then
			apk_env+=(OPENWRT_SIGNER_SOCK="$APKSIGNERSOCK")
		fi
	fi

	find "$tmpdir/tar/" -type f -name "packages.adb" -print0 > "$tmpdir/apk-files.lst" || finish 3

	apk_count=0
	while IFS= read -r -d '' file; do
		apk_count=$((apk_count + 1))
		env -- "${apk_env[@]}" "$apk_bin" "${apk_args[@]}" "$file" || finish 3
	done < "$tmpdir/apk-files.lst"

	if [ "$apk_count" -eq 0 ]; then
		echo "signall.sh: APK signing enabled but no packages.adb found in tarball" >&2
		finish 3
	fi

	find "$tmpdir/tar/" -type f -name "sha256sums" -print0 > "$tmpdir/sha256sums.lst" || finish 3
	while IFS= read -r -d '' sfile; do
		python3 "$signconfig" --update-sha256sums "$sfile" || finish 3
	done < "$tmpdir/sha256sums.lst"
fi

sign_gpg_files() {
	local mode="$1"
	local gpg_count=0
	local file

	find "$tmpdir/tar/" -type f -not -name "*.asc" -not -name "*.sig" -print0 > "$tmpdir/gpg-files.lst" || finish 4
	while IFS= read -r -d '' file; do
		gpg_count=$((gpg_count + 1))
		case "$mode" in
			daemon)
				"$GPGSIGNCMD" "${gpg_cmd_args[@]}" < "$file" > "${file}.asc.tmp" || finish 4
				if [ ! -s "${file}.asc.tmp" ] || ! grep -q -- "BEGIN PGP SIGNATURE" "${file}.asc.tmp"; then
					echo "signall.sh: invalid PGP signature output for $file" >&2
					finish 4
				fi
				mv -f -- "${file}.asc.tmp" "${file}.asc" || finish 4
				;;
			cli)
				"$gpg_bin" "${gpg_sign_args[@]}" -o "${file}.asc" "$file" < /dev/null || finish 4
				;;
			*)
				echo "signall.sh: internal error: unknown gpg mode: $mode" >&2
				finish 4
				;;
		esac
	done < "$tmpdir/gpg-files.lst"

	if [ "$gpg_count" -eq 0 ]; then
		echo "signall.sh: GPG signing enabled but no signable files found in tarball" >&2
		finish 4
	fi
}

if [ -n "$GPGSIGNCMD" ]; then
	if [ ! -x "$GPGSIGNCMD" ]; then
		echo "signall.sh: gpg_sign_cmd is not executable: $GPGSIGNCMD" >&2
		finish 4
	fi

	gpg_cmd_args=(sign-gpg --key-id "$GPGKEYID")
	if [ -n "$GPGCOMMENT" ]; then
		gpg_cmd_args+=(--comment "$GPGCOMMENT")
	fi
	if [ -n "$GPGSIGNERSOCK" ]; then
		gpg_cmd_args+=(--socket "$GPGSIGNERSOCK")
	fi

	sign_gpg_files daemon
elif [ -n "$GPGKEYID" ]; then
	gpg_bin="${GPG_BIN:-gpg}"
	gpg_homedir="${GPG_HOMEDIR:-/home/buildbot/.gnupg}"

	gpg_sign_args=(--no-version --batch --yes --detach-sign --armor --local-user "$GPGKEYID" --homedir "$gpg_homedir")
	if [ -n "$GPGCOMMENT" ]; then
		gpg_sign_args+=(--comment="$GPGCOMMENT")
	fi

	sign_gpg_files cli
elif [ -n "$GPGKEY" ]; then
	gpg_bin="${GPG_BIN:-gpg}"
	gpg_ver="$("$gpg_bin" --version)" || finish 4
	loopback=""
	case "$(printf '%s\n' "$gpg_ver" | head -n1)" in
		*\ 2.*) loopback=1 ;;
	esac

	umask 077
	printf '%s\n' "$GPGPASS" > "$tmpdir/gpg.pass" || finish 4

	import_args=(--batch --homedir "$tmpdir/gpg")
	gpg_sign_args=(--no-version --batch --yes -a -b --homedir "$tmpdir/gpg")
	if [ -n "$loopback" ]; then
		import_args+=(--pinentry-mode loopback --no-tty)
		gpg_sign_args+=(--pinentry-mode loopback --no-tty)
	fi
	if [ -n "$GPGPASS" ]; then
		import_args+=(--passphrase-file "$tmpdir/gpg.pass")
		gpg_sign_args+=(--passphrase-file "$tmpdir/gpg.pass")
	elif [ -n "$loopback" ]; then
		import_args+=(--passphrase "")
		gpg_sign_args+=(--passphrase "")
	fi
	if [ -n "$GPGCOMMENT" ]; then
		gpg_sign_args+=(--comment="$GPGCOMMENT")
	fi

	printf '%s\n' "$GPGKEY" | "$gpg_bin" "${import_args[@]}" --import - || finish 4

	umask 022
	sign_gpg_files cli
fi

if [ -n "$USIGNKEY" ]; then
	signify_bin="${SIGNIFY_BIN:-signify-openbsd}"
	USIGNID="$(printf '%s' "$USIGNKEY" | python3 "$signconfig" --extract-usign-id)" || {
		echo "Invalid usign key specified" >&2
		finish 5
	}

	if [[ ! "$USIGNID" =~ ^[0-9a-f]{16}$ ]]; then
		echo "Invalid usign key specified" >&2
		finish 5
	fi

	umask 077
	printf 'untrusted comment: %s\n%s\n' "${USIGNCOMMENT:-key ID $USIGNID}" "$USIGNKEY" > "$tmpdir/usign.sec" || finish 5

	umask 022
	find "$tmpdir/tar/" -type f -not -name "*.asc" -not -name "*.sig" -print0 > "$tmpdir/usign-files.lst" || finish 5

	usign_count=0
	while IFS= read -r -d '' file; do
		usign_count=$((usign_count + 1))
		"$signify_bin" -S -s "$tmpdir/usign.sec" -m "$file" || finish 5
	done < "$tmpdir/usign-files.lst"

	if [ "$usign_count" -eq 0 ]; then
		echo "signall.sh: usign enabled but no signable files found in tarball" >&2
		finish 5
	fi
fi

tar -C "$tmpdir/tar/" -czf "$tmp_tarball" . || finish 6
mv -f -- "$tmp_tarball" "$tarball" || finish 6

finish 0
