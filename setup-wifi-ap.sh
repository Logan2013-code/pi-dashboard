#!/bin/bash
set -euo pipefail

# WiFi Access Point setup for Raspberry Pi 4B
# Ethernet in -> WiFi out (5GHz 802.11ac)

echo "========================================"
echo "  WiFi Access Point Setup - Pi 4B"
echo "========================================"
echo

# --- Check root ---
if [ "$EUID" -ne 0 ]; then
    echo "Dit script moet als root draaien: sudo bash setup-wifi-ap.sh"
    exit 1
fi

# --- Defaults (can be overridden with env vars) ---
AP_SSID="${AP_SSID:-PiDash-WiFi}"
AP_PASS="${AP_PASS:-}"
AP_CHANNEL="${AP_CHANNEL:-36}"
AP_BAND="${AP_BAND:-5}"
AP_IP="${AP_IP:-192.168.4.1}"
AP_DHCP_START="${AP_DHCP_START:-192.168.4.10}"
AP_DHCP_END="${AP_DHCP_END:-192.168.4.100}"
AP_COUNTRY="${AP_COUNTRY:-NL}"

# --- Interactive config ---
echo "WiFi Access Point configuratie"
echo "------------------------------"
echo

read -rp "WiFi naam (SSID) [$AP_SSID]: " input
AP_SSID="${input:-$AP_SSID}"

if [ -z "$AP_PASS" ]; then
    while true; do
        read -rsp "WiFi wachtwoord (min 8 tekens): " AP_PASS
        echo
        if [ "${#AP_PASS}" -ge 8 ]; then
            break
        fi
        echo "Wachtwoord moet minimaal 8 tekens zijn."
    done
fi

read -rp "Band [5]GHz of [2].4GHz [$AP_BAND]: " input
AP_BAND="${input:-$AP_BAND}"

if [ "$AP_BAND" = "5" ]; then
    AP_HW_MODE="a"
    AP_CHANNEL="${AP_CHANNEL:-36}"
    read -rp "Kanaal (36/40/44/48 aanbevolen) [$AP_CHANNEL]: " input
    AP_CHANNEL="${input:-$AP_CHANNEL}"
else
    AP_HW_MODE="g"
    AP_CHANNEL="6"
    read -rp "Kanaal (1-11) [$AP_CHANNEL]: " input
    AP_CHANNEL="${input:-$AP_CHANNEL}"
fi

read -rp "Land code [$AP_COUNTRY]: " input
AP_COUNTRY="${input:-$AP_COUNTRY}"

echo
echo "Configuratie:"
echo "  SSID:     $AP_SSID"
echo "  Band:     ${AP_BAND}GHz"
echo "  Kanaal:   $AP_CHANNEL"
echo "  IP:       $AP_IP"
echo "  DHCP:     $AP_DHCP_START - $AP_DHCP_END"
echo "  Land:     $AP_COUNTRY"
echo
read -rp "Doorgaan? [J/n] " confirm
if [[ "$confirm" =~ ^[Nn] ]]; then
    echo "Geannuleerd."
    exit 0
fi

# --- Install packages ---
echo
echo "[1/7] Pakketten installeren..."
apt-get update -qq
apt-get install -y -qq hostapd dnsmasq iptables-persistent netfilter-persistent > /dev/null 2>&1 || \
    apt-get install -y -qq hostapd dnsmasq iptables > /dev/null

# --- Stop services during config ---
echo "[2/7] Services stoppen voor configuratie..."
systemctl stop hostapd 2>/dev/null || true
systemctl stop dnsmasq 2>/dev/null || true

# --- Unblock WiFi ---
rfkill unblock wlan 2>/dev/null || true

# --- Configure static IP for wlan0 ---
echo "[3/7] Statisch IP instellen voor wlan0..."

# Remove any existing wlan0 static config from dhcpcd
if [ -f /etc/dhcpcd.conf ]; then
    sed -i '/^# PiDash WiFi AP/,/^$/d' /etc/dhcpcd.conf
    cat >> /etc/dhcpcd.conf << EOF

# PiDash WiFi AP
interface wlan0
    static ip_address=${AP_IP}/24
    nohook wpa_supplicant
EOF
fi

# Also set up via systemd-networkd as fallback (for newer Pi OS)
mkdir -p /etc/systemd/network
cat > /etc/systemd/network/10-wlan0-ap.network << EOF
[Match]
Name=wlan0

[Network]
Address=${AP_IP}/24
DHCPServer=false
EOF

# --- Configure hostapd ---
echo "[4/7] hostapd configureren (${AP_BAND}GHz)..."
cat > /etc/hostapd/hostapd.conf << EOF
interface=wlan0
driver=nl80211

ssid=${AP_SSID}
country_code=${AP_COUNTRY}

hw_mode=${AP_HW_MODE}
channel=${AP_CHANNEL}
EOF

if [ "$AP_BAND" = "5" ]; then
    cat >> /etc/hostapd/hostapd.conf << EOF

# 802.11ac (WiFi 5) - max performance
ieee80211n=1
ieee80211ac=1
wmm_enabled=1

# 80MHz channel width for max speed
ht_capab=[HT40+][SHORT-GI-20][SHORT-GI-40][DSSS_CCK-40]
vht_capab=[SHORT-GI-80][MAX-MPDU-11454]
vht_oper_chwidth=1
vht_oper_centr_freq_seg0_idx=$((AP_CHANNEL + 6))
EOF
else
    cat >> /etc/hostapd/hostapd.conf << EOF

