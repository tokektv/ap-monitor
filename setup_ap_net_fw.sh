#!/bin/sh

ALIAS_CIDR="192.168.12.1/24"
ADMIN_IP=""
MODE="install"

show_help() {
    echo "Pemakaian: sh $0 [OPSI]"
    echo ""
    echo "Opsi:"
    echo "  --admin-ip IP       Alamat IPv4 admin yang diizinkan (default: deteksi otomatis atau 192.168.6.100)"
    echo "  --alias IP/PREFIX   IP alias manajemen AP di interface LAN (default: 192.168.12.1/24)"
    echo "  --uninstall         Hapus IP alias dan aturan firewall AP"
    echo "  -h, --help          Tampilkan bantuan ini"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --uninstall|uninstall)
            MODE="uninstall"
            ;;
        --admin-ip)
            if [ $# -lt 2 ]; then
                echo "[GAGAL] Opsi --admin-ip butuh alamat IPv4."
                exit 1
            fi
            shift
            ADMIN_IP="$1"
            ;;
        --alias)
            if [ $# -lt 2 ]; then
                echo "[GAGAL] Opsi --alias butuh format IP/prefix, contoh: 192.168.12.1/24"
                exit 1
            fi
            shift
            ALIAS_CIDR="$1"
            ;;
        -h|--help)
            show_help
            exit 0
            ;;
        *)
            echo "Opsi tidak dikenal: $1"
            show_help
            exit 1
            ;;
    esac
    shift
done

valid_ip() {
    printf '%s\n' "$1" | awk -F'.' '
        NF != 4 { exit 1 }
        {
            for (i = 1; i <= 4; i++) {
                if ($i !~ /^[0-9]+$/) exit 1
                if (length($i) > 1 && substr($i, 1, 1) == "0") exit 1
                if ($i + 0 < 0 || $i + 0 > 255) exit 1
            }
        }
    '
}

mask_to_cidr() {
    printf '%s\n' "$1" | awk -F'.' '
        NF != 4 { exit 1 }
        {
            bits = 0
            seen_zero = 0
            for (i = 1; i <= 4; i++) {
                o = $i + 0
                if ($i !~ /^[0-9]+$/ || o < 0 || o > 255) exit 1
                for (b = 7; b >= 0; b--) {
                    p = 1
                    for (k = 0; k < b; k++) p *= 2
                    bit = int(o / p) % 2
                    if (bit == 1) {
                        if (seen_zero) exit 1
                        bits++
                    } else {
                        seen_zero = 1
                    }
                }
            }
            print bits
        }
    '
}

cidr_to_net() {
    printf '%s\n' "$1" | awk -F'/' '
        NF != 2 { exit 1 }
        {
            ip = $1; pfx = $2 + 0
            if ($2 !~ /^[0-9]+$/ || pfx < 0 || pfx > 32) exit 1
            n = split(ip, o, ".")
            if (n != 4) exit 1
            rem = pfx
            out = ""
            for (i = 1; i <= 4; i++) {
                if (o[i] !~ /^[0-9]+$/ || o[i] + 0 < 0 || o[i] + 0 > 255) exit 1
                val = o[i] + 0
                if (rem >= 8) {
                    net_o = val
                    rem -= 8
                } else if (rem <= 0) {
                    net_o = 0
                } else {
                    step = 1
                    for (k = 0; k < (8 - rem); k++) step *= 2
                    net_o = int(val / step) * step
                    rem = 0
                }
                out = (i == 1 ? net_o : out "." net_o)
            }
            print out "/" pfx
        }
    '
}

del_by_name() {
    SEC_NAME="$1"
    while :; do
        SEC=$(uci show firewall 2>/dev/null | sed -n "s/^\(firewall\.[^.=]*\)\.name='${SEC_NAME}'$/\1/p" | head -n1)
        [ -z "$SEC" ] && break
        uci -q delete "$SEC" || break
    done
}

