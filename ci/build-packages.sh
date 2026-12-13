#!/bin/sh
# Builds podkop + luci-app-podkop (+ ru i18n) apk packages inside the
# itdoginfo/openwrt-sdk-apk container. The repo root is mounted at /src.
# Package DEPENDS are stripped for the build: runtime deps (sing-box, jq,
# curl, ...) are installed by the user's router, not baked into the package.
set -eu

B=/builder
SRC=/src/podkop
OUT=/src/out
JOBS="${JOBS:-$(nproc)}"

mkdir -p "$B/package/feeds/utilities" "$B/package/feeds/luci" "$OUT"

rm -rf "$B/package/feeds/utilities/podkop" "$B/package/feeds/luci/luci-app-podkop"
cp -R "$SRC/podkop" "$B/package/feeds/utilities/podkop"
cp -R "$SRC/luci-app-podkop" "$B/package/feeds/luci/luci-app-podkop"

sed -i 's/^[[:space:]]*DEPENDS:=+sing-box.*/\tDEPENDS:=/' "$B/package/feeds/utilities/podkop/Makefile"
sed -i 's/^LUCI_DEPENDS:=.*/LUCI_DEPENDS:=/' "$B/package/feeds/luci/luci-app-podkop/Makefile"

cd "$B"
[ -s .config ] || make defconfig >/dev/null

rm -f "$B"/bin/packages/*/*/podkop*.apk "$B"/bin/packages/*/*/luci-app-podkop*.apk "$B"/bin/packages/*/*/luci-i18n-podkop*.apk

make package/podkop/compile -j"$JOBS" V=s > /tmp/build-podkop.log 2>&1 || { tail -n 50 /tmp/build-podkop.log; exit 1; }
make package/luci-app-podkop/compile -j"$JOBS" V=s > /tmp/build-luci.log 2>&1 || { tail -n 50 /tmp/build-luci.log; exit 1; }

find "$B/bin/packages" -name '*.apk' -exec cp {} "$OUT/" \;
echo "=== built apks ==="
ls -la "$OUT"
