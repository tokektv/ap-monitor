#!/bin/sh

LIST_FILE="/etc/apmon.list"
MON_SCRIPT="/usr/bin/ap_monitor.sh"
INIT_SCRIPT="/etc/init.d/apmon"
API_SCRIPT="/www/cgi-bin/apmon_api"
HTML_FILE="/www/apmon.html"
TMP_DIR="/tmp/apmon"
JSON_FILE="/tmp/ap_status.json"
PUB_JSON="/www/ap_status.json"

MODE="install"
ARG_ADMIN_IPS=""
SET_ADMIN_IPS=0

show_help() {
    echo "Pemakaian: sh $0 [OPSI]"
    echo ""
    echo "Opsi:"
    echo "  --admin-ips \"IP1 IP2\"   Daftar IP admin tambahan untuk API monitoring"
    echo "  --uninstall             Hapus komponen monitoring (menyimpan $LIST_FILE)"
    echo "  -h, --help              Tampilkan bantuan ini"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --uninstall|uninstall)
            MODE="uninstall"
            ;;
        --admin-ips)
            if [ $# -lt 2 ]; then
                echo "[GAGAL] Opsi --admin-ips butuh daftar IP."
                exit 1
            fi
            shift
            ARG_ADMIN_IPS="$1"
            SET_ADMIN_IPS=1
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

if [ "$MODE" = "uninstall" ]; then
    echo "==> Menghapus Monitoring AP..."
    if [ -x "$INIT_SCRIPT" ]; then
        "$INIT_SCRIPT" stop 2>/dev/null || true
        "$INIT_SCRIPT" disable 2>/dev/null || true
    fi
    rm -f "$INIT_SCRIPT" "$MON_SCRIPT" "$API_SCRIPT" "$HTML_FILE" "$PUB_JSON" "$JSON_FILE" "${JSON_FILE}.tmp"
    rm -rf "$TMP_DIR"
    echo "[OK] Komponen monitoring dihapus."
    echo "[INFO] File daftar AP tetap disimpan di $LIST_FILE"
    exit 0
fi

echo "==> Memasang Monitoring AP..."

mkdir -p /www/cgi-bin /www /usr/bin /etc/init.d

EXTRA_ADMIN_IPS=""
if [ "$SET_ADMIN_IPS" -eq 1 ]; then
    EXTRA_ADMIN_IPS="$ARG_ADMIN_IPS"
elif [ -f "$API_SCRIPT" ]; then
    EXTRA_ADMIN_IPS=$(sed -n 's/^EXTRA_ADMIN_IPS="\([^"]*\)".*/\1/p' "$API_SCRIPT" | head -n1)
fi
EXTRA_ADMIN_IPS=$(printf '%s' "$EXTRA_ADMIN_IPS" | tr -cd '0-9. ' | sed 's/^ *//;s/ *$//;s/  */ /g')

if [ ! -f "$LIST_FILE" ]; then
    cat << 'LIST_EOF' > "$LIST_FILE"
# Format: IP|Nama AP
192.168.12.11|AP-01
192.168.12.12|AP-02
LIST_EOF
    echo "[OK] Membuat daftar AP awal di $LIST_FILE"
else
    echo "[SKIP] $LIST_FILE sudah ada, isi lama dipertahankan."
fi

cat << 'MON_EOF' > "$MON_SCRIPT"
#!/bin/sh

LIST_FILE="/etc/apmon.list"
OFFLINE_TIMEOUT=300
INTERVAL=5
TMP_DIR="/tmp/apmon"
JSON_FILE="/tmp/ap_status.json"

mkdir -p "$TMP_DIR"

while true; do
    START_TS=$(date +%s)

    if [ ! -f "$LIST_FILE" ]; then
        sleep "$INTERVAL"
        continue
    fi

    rm -f "$TMP_DIR"/*.res

    while IFS='|' read -r IP NAME || [ -n "$IP" ]; do
        IP=$(printf '%s' "$IP" | tr -d ' \t\r')
        [ -z "$IP" ] && continue
        case "$IP" in \#*) continue ;; esac

        SAFE_IP=$(printf '%s' "$IP" | tr -cd '0-9.')
        [ -z "$SAFE_IP" ] && continue
        (
            OUT=$(ping -c 1 -W 1 "$IP" 2>/dev/null)
            if [ $? -eq 0 ]; then
                RTT=$(printf '%s' "$OUT" | sed -n 's/.*time=\([0-9.]*\).*/\1/p' | head -n1)
                [ -z "$RTT" ] && RTT="0"
                printf 'OK|%s\n' "$RTT" > "$TMP_DIR/${SAFE_IP}.res"
            else
                printf 'FAIL|0\n' > "$TMP_DIR/${SAFE_IP}.res"
            fi
        ) &
    done < "$LIST_FILE"
    wait

    NOW=$(date +%s)
    FIRST=1
    JSON='['

    while IFS='|' read -r IP NAME || [ -n "$IP" ]; do
        IP=$(printf '%s' "$IP" | tr -d ' \t\r')
        [ -z "$IP" ] && continue
        case "$IP" in \#*) continue ;; esac

        SAFE_IP=$(printf '%s' "$IP" | tr -cd '0-9.')
        [ -z "$SAFE_IP" ] && continue

        NAME=$(printf '%s' "$NAME" | tr -d '\000-\037\177|\\"{}[]' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -z "$NAME" ] && NAME="$SAFE_IP"

        STATE_FILE="$TMP_DIR/${SAFE_IP}.last_ok"
        RES_FILE="$TMP_DIR/${SAFE_IP}.res"

        RES="FAIL"
        RTT="0"
        if [ -f "$RES_FILE" ]; then
            IFS='|' read -r RES RTT < "$RES_FILE"
        fi

        if [ "$RES" = "OK" ]; then
            echo "$NOW" > "$STATE_FILE"
            STATUS="Online"
            STATE="online"
            FAIL_TIME=0
        else
            if [ ! -f "$STATE_FILE" ]; then
                echo "$NOW" > "$STATE_FILE"
            fi
            LAST_OK=$(cat "$STATE_FILE" 2>/dev/null)
            [ -z "$LAST_OK" ] && LAST_OK="$NOW"
            FAIL_TIME=$((NOW - LAST_OK))
            if [ "$FAIL_TIME" -ge "$OFFLINE_TIMEOUT" ]; then
                STATUS="Offline"
                STATE="offline"
            else
                STATUS="Online"
                STATE="warning"
            fi
        fi

        [ "$FIRST" -eq 1 ] && FIRST=0 || JSON="${JSON},"
        JSON="${JSON}{\"ip\":\"${SAFE_IP}\",\"name\":\"${NAME}\",\"status\":\"${STATUS}\",\"state\":\"${STATE}\",\"rtt\":\"${RTT}\",\"fail_sec\":${FAIL_TIME}}"
    done < "$LIST_FILE"

    JSON="${JSON}]"

    printf '{"updated":%s,"timeout":%s,"aps":%s}\n' "$NOW" "$OFFLINE_TIMEOUT" "$JSON" > "${JSON_FILE}.tmp"
    mv -f "${JSON_FILE}.tmp" "$JSON_FILE"

    ELAPSED=$(( $(date +%s) - START_TS ))
    WAIT_SEC=$((INTERVAL - ELAPSED))
    if [ "$WAIT_SEC" -gt 0 ]; then
        sleep "$WAIT_SEC"
    else
        sleep 1
    fi
