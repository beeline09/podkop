#!/bin/sh
# Builds podkop + luci-app-podkop (+ ru i18n) apk packages inside the
# official public openwrt/sdk:x86_64-v25.12.6 container.
# The repo root is mounted at /src. DEPENDS are stripped for the build:
# runtime deps (sing-box, jq, curl, ...) are installed on the user's router.
set -eu

B=/builder
SRC=/src
OUT=/src/out
JOBS="${JOBS:-$(nproc)}"

cd "$B"
./scripts/feeds update -a > /tmp/feeds.log 2>&1 || { tail -20 /tmp/feeds.log; exit 1; }
./scripts/feeds install luci-base > /tmp/feeds2.log 2>&1 || true
mkdir -p package/feeds/utilities package/feeds/luci

rm -rf package/feeds/utilities/podkop package/feeds/luci/luci-app-podkop
cp -R "$SRC/podkop" package/feeds/utilities/podkop
cp -R "$SRC/luci-app-podkop" package/feeds/luci/luci-app-podkop

# strip DEPENDS: runtime deps are installed on the router (README covers it)
sed -i 's/^[[:space:]]*DEPENDS:=+sing-box.*/\tDEPENDS:=/' package/feeds/utilities/podkop/Makefile
sed -i 's/^LUCI_DEPENDS:=.*/LUCI_DEPENDS:=/' package/feeds/luci/luci-app-podkop/Makefile

[ -s .config ] || make defconfig >/dev/null

rm -f bin/packages/*/*/podkop*.apk bin/packages/*/*/luci-app-podkop*.apk bin/packages/*/*/luci-i18n-podkop*.apk

make package/podkop/compile -j"$JOBS" V=s > /tmp/build-podkop.log 2>&1 || { tail -n 50 /tmp/build-podkop.log; exit 1; }
make package/luci-app-podkop/compile -j"$JOBS" V=s > /tmp/build-luci.log 2>&1 || { tail -n 50 /tmp/build-luci.log; exit 1; }

mkdir -p "$OUT"
find bin/packages -name '*.apk' -exec cp {} "$OUT/" \;
echo "=== built apks ==="
ls -la "$OUT"
