#!/usr/bin/env bash

# Translate apk's version, digest and PEM path to the configured signer's
# digest and key ID. The binary signing payload and signature pass through.
if [[ $# != 3 || $1 != 0 || $2 != SHA512 || -z ${OPENWRT_APK_SIGN_CMD:-} ]]; then
	echo "apk-sign-cmd.sh: expected version 0, SHA512, a key path and a configured signer" >&2
	exit 1
fi

key_id="${3##*/}"
if [[ ! $key_id =~ ^[0-9a-f]{32}$ ]]; then
	echo "apk-sign-cmd.sh: invalid APK key ID in PEM path" >&2
	exit 1
fi

exec "$OPENWRT_APK_SIGN_CMD" sha512 "$key_id"