done
MON_EOF
chmod +x "$MON_SCRIPT"

cat << 'INIT_EOF' > "$INIT_SCRIPT"
#!/bin/sh /etc/rc.common

START=99
STOP=10
USE_PROCD=1

start_service() {
    procd_open_instance apmon
    procd_set_param command /usr/bin/ap_monitor.sh
    procd_set_param respawn
    procd_close_instance
}
INIT_EOF
chmod +x "$INIT_SCRIPT"

cat << 'API_EOF' > "$API_SCRIPT"
#!/bin/sh

LIST_FILE="/etc/apmon.list"
JSON_FILE="/tmp/ap_status.json"
TMP_DIR="/tmp/apmon"

# Isi IP admin tambahan (pisah spasi), contoh: EXTRA_ADMIN_IPS="192.168.6.50 192.168.6.51"
EXTRA_ADMIN_IPS=""

[ -f "$LIST_FILE" ] || touch "$LIST_FILE"

send_err() {
    CODE="$1"
    MSG="$2"
    case "$CODE" in
        400) TEXT="Bad Request" ;;
        403) TEXT="Forbidden" ;;
        404) TEXT="Not Found" ;;
        409) TEXT="Conflict" ;;
        413) TEXT="Payload Too Large" ;;
        *)   TEXT="Internal Server Error" ;;
    esac
    printf 'Status: %s %s\r\n' "$CODE" "$TEXT"
    printf 'Content-Type: application/json\r\n'
    printf 'Cache-Control: no-store\r\n\r\n'
    printf '{"ok":false,"error":"%s"}\n' "$MSG"
    exit 0
}

