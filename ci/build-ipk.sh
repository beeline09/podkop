#!/bin/sh
# Builds podkop + luci-app-podkop ipk packages inside the official
# openwrt/sdk:x86_64-v24.10.6 container (EXPERIMENTAL: requires sing-box
# >= 1.12 installed separately, e.g. via the upstream install script).
set -eu

B=/builder
SRC=/src/podkop
OUT=/src/out
JOBS="${JOBS:-2}"

cd "$B"
./scripts/feeds update -a > /tmp/feeds.log 2>&1 || { tail -20 /tmp/feeds.log; exit 1; }
./scripts/feeds install luci-base > /tmp/feeds2.log 2>&1 || true
mkdir -p package/feeds/utilities package/feeds/luci

rm -rf package/feeds/utilities/podkop package/feeds/luci/luci-app-podkop
cp -R "$SRC/podkop" package/feeds/utilities/podkop
cp -R "$SRC/luci-app-podkop" package/feeds/luci/luci-app-podkop

make defconfig > /dev/null

make package/podkop/compile package/luci-app-podkop/compile -j"$JOBS" V=s > /tmp/build-ipk.log 2>&1 || { tail -n 50 /tmp/build-ipk.log; exit 1; }

mkdir -p "$OUT"
find "$B/bin/packages" -name 'podkop*.ipk' -o -name 'luci-app-podkop*.ipk' -o -name 'luci-i18n-podkop*.ipk' | while IFS= read -r f; do cp "$f" "$OUT/"; done
echo "=== built ipks ==="
ls -la "$OUT"
