#!/usr/bin/env bash
# Runs inside the live ISO VM (test only): turn the wired NIC into the "internet"
# behind a simulated Wi-Fi access point. After this the root namespace has only
# a client radio (mac80211_hwsim) and no wired connectivity.
set -Eeuo pipefail
SSID=${WIFI_SSID:-autoinstall-test}
PASS=${WIFI_PASS:-testpass123}

# Tools first, while the wired NIC still works.
for i in $(seq 1 180); do
    case "$(systemctl is-active pacman-init.service 2>/dev/null || true)" in active|failed|"") break ;; esac
    sleep 1
done
pacman -Sy --noconfirm --needed hostapd dnsmasq iw nftables >/dev/null
# iwd would otherwise grab/recreate interfaces while the radios are being split.
systemctl stop iwd
modprobe mac80211_hwsim radios=2
sleep 2
mapfile -t phys < <(iw dev | awk '/^phy#/ {gsub("#","");print $1}')
[ "${#phys[@]}" -ge 2 ] || { echo "expected 2 hwsim phys, got ${#phys[@]}" >&2; exit 1; }
AP_PHY=${phys[1]}
AP_IF=$(iw dev | awk -v p="phy#${AP_PHY#phy}" '$0==p {f=1;next} f && $1=="Interface" {print $2; exit}')
WAN=$(ip -o link show | awk -F': ' '$2 ~ /^(en|eth)/ {print $2; exit}')
[ -n "$AP_IF" ] && [ -n "$WAN" ] || { echo "cannot find AP interface or wired NIC" >&2; exit 1; }
WAN_ADDR=$(ip -4 -o addr show dev "$WAN" | awk '{print $4; exit}')
WAN_GW=$(ip -4 route show default dev "$WAN" | awk '{print $3; exit}')
[ -n "$WAN_ADDR" ] && [ -n "$WAN_GW" ] || { echo "wired NIC has no address/gateway" >&2; exit 1; }

cat >/run/hostapd-test.conf <<CONF
interface=$AP_IF
driver=nl80211
ssid=$SSID
hw_mode=g
channel=6
wpa=2
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
wpa_passphrase=$PASS
CONF

cat >/run/uplink-ns.sh <<'NSSCRIPT'
set -Eeuo pipefail
AP_IF=$1 WAN=$2 WAN_ADDR=$3 WAN_GW=$4
ip link set lo up
ip link set "$WAN" up
ip addr add "$WAN_ADDR" dev "$WAN"
ip route add default via "$WAN_GW" dev "$WAN"
ip link set "$AP_IF" up
ip addr add 192.168.50.1/24 dev "$AP_IF"
sysctl -qw net.ipv4.ip_forward=1
nft add table ip nat
nft 'add chain ip nat post { type nat hook postrouting priority 100; }'
nft add rule ip nat post oifname "$WAN" masquerade
hostapd -B -P /run/hostapd-test.pid /run/hostapd-test.conf >/run/hostapd-test.log 2>&1
dnsmasq --interface="$AP_IF" --bind-interfaces --except-interface=lo \
    --dhcp-range=192.168.50.10,192.168.50.50,12h \
    --dhcp-option=option:router,192.168.50.1 --dhcp-option=option:dns-server,10.0.2.3 \
    --no-resolv --no-hosts --port=0 --pid-file=/run/dnsmasq-test.pid \
    --dhcp-leasefile=/run/dnsmasq-test.leases
NSSCRIPT

ip netns add uplink
iw phy "$AP_PHY" set netns name uplink
ip link set "$WAN" netns uplink
ip netns exec uplink bash /run/uplink-ns.sh "$AP_IF" "$WAN" "$WAN_ADDR" "$WAN_GW"
systemctl start iwd
sleep 3
echo "wifi-setup: AP '$SSID' up on $AP_IF (namespace uplink); wired NIC $WAN moved away"