CLIENT_IP="${REMOTE_ADDR#::ffff:}"
SAFE_CLIENT=$(printf '%s' "$CLIENT_IP" | tr -cd '0-9a-fA-F.:')
SNAT_IP=$(uci -q get firewall.snat_admin_ap.src_ip)
ADMIN_IPS="127.0.0.1 $SNAT_IP $EXTRA_ADMIN_IPS"

ALLOWED=0
for IP_OK in $ADMIN_IPS; do
    if [ "$CLIENT_IP" = "$IP_OK" ]; then
        ALLOWED=1
        break
    fi
done

if [ "$ALLOWED" -eq 0 ]; then
    send_err 403 "Akses ditolak untuk IP ${SAFE_CLIENT}. Tambahkan ke EXTRA_ADMIN_IPS di /www/cgi-bin/apmon_api"
fi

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

clean_name() {
    printf '%s' "$1" | tr -d '\000-\037\177|\\"{}[]' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | cut -c1-60
}

ip_exists() {
    awk -F'|' -v target="$1" '
        {
            line = $0
            sub(/\r$/, "", line)
            if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*#/) next
            ip = $1
            gsub(/[ \t\r]/, "", ip)
            if (ip == target) { found = 1; exit }
        }
        END { print found + 0 }
    ' "$LIST_FILE"
}

get_field() {
    printf '%s' "$BODY" | awk -v key="$1" '
        function urldec(s,   res, i, hex, c, ch, d, val) {
            gsub(/\+/, " ", s)
            res = ""
            while ((i = index(s, "%")) > 0) {
                res = res substr(s, 1, i - 1)
                hex = substr(s, i + 1, 2)
                if (hex ~ /^[0-9A-Fa-f][0-9A-Fa-f]$/) {
                    val = 0
                    for (c = 1; c <= 2; c++) {
                        ch = tolower(substr(hex, c, 1))
                        d = index("0123456789abcdef", ch) - 1
                        val = val * 16 + d
                    }
                    res = res sprintf("%c", val)
                    s = substr(s, i + 3)
                } else {
                    res = res "%"
                    s = substr(s, i + 1)
                }
            }
            return res s
        }
        { buf = buf $0 }
        END {
            n = split(buf, pairs, "&")
            for (i = 1; i <= n; i++) {
                eq = index(pairs[i], "=")
                if (eq > 0) {
                    k = urldec(substr(pairs[i], 1, eq - 1))
                    if (k == key) {
                        print urldec(substr(pairs[i], eq + 1))
                        exit
                    }
                }
            }
        }
    '
}

send_status() {
    printf 'Content-Type: application/json\r\n'
    printf 'Cache-Control: no-store\r\n\r\n'
    awk -v listf="$LIST_FILE" -v jsonf="$JSON_FILE" '
        function jesc(s) {
            gsub(/\\/, "\\\\", s)
            gsub(/"/, "\\\"", s)
            return s
        }
        function get_str(obj, k,   pat, pos, rest, endp) {
            pat = "\"" k "\":\""
            pos = index(obj, pat)
            if (pos == 0) return ""
            rest = substr(obj, pos + length(pat))
            endp = index(rest, "\"")
            if (endp == 0) return ""
            return substr(rest, 1, endp - 1)
        }
        function get_num(obj, k,   pat, pos, rest) {
            pat = "\"" k "\":"
            pos = index(obj, pat)
            if (pos == 0) return "0"
            rest = substr(obj, pos + length(pat))
            if (match(rest, /^[0-9]+/)) return substr(rest, RSTART, RLENGTH)
            return "0"
        }
        BEGIN {
            updated = 0
            timeout = 300
            raw = ""
            while ((getline line < jsonf) > 0) raw = raw line
            close(jsonf)
            if (raw != "") {
                u = get_num(raw, "updated")
                t = get_num(raw, "timeout")
                if (u + 0 > 0) updated = u
                if (t + 0 > 0) timeout = t
                ap_pos = index(raw, "\"aps\":[")
                if (ap_pos > 0) {
                    arr = substr(raw, ap_pos + 7)
                    sub(/\]}[[:space:]]*$/, "", arr)
                    sub(/^\{/, "", arr)
                    sub(/\}$/, "", arr)
                    if (arr != "") {
                        n = split(arr, items, /\},\{/)
                        for (i = 1; i <= n; i++) {
                            ip = get_str(items[i], "ip")
                            if (ip != "") {
                                st[ip] = get_str(items[i], "status")
                                ste[ip] = get_str(items[i], "state")
                                rtt[ip] = get_str(items[i], "rtt")
                                fs[ip] = get_num(items[i], "fail_sec")
                                seen[ip] = 1
                            }
                        }
                    }
                }
            }
            printf "{\"ok\":true,\"updated\":%s,\"timeout\":%s,\"aps\":[", updated, timeout
            first = 1
            while ((getline line < listf) > 0) {
                sub(/\r$/, "", line)
                if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*#/) continue
                bar = index(line, "|")
                if (bar > 0) {
                    ip = substr(line, 1, bar - 1)
                    nm = substr(line, bar + 1)
                } else {
                    ip = line
                    nm = line
                }
                gsub(/[ \t]/, "", ip)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", nm)
                if (ip == "") continue
                if (nm == "") nm = ip
                if (seen[ip]) {
                    s_status = (st[ip] != "" ? st[ip] : "Menunggu")
                    s_state  = (ste[ip] != "" ? ste[ip] : "pending")
                    s_rtt    = (rtt[ip] != "" ? rtt[ip] : "0")
                    s_fs     = (fs[ip] != "" ? fs[ip] : "0")
                } else {
                    s_status = "Menunggu"
                    s_state  = "pending"
                    s_rtt    = "0"
                    s_fs     = "0"
                }
                if (!first) printf ","
                first = 0
                printf "{\"ip\":\"%s\",\"name\":\"%s\",\"status\":\"%s\",\"state\":\"%s\",\"rtt\":\"%s\",\"fail_sec\":%s}", jesc(ip), jesc(nm), jesc(s_status), jesc(s_state), jesc(s_rtt), s_fs
            }
            close(listf)
            print "]}"
        }
    '
}