case "$ALIAS_CIDR" in
    */*)
        ALIAS_IP="${ALIAS_CIDR%/*}"
        ALIAS_PFX="${ALIAS_CIDR#*/}"
        ;;
    *)
        echo "[GAGAL] Format --alias harus IP/prefix, contoh: 192.168.12.1/24"
        exit 1
        ;;
esac

if ! valid_ip "$ALIAS_IP"; then
    echo "[GAGAL] Alamat IP alias tidak valid: $ALIAS_IP"
    exit 1
fi

AP_SUBNET=$(cidr_to_net "$ALIAS_CIDR")
if [ -z "$AP_SUBNET" ]; then
    echo "[GAGAL] Prefix CIDR alias tidak valid: $ALIAS_CIDR"
    exit 1
fi

LAN_DEV=$(uci -q get network.lan.device)
[ -z "$LAN_DEV" ] && LAN_DEV="br-lan"

BACKUP_DIR="/root/backup_ap_net_fw_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$BACKUP_DIR"
cp -f /etc/config/network "$BACKUP_DIR/network"
cp -f /etc/config/firewall "$BACKUP_DIR/firewall"
echo "[OK] Backup tersimpan di $BACKUP_DIR"

if [ "$MODE" = "uninstall" ]; then
    echo "==> Menghapus setting alias AP dan rule firewall..."

    del_by_name "Allow-Admin-To-AP"
    del_by_name "Block-Clients-To-AP-Web"
    del_by_name "SNAT-Admin-To-AP"
    uci -q delete firewall.allow_admin_ap
    uci -q delete firewall.block_clients_ap_web
    uci -q delete firewall.snat_admin_ap

    if ! uci commit firewall; then
        cp -f "$BACKUP_DIR/firewall" /etc/config/firewall
        echo "[GAGAL] Commit firewall gagal, backup dipulihkan."
        exit 1
    fi

    if ! fw4 check >/tmp/fw4_check_ap.err 2>&1; then
        cat /tmp/fw4_check_ap.err
        rm -f /tmp/fw4_check_ap.err
        cp -f "$BACKUP_DIR/firewall" /etc/config/firewall
        echo "[GAGAL] Validasi fw4 gagal, backup dipulihkan."
        exit 1
    fi
    rm -f /tmp/fw4_check_ap.err
    fw4 reload
    echo "[OK] Rule firewall AP dihapus."

    CUR_IPADDR=$(uci -q get network.lan.ipaddr)
    MATCHED=""
    KEEP_COUNT=0
    for ENTRY in $CUR_IPADDR; do
        E_IP="${ENTRY%/*}"
        if [ "$E_IP" = "$ALIAS_IP" ]; then
            MATCHED="${MATCHED:+$MATCHED }$ENTRY"
        else
            KEEP_COUNT=$((KEEP_COUNT + 1))
        fi
    done

    if [ -n "$MATCHED" ]; then
        if [ "$KEEP_COUNT" -ge 1 ]; then
            for ENTRY in $MATCHED; do
                uci -q del_list network.lan.ipaddr="$ENTRY"
            done
            if ! uci commit network; then
                cp -f "$BACKUP_DIR/network" /etc/config/network
                echo "[GAGAL] Commit network gagal, backup dipulihkan."
                exit 1
            fi
            /etc/init.d/network reload
            echo "[OK] IP alias $ALIAS_IP dihapus dari network.lan."
        else
            echo "[SKIP] $ALIAS_IP satu-satunya IP di network.lan, tidak dihapus."
        fi
    else
        echo "[SKIP] IP alias $ALIAS_IP tidak ditemukan di network.lan."
    fi

    echo "=== UNINSTALL SELESAI ==="
    exit 0
fi

if [ -z "$ADMIN_IP" ]; then
    ADMIN_IP=$(uci -q get firewall.snat_admin_ap.src_ip)
fi
if [ -z "$ADMIN_IP" ]; then
    SEC_ALLOW=$(uci show firewall 2>/dev/null | sed -n "s/^\(firewall\.[^.=]*\)\.name='Allow-Admin-To-AP'$/\1/p" | head -n1)
    [ -n "$SEC_ALLOW" ] && ADMIN_IP=$(uci -q get "${SEC_ALLOW}.src_ip")
