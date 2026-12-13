#!/bin/sh
# Installs the podkop fork (with VPN subscription support) on OpenWrt 25.12+
# (apk-based). Runtime deps (sing-box >= 1.12, jq, curl, coreutils-base64)
# are installed automatically when missing.
# Run on the router:  sh install-fork.sh
set -eu

REPO="beeline09/podkop"
HWID_SEED="3e77d8b31ec9ec43"   # already-registered Щука device
SB_VERSION="1.12.17"           # known-good sing-box for older OpenWrt feeds

fetch() {
    (curl -sL --connect-timeout 10 --max-time 60 "$1" 2>/dev/null) || \
    (uclient-fetch -O - "$1" 2>/dev/null)
}

say() { echo "==> $*"; }

ARCH="$(uname -m)"
case "$ARCH" in
aarch64) SB_ARCH="linux-arm64" ;;
x86_64)  SB_ARCH="linux-amd64" ;;
*)       SB_ARCH="linux-arm64" ;;
esac

say "fetching the latest fork release"
RELEASE_JSON="$(fetch "https://api.github.com/repos/$REPO/releases/latest")"
TAG="$(echo "$RELEASE_JSON" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n1)"
[ -n "$TAG" ] || { echo "ERROR: cannot determine the latest release"; exit 1; }
say "release: $TAG"

mkdir -p /tmp/fork-install
cd /tmp/fork-install

echo "$RELEASE_JSON" | grep -o '"browser_download_url": *"[^"]*\.apk"' \
    | sed 's/.*"\(https[^"]*\)"/\1/' > urls.txt
[ -s urls.txt ] || { echo "ERROR: no .apk assets in the release"; exit 1; }

n=0
while IFS= read -r u; do
    n=$((n + 1))
    say "downloading $(basename "$u")"
    fetch "$u" > "pkg$n.apk" || { echo "ERROR: download failed"; exit 1; }
done < urls.txt

say "installing packages"
apk add --allow-untrusted /tmp/fork-install/pkg*.apk 2>&1 | tail -2

say "installing runtime deps"
apk update >/dev/null 2>&1 || true
apk add jq curl coreutils-base64 bind-dig >/dev/null 2>&1 || true

if ! command -v sing-box >/dev/null 2>&1; then
    say "sing-box not found, installing $SB_VERSION ($SB_ARCH)"
    fetch "https://github.com/SagerNet/sing-box/releases/download/v$SB_VERSION/sing-box-$SB_VERSION-$SB_ARCH.tar.gz" > sb.tgz
    tar -xzf sb.tgz
    SB_DIR="$(find /tmp/fork-install -type d -name "*$SB_ARCH*" | head -n1)"
    cp "$SB_DIR/sing-box" /usr/bin/sing-box && chmod +x /usr/bin/sing-box
fi

if [ ! -x /etc/init.d/sing-box ]; then
    cat > /etc/init.d/sing-box <<'INIT'
#!/bin/sh /etc/rc.common
USE_PROCD=1
START=99
start_service() {
    procd_open_instance
    procd_set_param command /usr/bin/sing-box run -c /etc/sing-box/config.json
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_set_param respawn
    procd_close_instance
}
INIT
    chmod +x /etc/init.d/sing-box
    /etc/init.d/sing-box enable
fi

mkdir -p /etc/podkop
[ -s /etc/podkop/hwid ] || echo "$HWID_SEED" > /etc/podkop/hwid

/etc/init.d/rpcd restart >/dev/null 2>&1

say "готово: podkop $TAG установлен"
say "HWID: $(cat /etc/podkop/hwid 2>/dev/null)"
say "откройте LuCI -> Services -> Подписки и добавьте подписку"
say "если ссылка не открывается через VPN - в мастере выберите 'Только напрямую'"