# 802.11n (WiFi 4)
ieee80211n=1
wmm_enabled=1
ht_capab=[HT40][SHORT-GI-20][SHORT-GI-40][DSSS_CCK-40]
EOF
fi

cat >> /etc/hostapd/hostapd.conf << EOF

# Security - WPA2
auth_algs=1
wpa=2
wpa_passphrase=${AP_PASS}
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP

# Performance
max_num_sta=20
EOF

# Point hostapd to config
sed -i 's|^#\?DAEMON_CONF=.*|DAEMON_CONF="/etc/hostapd/hostapd.conf"|' /etc/default/hostapd 2>/dev/null || true

# --- Configure dnsmasq ---
echo "[5/7] dnsmasq configureren (DHCP server)..."

# Backup original config
if [ -f /etc/dnsmasq.conf ] && [ ! -f /etc/dnsmasq.conf.orig ]; then
    cp /etc/dnsmasq.conf /etc/dnsmasq.conf.orig
fi

cat > /etc/dnsmasq.d/pidash-ap.conf << EOF
interface=wlan0
listen-address=${AP_IP}
bind-interfaces
no-resolv
server=8.8.8.8
server=8.8.4.4
dhcp-range=${AP_DHCP_START},${AP_DHCP_END},255.255.255.0,24h
dhcp-option=option:dns-server,8.8.8.8,8.8.4.4
dhcp-option=option:router,${AP_IP}
dhcp-authoritative
EOF

# --- Enable IP forwarding ---
echo "[6/7] IP forwarding en NAT instellen..."

if [ -f /etc/sysctl.conf ]; then
    sed -i 's/^#\?net.ipv4.ip_forward=.*/net.ipv4.ip_forward=1/' /etc/sysctl.conf
else
    echo "net.ipv4.ip_forward=1" > /etc/sysctl.conf
fi
sysctl -w net.ipv4.ip_forward=1 > /dev/null

# NAT: forward WiFi traffic to ethernet
iptables -t nat -C POSTROUTING -o eth0 -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
iptables -C FORWARD -i wlan0 -o eth0 -j ACCEPT 2>/dev/null || \
    iptables -A FORWARD -i wlan0 -o eth0 -j ACCEPT
iptables -C FORWARD -i eth0 -o wlan0 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
    iptables -A FORWARD -i eth0 -o wlan0 -m state --state RELATED,ESTABLISHED -j ACCEPT

# Save iptables rules
iptables-save > /etc/iptables/rules.v4 2>/dev/null || \
    mkdir -p /etc/iptables && iptables-save > /etc/iptables/rules.v4

# --- Save AP config for dashboard ---
INSTALL_DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$INSTALL_DIR/data"
cat > "$INSTALL_DIR/data/wifi_ap.json" << EOF
{
    "ssid": "${AP_SSID}",
    "band": "${AP_BAND}GHz",
    "channel": ${AP_CHANNEL},
    "ip": "${AP_IP}",
    "dhcp_start": "${AP_DHCP_START}",
    "dhcp_end": "${AP_DHCP_END}",
    "country": "${AP_COUNTRY}",
    "enabled": true
}
EOF

# --- Enable and start services ---
echo "[7/7] Services starten..."

# Ensure wlan0 has the static IP before starting dnsmasq
ip link set wlan0 up 2>/dev/null || true
ip addr flush dev wlan0 2>/dev/null || true
ip addr add ${AP_IP}/24 dev wlan0 2>/dev/null || true

# Stop wpa_supplicant on wlan0 so hostapd can use it
systemctl stop wpa_supplicant 2>/dev/null || true
killall wpa_supplicant 2>/dev/null || true

systemctl unmask hostapd 2>/dev/null || true
systemctl enable hostapd
systemctl enable dnsmasq
systemctl restart dhcpcd 2>/dev/null || true
sleep 1
systemctl restart hostapd
sleep 1
systemctl restart dnsmasq

# --- Verify ---
echo
sleep 2
if systemctl is-active --quiet hostapd; then
    echo "========================================"
    echo "  WiFi Access Point is ACTIEF!"
    echo "========================================"
    echo
    echo "  Netwerk:   $AP_SSID"
    echo "  Band:      ${AP_BAND}GHz (kanaal $AP_CHANNEL)"
    echo "  Gateway:   $AP_IP"
    echo "  DHCP:      $AP_DHCP_START - $AP_DHCP_END"
    echo
    echo "  Verbind je apparaten met '$AP_SSID'"
    echo "  en gebruik het wachtwoord dat je hebt ingesteld."
    echo
    echo "  Dashboard: http://$AP_IP:8080"
    echo "========================================"
else
    echo "========================================"
    echo "  WAARSCHUWING: hostapd kon niet starten"
    echo "========================================"
    echo
    echo "  Mogelijke oorzaken:"
    echo "  - 5GHz wordt niet ondersteund op dit kanaal"
    echo "  - WiFi wordt al gebruikt door wpa_supplicant"
    echo
    echo "  Probeer: sudo journalctl -u hostapd -n 30"
    echo
    echo "  Tips:"
    echo "  - Probeer kanaal 36, 40, 44 of 48 voor 5GHz"
    echo "  - Of draai opnieuw met AP_BAND=2 voor 2.4GHz"
    echo "========================================"
    exit 1
fi