fi
if [ -z "$ADMIN_IP" ]; then
    ADMIN_IP="192.168.6.100"
    echo "[INFO] --admin-ip tidak diisi, pakai default $ADMIN_IP"
fi

if ! valid_ip "$ADMIN_IP"; then
    echo "[GAGAL] Alamat IP admin tidak valid: $ADMIN_IP"
    exit 1
fi

echo "==> Mengatur network.lan (alias $ALIAS_CIDR)..."
CUR_IPADDR=$(uci -q get network.lan.ipaddr)
CUR_NETMASK=$(uci -q get network.lan.netmask)

if [ -z "$CUR_IPADDR" ]; then
    echo "[GAGAL] network.lan.ipaddr kosong, proses dihentikan biar koneksi aman."
    exit 1
fi

DEF_PREFIX="24"
if [ -n "$CUR_NETMASK" ]; then
    P_TMP=$(mask_to_cidr "$CUR_NETMASK")
    if [ -n "$P_TMP" ]; then
        DEF_PREFIX="$P_TMP"
    else
        echo "[GAGAL] Netmask LAN tidak valid: $CUR_NETMASK"
        exit 1
    fi
fi

NEW_IP_LIST=""
FOUND_ALIAS=0
NET_CHANGED=0
[ -n "$CUR_NETMASK" ] && NET_CHANGED=1

