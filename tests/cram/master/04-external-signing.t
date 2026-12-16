This test verifies external APK/GPG signing via openwrt-signer, apk-tools MR !444
--sign-cmd (including atomicity and multi-file regressions),
dual-signing key rotation overlap, pre-migration keyring upgrades on OpenWrt
rootfs images, fail-closed signall.sh behavior, and master.cfg validation gates.

Start a separate container from the master image for the duration of the test:

  $ docker run --rm --detach --name ext-signing-test --entrypoint sh local/master -c 'trap exit TERM INT; sleep 600 & wait' > /dev/null

Copy the test scripts into the container and run the Python unit tests for
scripts/signconfig.py:

  $ docker cp "$TESTDIR/external-signing-tests.sh" ext-signing-test:/external-signing-tests.sh
  $ docker cp "$TESTDIR/../../test_signconfig.py" ext-signing-test:/test_signconfig.py
  $ docker exec ext-signing-test python3 -m unittest /test_signconfig.py > /dev/null 2>&1 && echo "signconfig unit tests OK"
  signconfig unit tests OK

Run the apk-tools MR !444 signing regression suite for deflate/zstd failure
atomicity and mixed-input multi-file handling:

  $ docker exec ext-signing-test /external-signing-tests.sh test-adbsign /tmp/ext-adbsign
  adbsign external signing regression suite OK

Run end-to-end openwrt-signer daemon tests (external APK + daemon GPG in both
phase1 and phase2 configs, transitional dual-signing rotation overlap,
immutable pubkey snapshot TOCTOU resistance, and daemon restart survival):

  $ docker exec ext-signing-test /external-signing-tests.sh test-daemon-and-rotation /tmp/ext-daemon
  daemon, rotation, TOCTOU snapshot, and restart survival OK

Run fail-closed signall.sh failure-injection tests (ensuring every error exits
non-zero and preserves the original tarball byte-for-byte):

  $ docker exec ext-signing-test /external-signing-tests.sh test-fail-closed /tmp/ext-fail
  signall.sh fail-closed suite OK

Verify phase1/master.cfg and phase2/master.cfg enablement gates and strict
config-load rejection of incomplete external signing settings:

  $ docker exec ext-signing-test /external-signing-tests.sh test-master-cfg-gates /tmp/ext-cfg 2> /dev/null
  master.cfg gates and validation OK

Copy verification artifacts out of the master container:

  $ rm -rf "$CRAMTMP/ext-verify"
  $ docker cp ext-signing-test:/tmp/ext-daemon/verify "$CRAMTMP/ext-verify"

Pull the OpenWrt device rootfs images:

  $ for image_tag in x86-64-main x86-64-openwrt-25.12 x86-64-25.12.6; do
  >   docker pull --quiet "ghcr.io/openwrt/rootfs:$image_tag" > /dev/null \
  >     && echo "$image_tag pulled"
  > done
  x86-64-main pulled
  x86-64-openwrt-25.12 pulled
  x86-64-25.12.6 pulled

Verify dual-signed and daemon-signed indexes against real OpenWrt rootfs images
(old-only, new-only, and combined keyrings) plus negative tamper control:

  $ for image_tag in x86-64-main x86-64-openwrt-25.12 x86-64-25.12.6; do
  >   tar -C "$CRAMTMP/ext-verify" -cf - . | docker run --rm -i "ghcr.io/openwrt/rootfs:$image_tag" sh -eu -c '
  >     mkdir -p /tmp/v
  >     tar -C /tmp/v -xf -
  >     apk verify --keys-dir /tmp/v/keys_old /tmp/v/dual.adb > /dev/null
  >     apk verify --keys-dir /tmp/v/keys_new /tmp/v/dual.adb > /dev/null
  >     apk verify --keys-dir /tmp/v/keys_both /tmp/v/dual.adb > /dev/null
  >     apk verify --keys-dir /tmp/v/keys_new /tmp/v/new_only.adb > /dev/null
  >     if apk verify --keys-dir /tmp/v/keys_both /tmp/v/tampered.adb > /dev/null 2>&1; then
  >       exit 1
  >     fi
  >   ' && echo "$image_tag rotation verify OK"
  > done
  x86-64-main rotation verify OK
  x86-64-openwrt-25.12 rotation verify OK
  x86-64-25.12.6 rotation verify OK

Simulate a pre-migration device upgrade on x86-64-main: start with ONLY the old
public key trusted, install openwrt-keyring from the dual-signed overlap repo,
then switch to the new-key-only repo after overlap ends:

  $ tar -C "$CRAMTMP/ext-verify" -cf - . | docker run --rm -i ghcr.io/openwrt/rootfs:x86-64-main sh -eu -c '
  >   mkdir -p /tmp/v /tmp/repo_dual /tmp/repo_new /tmp/devroot/etc/apk/keys
  >   tar -C /tmp/v -xf -
  >   cp /tmp/v/dual.adb /tmp/repo_dual/packages.adb
  >   cp /tmp/v/new_only.adb /tmp/repo_new/packages.adb
  >   cp /tmp/v/hello-1.0-r0.apk /tmp/v/openwrt-keyring-2.0-r0.apk /tmp/repo_dual/
  >   cp /tmp/v/hello-1.0-r0.apk /tmp/v/openwrt-keyring-2.0-r0.apk /tmp/repo_new/
  >   cp /tmp/v/keys_old/old.pub /tmp/devroot/etc/apk/keys/old.pub
  >   apk --root /tmp/devroot --arch x86_64 --initdb add --no-cache --repository /tmp/repo_dual/packages.adb openwrt-keyring > /dev/null 2>&1
  >   test -f /tmp/devroot/etc/apk/keys/new.pub
  >   apk --root /tmp/devroot --arch x86_64 --no-cache --repository /tmp/repo_new/packages.adb search hello | grep -q "^hello-1\.0-r0$"
  > ' && echo "pre-migration keyring upgrade OK"
  pre-migration keyring upgrade OK

Remove the test container:

  $ docker rm --force --volumes ext-signing-test > /dev/null
  $ rm -rf "$CRAMTMP/ext-verify"