if [ "$REQUEST_METHOD" = "GET" ]; then
    send_status
    exit 0
fi

if [ "$REQUEST_METHOD" != "POST" ]; then
    send_err 400 "Method tidak didukung"
fi

if [ -n "$HTTP_ORIGIN" ]; then
    if [ "$HTTP_ORIGIN" != "http://${HTTP_HOST}" ] && [ "$HTTP_ORIGIN" != "https://${HTTP_HOST}" ]; then
        send_err 403 "Origin tidak diizinkan"
    fi
fi

LEN="${CONTENT_LENGTH:-0}"
case "$LEN" in
    ''|*[!0-9]*) send_err 400 "Content-Length tidak valid" ;;
esac
[ "$LEN" -gt 4096 ] && send_err 413 "Payload terlalu besar"

if [ "$LEN" -gt 0 ]; then
    BODY=$(dd bs=1 count="$LEN" 2>/dev/null)
else
    BODY=""
fi

ACTION=$(get_field action)

case "$ACTION" in
    add)
        NEW_IP=$(get_field ip | tr -d ' \t\r')
        NEW_NAME=$(clean_name "$(get_field name)")
        valid_ip "$NEW_IP" || send_err 400 "Format IPv4 tidak valid"
        [ -z "$NEW_NAME" ] && NEW_NAME="$NEW_IP"
        [ "$(ip_exists "$NEW_IP")" -eq 1 ] && send_err 409 "IP $NEW_IP sudah ada di daftar"

        awk -v new_ip="$NEW_IP" -v new_name="$NEW_NAME" '
            { sub(/\r$/, ""); print }
            END { print new_ip "|" new_name }
        ' "$LIST_FILE" > "${LIST_FILE}.tmp" && mv -f "${LIST_FILE}.tmp" "$LIST_FILE" || send_err 500 "Gagal menyimpan daftar"

        printf 'Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n{"ok":true}\n'
        ;;

    edit)
        OLD_IP=$(get_field old_ip | tr -d ' \t\r')
        NEW_IP=$(get_field ip | tr -d ' \t\r')
        NEW_NAME=$(clean_name "$(get_field name)")
        valid_ip "$OLD_IP" || send_err 400 "IP lama tidak valid"
        valid_ip "$NEW_IP" || send_err 400 "Format IPv4 baru tidak valid"
        [ -z "$NEW_NAME" ] && NEW_NAME="$NEW_IP"
        [ "$(ip_exists "$OLD_IP")" -eq 1 ] || send_err 404 "AP lama tidak ditemukan"
        if [ "$NEW_IP" != "$OLD_IP" ] && [ "$(ip_exists "$NEW_IP")" -eq 1 ]; then
            send_err 409 "IP $NEW_IP sudah dipakai AP lain"
        fi

        awk -F'|' -v old_ip="$OLD_IP" -v new_ip="$NEW_IP" -v new_name="$NEW_NAME" '
            {
                line = $0
                sub(/\r$/, "", line)
                if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*#/) {
                    print line
                    next
                }
                ip = $1
                gsub(/[ \t\r]/, "", ip)
                if (ip == old_ip) {
                    print new_ip "|" new_name
                } else {
                    print line
                }
            }
        ' "$LIST_FILE" > "${LIST_FILE}.tmp" && mv -f "${LIST_FILE}.tmp" "$LIST_FILE" || send_err 500 "Gagal mengubah daftar"

        if [ "$NEW_IP" != "$OLD_IP" ]; then
            rm -f "$TMP_DIR/${OLD_IP}.last_ok" "$TMP_DIR/${OLD_IP}.res"
        fi

        printf 'Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n{"ok":true}\n'
        ;;

    delete)
        DEL_IP=$(get_field ip | tr -d ' \t\r')
        valid_ip "$DEL_IP" || send_err 400 "Format IPv4 tidak valid"
        [ "$(ip_exists "$DEL_IP")" -eq 1 ] || send_err 404 "AP tidak ditemukan"

        awk -F'|' -v del_ip="$DEL_IP" '
            {
                line = $0
                sub(/\r$/, "", line)
                if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*#/) {
                    print line
                    next
                }
                ip = $1
                gsub(/[ \t\r]/, "", ip)
                if (ip != del_ip) print line
            }
        ' "$LIST_FILE" > "${LIST_FILE}.tmp" && mv -f "${LIST_FILE}.tmp" "$LIST_FILE" || send_err 500 "Gagal menghapus AP"

        rm -f "$TMP_DIR/${DEL_IP}.last_ok" "$TMP_DIR/${DEL_IP}.res"

        printf 'Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n{"ok":true}\n'
        ;;

    *)
        send_err 400 "Aksi tidak dikenali"
        ;;
