#!/bin/sh
set -eu

if [ "$(id -u)" != "0" ]; then
    echo "Run as root." >&2
    exit 1
fi

SRC_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
echo "=== C-NAT Gateway Offline Installer (source: $SRC_DIR) ==="

echo "[1/7] Checking offline Alpine packages (nftables, iproute2, iproute2-ss, tcpdump, curl)..."
NEED_PKGS=""
for p in nftables iproute2 iproute2-ss tcpdump curl libcap2; do
    if ! apk info -e "$p" >/dev/null 2>&1; then
        NEED_PKGS="$NEED_PKGS $p"
    fi
done

if [ -n "$NEED_PKGS" ]; then
    APK_REPO=""
    for d in /media/cdrom/apks /media/sr0/apks /mnt/alpine-iso/apks; do
        if [ -d "$d" ]; then
            APK_REPO="$d"
            break
        fi
    done
    if [ -z "$APK_REPO" ]; then
        mkdir -p /mnt/alpine-iso
        for dev in /dev/sr0 /dev/sr1; do
            if [ -b "$dev" ] && mount -o ro "$dev" /mnt/alpine-iso 2>/dev/null; then
                if [ -d /mnt/alpine-iso/apks ]; then
                    APK_REPO="/mnt/alpine-iso/apks"
                    break
                fi
                umount /mnt/alpine-iso 2>/dev/null || true
            fi
        done
    fi
    if [ -z "$APK_REPO" ]; then
        echo "ERROR: Missing packages:$NEED_PKGS" >&2
        echo "Attach alpine-extended-3.24.4-x86_64.iso to CD/DVD and re-run." >&2
        exit 1
    fi
    echo "Installing offline from $APK_REPO:$NEED_PKGS"
    apk add --no-network --repository "$APK_REPO" $NEED_PKGS
    umount /mnt/alpine-iso 2>/dev/null || true
else
    echo "All required packages already installed."
fi

echo "[2/7] Creating dedicated non-root system user _mihomo..."
if ! id _mihomo >/dev/null 2>&1; then
    addgroup -S _mihomo
    adduser -S -D -H -s /sbin/nologin -G _mihomo _mihomo
fi

echo "[3/7] Installing mihomo v1.19.34 binary..."
install -d -m 755 /usr/local/bin /usr/local/sbin /etc/cnat /etc/mihomo /etc/sysctl.d
install -m 755 -o root -g root "$SRC_DIR/bin/mihomo" /usr/local/bin/mihomo
/usr/local/bin/mihomo -v

echo "[4/7] Installing sysctl, nftables, and Mihomo config..."
install -m 644 -o root -g root "$SRC_DIR/etc/sysctl.d/99-cnat-gateway.conf" /etc/sysctl.d/99-cnat-gateway.conf
install -m 640 -o root -g root "$SRC_DIR/etc/cnat/nftables.nft" /etc/cnat/nftables.nft
chown root:_mihomo /etc/mihomo
chmod 750 /etc/mihomo
if [ ! -f /etc/mihomo/config.yaml ]; then
    install -m 640 -o root -g _mihomo "$SRC_DIR/etc/mihomo/config.yaml.template" /etc/mihomo/config.yaml
else
    echo "Keeping existing /etc/mihomo/config.yaml (template saved as config.yaml.template)"
    install -m 640 -o root -g _mihomo "$SRC_DIR/etc/mihomo/config.yaml.template" /etc/mihomo/config.yaml.template
fi

echo "[5/7] Installing OpenRC services and helper tools..."
install -m 755 -o root -g root "$SRC_DIR/etc/init.d/cnat-firewall" /etc/init.d/cnat-firewall
install -m 755 -o root -g root "$SRC_DIR/etc/init.d/cnat-mihomo" /etc/init.d/cnat-mihomo
install -m 755 -o root -g root "$SRC_DIR/usr/local/sbin/cnat-set-secret" /usr/local/sbin/cnat-set-secret
install -m 755 -o root -g root "$SRC_DIR/usr/local/sbin/cnat-refresh-ip" /usr/local/sbin/cnat-refresh-ip
install -m 755 -o root -g root "$SRC_DIR/usr/local/sbin/cnat-verify" /usr/local/sbin/cnat-verify

echo "[6/7] Ensuring stock nftables is disabled and eth0 is NOT in /etc/network/interfaces..."
if [ -f /etc/init.d/nftables ]; then
    rc-update del nftables default 2>/dev/null || true
    rc-update del nftables boot 2>/dev/null || true
fi
if grep -q 'eth0' /etc/network/interfaces; then
    echo "WARNING: eth0 found in /etc/network/interfaces! Remove eth0 from it before enabling WAN." >&2
fi
rc-update add cnat-firewall default
rc-update add cnat-mihomo default

echo "[7/7] Validating nftables syntax and applying sysctl (keeping eth0 DOWN for now)..."
sysctl -p /etc/sysctl.d/99-cnat-gateway.conf
nft -c -f /etc/cnat/nftables.nft

echo ""
echo "=== INSTALL COMPLETE ==="
echo "Next steps:"
echo "  1. Run: cnat-set-secret    (enter your upstream proxy password safely)"
echo "  2. When ready to attach WAN: enable Network Adapter (NAT) in VMware"
echo "  3. Start services: rc-service cnat-firewall start && rc-service cnat-mihomo start"
echo "  4. Verify everything: cnat-verify"