for ENTRY in $CUR_IPADDR; do
    case "$ENTRY" in
        */*)
            E_IP="${ENTRY%/*}"
            NORM="$ENTRY"
            ;;
        *)
            E_IP="$ENTRY"
            NORM="${ENTRY}/${DEF_PREFIX}"
            NET_CHANGED=1
            ;;
    esac

    if [ "$E_IP" = "$ALIAS_IP" ]; then
        [ "$NORM" != "$ALIAS_CIDR" ] && NET_CHANGED=1
        if [ "$FOUND_ALIAS" -eq 0 ]; then
            NEW_IP_LIST="${NEW_IP_LIST:+$NEW_IP_LIST }$ALIAS_CIDR"
            FOUND_ALIAS=1
        else
            NET_CHANGED=1
        fi
    else
        NEW_IP_LIST="${NEW_IP_LIST:+$NEW_IP_LIST }$NORM"
    fi
done

if [ "$FOUND_ALIAS" -eq 0 ]; then
    NEW_IP_LIST="${NEW_IP_LIST:+$NEW_IP_LIST }$ALIAS_CIDR"
    NET_CHANGED=1
fi

if [ "$NET_CHANGED" -eq 1 ]; then
    uci -q delete network.lan.ipaddr
    uci -q delete network.lan.netmask
    for ENTRY in $NEW_IP_LIST; do
        uci add_list network.lan.ipaddr="$ENTRY"
    done
    if ! uci commit network; then
        cp -f "$BACKUP_DIR/network" /etc/config/network
        echo "[GAGAL] Commit network gagal, backup dipulihkan."
        exit 1
    fi
    /etc/init.d/network reload
    sleep 2
    echo "[OK] IP alias $ALIAS_CIDR ditambahkan ke network.lan."
else
    if ! ip -4 addr show dev "$LAN_DEV" 2>/dev/null | grep -q "$ALIAS_CIDR"; then
        /etc/init.d/network reload
        sleep 2
    fi
    echo "[SKIP] IP alias $ALIAS_CIDR sudah ada di network.lan."
fi

echo "==> Mengatur rule firewall (Allow, Block Web, SNAT)..."
del_by_name "Allow-Admin-To-AP"
del_by_name "Block-Clients-To-AP-Web"
del_by_name "SNAT-Admin-To-AP"
uci -q delete firewall.allow_admin_ap
uci -q delete firewall.block_clients_ap_web
uci -q delete firewall.snat_admin_ap

uci set firewall.allow_admin_ap=rule
uci set firewall.allow_admin_ap.name='Allow-Admin-To-AP'
uci set firewall.allow_admin_ap.family='ipv4'
uci set firewall.allow_admin_ap.src='lan'
uci set firewall.allow_admin_ap.dest='lan'
uci set firewall.allow_admin_ap.src_ip="$ADMIN_IP"
uci set firewall.allow_admin_ap.dest_ip="$AP_SUBNET"
uci set firewall.allow_admin_ap.target='ACCEPT'

uci set firewall.block_clients_ap_web=rule
uci set firewall.block_clients_ap_web.name='Block-Clients-To-AP-Web'
uci set firewall.block_clients_ap_web.family='ipv4'
uci set firewall.block_clients_ap_web.src='lan'
uci set firewall.block_clients_ap_web.dest='lan'
uci set firewall.block_clients_ap_web.dest_ip="$AP_SUBNET"
uci set firewall.block_clients_ap_web.dest_port='80 443'
uci set firewall.block_clients_ap_web.proto='tcp'
uci set firewall.block_clients_ap_web.target='DROP'

uci set firewall.snat_admin_ap=nat
uci set firewall.snat_admin_ap.name='SNAT-Admin-To-AP'
uci set firewall.snat_admin_ap.family='ipv4'
uci set firewall.snat_admin_ap.src='lan'
uci set firewall.snat_admin_ap.proto='all'
uci set firewall.snat_admin_ap.src_ip="$ADMIN_IP"
uci set firewall.snat_admin_ap.dest_ip="$AP_SUBNET"
uci set firewall.snat_admin_ap.target='SNAT'
uci set firewall.snat_admin_ap.snat_ip="$ALIAS_IP"

if ! uci commit firewall; then
    cp -f "$BACKUP_DIR/firewall" /etc/config/firewall
    echo "[GAGAL] Commit firewall gagal, backup dipulihkan."
    exit 1
fi

if ! fw4 check >/tmp/fw4_check_ap.err 2>&1; then
    echo "[GAGAL] Validasi fw4 gagal, backup dipulihkan:"
    cat /tmp/fw4_check_ap.err
    rm -f /tmp/fw4_check_ap.err
    cp -f "$BACKUP_DIR/firewall" /etc/config/firewall
    exit 1
fi
rm -f /tmp/fw4_check_ap.err
fw4 reload

echo ""
echo "=== VERIFIKASI ==="
if ip -4 addr show dev "$LAN_DEV" 2>/dev/null | grep -q "$ALIAS_CIDR"; then
    echo "[OK] $ALIAS_CIDR aktif di $LAN_DEV"
else
    echo "[CEK] $ALIAS_CIDR belum terlihat di $LAN_DEV, cek: ip -4 addr show dev $LAN_DEV"
fi

NFT_OUT=$(nft list ruleset 2>/dev/null)
LINE_ALLOW=$(printf '%s\n' "$NFT_OUT" | grep -n "Allow-Admin-To-AP" | head -n1 | cut -d: -f1)
LINE_BLOCK=$(printf '%s\n' "$NFT_OUT" | grep -n "Block-Clients-To-AP-Web" | head -n1 | cut -d: -f1)
LINE_SNAT=$(printf '%s\n' "$NFT_OUT" | grep -n "SNAT-Admin-To-AP" | head -n1 | cut -d: -f1)

if [ -n "$LINE_ALLOW" ] && [ -n "$LINE_BLOCK" ] && [ "$LINE_ALLOW" -lt "$LINE_BLOCK" ]; then
    echo "[OK] Allow-Admin-To-AP ada di atas Block-Clients-To-AP-Web"
else
    echo "[CEK] Urutan Allow/Block belum terbaca benar, cek: nft list ruleset | grep -n $ALIAS_IP"
fi

if [ -n "$LINE_SNAT" ]; then
    echo "[OK] SNAT-Admin-To-AP aktif"
else
    echo "[CEK] SNAT-Admin-To-AP belum terbaca di nft ruleset"
fi

echo ""
echo "IP Alias    : $ALIAS_CIDR"
echo "Subnet AP   : $AP_SUBNET"
echo "IP Admin    : $ADMIN_IP"
echo "Backup      : $BACKUP_DIR"
echo "Uninstall   : sh $0 --uninstall"