esac
API_EOF

if [ -n "$EXTRA_ADMIN_IPS" ]; then
    sed -i "s|^EXTRA_ADMIN_IPS=.*|EXTRA_ADMIN_IPS=\"${EXTRA_ADMIN_IPS}\"|" "$API_SCRIPT"
fi
chmod 755 "$API_SCRIPT"

cat << 'HTML_EOF' > "$HTML_FILE"
<!DOCTYPE html>
<html lang="id">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Monitoring AP</title>
  <style>
    :root {
      --bg: #0f172a;
      --card: #1e293b;
      --border: #334155;
      --text: #f8fafc;
      --muted: #94a3b8;
      --ok: #10b981;
      --warn: #f59e0b;
      --err: #ef4444;
      --accent: #38bdf8;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      padding: 16px;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: var(--bg);
      color: var(--text);
    }
    .wrap { max-width: 940px; margin: 0 auto; }
    .top {
      display: flex;
      flex-wrap: wrap;
      justify-content: space-between;
      align-items: center;
      gap: 10px;
      margin-bottom: 16px;
    }
    h1 { font-size: 1.25rem; margin: 0; color: var(--accent); }
    .top-right { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }
    .meta { font-size: 0.8rem; color: var(--muted); }
    .btn-primary {
      background: var(--accent);
      color: #0f172a;
      border: none;
      padding: 7px 13px;
      border-radius: 8px;
      font-weight: 700;
      font-size: 0.82rem;
      cursor: pointer;
    }
    .btn-primary:hover { opacity: 0.9; }
    .stats {
      display: grid;
      grid-template-columns: repeat(4, 1fr);
      gap: 10px;
      margin-bottom: 14px;
    }
    .stat {
      background: var(--card);
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 10px;
      text-align: center;
    }
    .stat .num { font-size: 1.35rem; font-weight: 700; }
    .stat .lbl { font-size: 0.72rem; color: var(--muted); margin-top: 2px; }
    .c-ok { color: var(--ok); }
    .c-warn { color: var(--warn); }
    .c-err { color: var(--err); }
    .search {
      width: 100%;
      padding: 10px 12px;
      margin-bottom: 14px;
      border-radius: 8px;
      border: 1px solid var(--border);
      background: var(--card);
      color: var(--text);
      font-size: 0.9rem;
      outline: none;
    }
    .search:focus { border-color: var(--accent); }
    .err-box {
      display: none;
      background: rgba(239,68,68,0.15);
      border: 1px solid var(--err);
      color: #fecaca;
      padding: 10px 12px;
      border-radius: 8px;
      font-size: 0.85rem;
      margin-bottom: 14px;
    }
    .grid {
      display: grid;
      grid-template-columns: repeat(auto-fill, minmax(260px, 1fr));
      gap: 12px;
    }
    .card {
      background: var(--card);
      border: 1px solid var(--border);
      border-left: 4px solid var(--border);
      border-radius: 10px;
      padding: 14px;
    }
    .card.online { border-left-color: var(--ok); }
    .card.warning { border-left-color: var(--warn); }
    .card.offline { border-left-color: var(--err); }
    .card.pending { border-left-color: var(--accent); }
    .row {
      display: flex;
      justify-content: space-between;
      align-items: flex-start;
      gap: 8px;
    }
    .name { font-weight: 700; font-size: 1rem; word-break: break-word; }
    .ip { font-size: 0.85rem; color: var(--muted); margin-top: 2px; font-family: monospace; }
    .badge {
      padding: 3px 9px;
      border-radius: 999px;
      font-size: 0.72rem;
      font-weight: 700;
      white-space: nowrap;
    }
    .b-online { background: rgba(16,185,129,0.2); color: #6ee7b7; }
    .b-warning { background: rgba(245,158,11,0.2); color: #fcd34d; }
    .b-offline { background: rgba(239,68,68,0.22); color: #fca5a5; }
    .b-pending { background: rgba(56,189,248,0.18); color: #7dd3fc; }
    .info { font-size: 0.82rem; color: var(--muted); margin-top: 10px; }
    .foot {
      display: flex;
      flex-wrap: wrap;
      gap: 6px;
      margin-top: 10px;
      padding-top: 10px;
      border-top: 1px solid #283548;
    }
    .btn {
      text-decoration: none;
      background: transparent;
      color: var(--accent);
      border: 1px solid var(--border);
      padding: 5px 10px;
      border-radius: 6px;
      font-size: 0.76rem;
      font-weight: 600;
      cursor: pointer;
    }
    .btn:hover { background: rgba(56,189,248,0.12); }
    .btn-edit { color: #fcd34d; }
    .btn-edit:hover { background: rgba(245,158,11,0.12); }
    .btn-del { color: #fca5a5; }
    .btn-del:hover { background: rgba(239,68,68,0.15); }
    .modal-bg {
      display: none;
      position: fixed;
      inset: 0;
      background: rgba(2,6,23,0.75);
      align-items: center;
      justify-content: center;
      padding: 16px;
      z-index: 50;
    }
    .modal-bg.open { display: flex; }
    .modal {
      width: 100%;
      max-width: 380px;
      background: var(--card);
      border: 1px solid var(--border);
      border-radius: 12px;
      padding: 18px;
    }
    .modal h2 { margin: 0 0 14px; font-size: 1.05rem; color: var(--accent); }
    .field { margin-bottom: 12px; }
    .field label { display: block; font-size: 0.8rem; color: var(--muted); margin-bottom: 5px; }
    .field input {
      width: 100%;
      padding: 9px 11px;
      border-radius: 8px;
      border: 1px solid var(--border);
      background: var(--bg);
      color: var(--text);
      font-size: 0.9rem;
      outline: none;
    }
    .field input:focus { border-color: var(--accent); }
    .form-err { color: #fca5a5; font-size: 0.8rem; margin-bottom: 10px; min-height: 1em; }
    .modal-actions { display: flex; justify-content: flex-end; gap: 8px; }
    @media (max-width: 520px) {
      .stats { grid-template-columns: repeat(2, 1fr); }
    }
  </style>
</head>
<body>
  <div class="wrap">
    <div class="top">
      <h1>Monitoring Access Point</h1>
      <div class="top-right">
        <div class="meta" id="updated">Memuat data...</div>
        <button type="button" class="btn-primary" id="btn-add" style="display:none;">+ Tambah AP</button>
      </div>
    </div>
    <div class="stats">
      <div class="stat"><div class="num" id="s-total">0</div><div class="lbl">Total AP</div></div>
      <div class="stat"><div class="num c-ok" id="s-online">0</div><div class="lbl">Online</div></div>
      <div class="stat"><div class="num c-warn" id="s-warn">0</div><div class="lbl">RTO (&lt;5m)</div></div>
      <div class="stat"><div class="num c-err" id="s-off">0</div><div class="lbl">Offline</div></div>
    </div>
    <input type="text" id="q" class="search" placeholder="Cari nama atau IP AP...">
    <div class="err-box" id="err"></div>
    <div class="grid" id="grid"></div>
  </div>

  <div class="modal-bg" id="modal">
    <div class="modal">
      <h2 id="modal-title">Tambah AP</h2>
      <form id="ap-form">
        <div class="field">
          <label for="f-ip">Alamat IP AP</label>
          <input type="text" id="f-ip" placeholder="192.168.12.15" required>
        </div>
        <div class="field">
          <label for="f-name">Nama AP</label>
          <input type="text" id="f-name" placeholder="AP-Pos-Depan" maxlength="60">
        </div>
        <div class="form-err" id="form-err"></div>
        <div class="modal-actions">
          <button type="button" class="btn" id="modal-cancel">Batal</button>
          <button type="submit" class="btn-primary" id="modal-save">Simpan</button>
        </div>
      </form>
    </div>
  </div>

  <script>
    const API = '/cgi-bin/apmon_api';
    let cacheAps = [];
    let timeoutSec = 300;
    let formMode = 'add';
    let editingOldIp = '';

    function esc(s) {
      return String(s).replace(/[&<>"']/g, c => (
        { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
      ));
    }

    function fmtDur(sec) {
      sec = Math.max(0, Number(sec) || 0);
      const h = Math.floor(sec / 3600);
      const m = Math.floor((sec % 3600) / 60);
      const s = sec % 60;
      if (h > 0) return `${h}j ${m}m ${s}d`;
      if (m > 0) return `${m}m ${s}d`;
      return `${s}d`;
    }

    function render() {
      const q = document.getElementById('q').value.trim().toLowerCase();
      const grid = document.getElementById('grid');

      let okCount = 0, warnCount = 0, offCount = 0;
      cacheAps.forEach(a => {
        if (a.state === 'online') okCount++;
        else if (a.state === 'warning') warnCount++;
        else if (a.state === 'offline') offCount++;
      });

      document.getElementById('s-total').textContent = cacheAps.length;
      document.getElementById('s-online').textContent = okCount;
      document.getElementById('s-warn').textContent = warnCount;
      document.getElementById('s-off').textContent = offCount;

      const list = cacheAps.filter(a =>
        a.name.toLowerCase().includes(q) || a.ip.toLowerCase().includes(q)
      );

      if (!list.length) {
        grid.innerHTML = '<div style="color:#94a3b8;font-size:0.9rem;">Belum ada AP yang cocok.</div>';
        return;
      }

      grid.innerHTML = list.map(a => {
        let badge = 'ONLINE';
        let bCls = 'b-online';
        let info = `Ping: ${esc(a.rtt)} ms`;

        if (a.state === 'warning') {
          badge = 'ONLINE (RTO)';
          bCls = 'b-warning';
          info = `Loss: ${fmtDur(a.fail_sec)} / ${fmtDur(timeoutSec)}`;
        } else if (a.state === 'offline') {
          badge = 'OFFLINE';
          bCls = 'b-offline';
          info = `Down: ${fmtDur(a.fail_sec)}`;
        } else if (a.state === 'pending') {
          badge = 'MENUNGGU';
          bCls = 'b-pending';
          info = 'Menunggu siklus ping berikutnya...';
        }

        return `
          <div class="card ${esc(a.state)}">
            <div class="row">
              <div>
                <div class="name">${esc(a.name)}</div>
                <div class="ip">${esc(a.ip)}</div>
              </div>
              <span class="badge ${bCls}">${badge}</span>
            </div>
            <div class="info">${info}</div>
            <div class="foot">
              <a class="btn" href="http://${esc(a.ip)}" target="_blank" rel="noopener">Buka Web</a>
              <button type="button" class="btn btn-edit" data-ip="${esc(a.ip)}">Edit</button>
              <button type="button" class="btn btn-del" data-ip="${esc(a.ip)}">Hapus</button>
            </div>
          </div>
        `;
      }).join('');
    }

    async function loadData() {
      const errBox = document.getElementById('err');
      const btnAdd = document.getElementById('btn-add');
      try {
        const res = await fetch(API + '?t=' + Date.now(), { cache: 'no-store' });
        const data = await res.json().catch(() => ({}));
        if (!res.ok || !data.ok) {
          if (res.status === 403) {
            cacheAps = [];
            render();
            btnAdd.style.display = 'none';
          }
          throw new Error(data.error || ('HTTP ' + res.status));
        }
        cacheAps = data.aps || [];
        timeoutSec = data.timeout || 300;
        btnAdd.style.display = 'inline-block';
        if (data.updated > 0) {
          const d = new Date(data.updated * 1000);
          document.getElementById('updated').textContent =
            'Update: ' + d.toLocaleTimeString('id-ID') + ' (tiap 5d)';
        } else {
          document.getElementById('updated').textContent = 'Menunggu ping pertama...';
        }
        errBox.style.display = 'none';
        render();
      } catch (e) {
        errBox.textContent = e.message;
        errBox.style.display = 'block';
      }
    }

    function openModal(mode, ap) {
      formMode = mode;
      editingOldIp = ap ? ap.ip : '';
      document.getElementById('modal-title').textContent = mode === 'edit' ? 'Edit AP' : 'Tambah AP';
      document.getElementById('f-ip').value = ap ? ap.ip : '';
      document.getElementById('f-name').value = ap ? ap.name : '';
      document.getElementById('form-err').textContent = '';
      document.getElementById('modal').classList.add('open');
      setTimeout(() => document.getElementById('f-ip').focus(), 50);
    }

    function closeModal() {
      document.getElementById('modal').classList.remove('open');
    }

    async function postAction(payload) {
      const res = await fetch(API, {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams(payload).toString()
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.ok) {
        throw new Error(data.error || ('HTTP ' + res.status));
      }
      return data;
    }

    document.getElementById('btn-add').addEventListener('click', () => openModal('add'));
    document.getElementById('modal-cancel').addEventListener('click', closeModal);
    document.getElementById('modal').addEventListener('click', e => {
      if (e.target.id === 'modal') closeModal();
    });
    document.addEventListener('keydown', e => {
      if (e.key === 'Escape') closeModal();
    });

    document.getElementById('ap-form').addEventListener('submit', async e => {
      e.preventDefault();
      const btnSave = document.getElementById('modal-save');
      const formErr = document.getElementById('form-err');
      const ip = document.getElementById('f-ip').value.trim();
      const name = document.getElementById('f-name').value.trim();

      formErr.textContent = '';
      btnSave.disabled = true;
      btnSave.textContent = 'Menyimpan...';
      try {
        const payload = formMode === 'edit'
          ? { action: 'edit', old_ip: editingOldIp, ip, name }
          : { action: 'add', ip, name };
        await postAction(payload);
        closeModal();
        loadData();
      } catch (err) {
        formErr.textContent = err.message;
      } finally {
        btnSave.disabled = false;
        btnSave.textContent = 'Simpan';
      }
    });

    document.getElementById('grid').addEventListener('click', async e => {
      const ip = e.target.dataset && e.target.dataset.ip;
      if (!ip) return;
      const ap = cacheAps.find(item => item.ip === ip);
      if (!ap) return;

      if (e.target.classList.contains('btn-edit')) {
        openModal('edit', ap);
      } else if (e.target.classList.contains('btn-del')) {
        if (!confirm(`Hapus ${ap.name} (${ap.ip}) dari daftar monitoring?`)) return;
        try {
          await postAction({ action: 'delete', ip: ap.ip });
          loadData();
        } catch (err) {
          const errBox = document.getElementById('err');
          errBox.textContent = err.message;
          errBox.style.display = 'block';
        }
      }
    });

    document.getElementById('q').addEventListener('input', render);
    loadData();
    setInterval(loadData, 5000);
  </script>
</body>
</html>
HTML_EOF
chmod 644 "$HTML_FILE"

rm -f "$PUB_JSON"

if ! sh -n "$MON_SCRIPT"; then
    echo "[GAGAL] Error sintaks di $MON_SCRIPT"
    exit 1
fi
if ! sh -n "$API_SCRIPT"; then
    echo "[GAGAL] Error sintaks di $API_SCRIPT"
    exit 1
fi
echo "[OK] Sintaks skrip valid."

"$INIT_SCRIPT" enable
"$INIT_SCRIPT" restart
sleep 2

API_TEST=""
if command -v wget >/dev/null 2>&1; then
    API_TEST=$(wget -qO- http://127.0.0.1/cgi-bin/apmon_api 2>/dev/null)
elif command -v uclient-fetch >/dev/null 2>&1; then
    API_TEST=$(uclient-fetch -qO- http://127.0.0.1/cgi-bin/apmon_api 2>/dev/null)
fi

case "$API_TEST" in
    *'"ok":true'*)
        echo "[OK] API CGI aktif dan merespons normal."
        ;;
    *)
        echo "[CEK] API CGI belum mengembalikan ok:true. Respon: $API_TEST"
        ;;
esac

LAN_IP=$(uci -q get network.lan.ipaddr | awk '{print $1}' | cut -d'/' -f1)
[ -z "$LAN_IP" ] && LAN_IP="192.168.6.1"
SNAT_IP=$(uci -q get firewall.snat_admin_ap.src_ip)

echo ""
echo "=== SELESAI ==="
echo "Dashboard   : http://${LAN_IP}/apmon.html"
echo "Daftar AP   : $LIST_FILE"
echo "Admin IP    : 127.0.0.1 ${SNAT_IP} ${EXTRA_ADMIN_IPS}"
echo "Uninstall   : sh $0 --uninstall"
