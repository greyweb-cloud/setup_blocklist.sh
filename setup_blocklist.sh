#!/bin/bash
set -e

if [ "$(id -u)" -ne 0 ]; then
    echo "Ошибка: этот скрипт нужно запускать от root пользователя" >&2
    exit 1
fi

# IPv4
IPV4_URL="https://raw.githubusercontent.com/C24Be/AS_Network_List/main/blacklists_iptables/blacklist-v4.ipset"
IPV4_SET="blacklist-v4"

# IPv6
IPV6_URL="https://raw.githubusercontent.com/C24Be/AS_Network_List/main/blacklists_iptables/blacklist-v6.ipset"
IPV6_SET="blacklist-v6"

REMOTE_SCRIPT="https://raw.githubusercontent.com/greyweb-cloud/setup_blocklist.sh/refs/heads/main/setup_blocklist.sh"

TMP="/tmp/ipset-blocklists"
SERVICE_USER="blockrules"
SERVICE_GROUP="blockrules"
SERVICE_HOME="/usr/share/blockrules"
SYSTEMD_SERVICE="/etc/systemd/system/setup-blocklist.service"
SYSTEMD_TIMER="/etc/systemd/system/setup-blocklist.timer"

install_if_missing() {
    local package="$1"

    if ! command -v "$package" >/dev/null 2>&1; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Устанавливаем $package..."
        sudo apt update && sudo DEBIAN_FRONTEND=noninteractive apt-get -yq --no-install-recommends install "$package"
    fi
}

setup_blockrules_user() {
    if ! getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
        addgroup --system "$SERVICE_GROUP" --quiet
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Группа '$SERVICE_GROUP' создана"
    fi

    if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
        adduser --system \
            --home "$SERVICE_HOME" \
            --no-create-home \
            --ingroup "$SERVICE_GROUP" \
            --disabled-password \
            --shell /bin/false \
            "$SERVICE_USER"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Пользователь '$SERVICE_USER' создан"
    fi
}

setup_systemd_timer() {
    local changed=0

    if [[ ! -f "$SYSTEMD_SERVICE" ]]; then
        cat <<'EOF' > "$SYSTEMD_SERVICE"
[Unit]
Description=Update IPSet and iptables blocklists
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/setup-blocklist
StandardOutput=append:/var/log/setup_blocklist.log
StandardError=append:/var/log/setup_blocklist.log
EOF
        changed=1
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Создан $SYSTEMD_SERVICE"
    fi

    if [[ ! -f "$SYSTEMD_TIMER" ]]; then
        cat <<'EOF' > "$SYSTEMD_TIMER"
[Unit]
Description=Run setup-blocklist.service daily at 07:00

[Timer]
OnActiveSec=30s
OnCalendar=*-*-* 07:00:00

[Install]
WantedBy=timers.target
EOF
        changed=1
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Создан $SYSTEMD_TIMER"
    fi

    if [[ "$changed" -eq 1 ]]; then
        systemctl daemon-reload
    fi

    if ! systemctl is-enabled --quiet setup-blocklist.timer 2>/dev/null; then
        systemctl enable setup-blocklist.timer
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Таймер setup-blocklist.timer включён в автозагрузку"
    fi

    if ! systemctl is-active --quiet setup-blocklist.timer 2>/dev/null; then
        systemctl start setup-blocklist.timer
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Таймер setup-blocklist.timer запущен"
    fi
}

setup_blocklist_permissions() {
    chmod 755 /usr/local/bin/setup-blocklist
    chown "$SERVICE_USER:$SERVICE_GROUP" /usr/local/bin/setup-blocklist
}

install_if_missing ipset
install_if_missing wget
install_if_missing debconf

setup_blockrules_user
setup_blocklist_permissions
setup_systemd_timer

mkdir -p "$TMP"

for TYPE in ipv4 ipv6; do
    if [[ "$TYPE" == "ipv4" ]]; then
        URL="$IPV4_URL"
        SET="$IPV4_SET"
    else
        URL="$IPV6_URL"
        SET="$IPV6_SET"
    fi

    FILE="$TMP/$TYPE.ipset"

    wget -4 -q -O "$FILE" "$URL"

    if [[ ! -s "$FILE" ]] || ! grep -qE "^add[[:space:]]+$SET[[:space:]]+" "$FILE"; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $TYPE список пустой или некорректный"
        exit 1
    fi

    ipset flush "$SET" 2>/dev/null || true
    { ipset list -n "$SET" >/dev/null 2>&1 && sed -E '/^[[:space:]]*create[[:space:]]/d' "$FILE" || cat "$FILE"; } | ipset restore -exist

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $TYPE список обновлен"
done

setup_iptables_rule() {
    local firewall="$1"
    local family="$2"
    local chain="$3"
    local set_name="$4"
    local direction="$5"

    if ! "$firewall" -t raw -C "$chain" -m set --match-set "$set_name" "$direction" -j DROP >/dev/null 2>&1; then
         "$firewall" -t raw -I "$chain"  -m set --match-set "$set_name" "$direction" -j DROP

        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $family: правило $chain установлено"
    fi
}

download_and_validate_update() {
    local temp_script
    temp_script=$(mktemp "$(dirname "$0")/.$(basename "$0").new.XXXXXX") || exit 1

    wget -4 -q -O "$temp_script" "$REMOTE_SCRIPT"

    # Validate non-empty
    if [ ! -s "$temp_script" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Downloaded file is empty"
        rm -f "$temp_script"
        exit 1
    fi

    # Validate shebang
    if ! head -n1 "$temp_script" | grep -q '^#!/bin/bash'; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Invalid script format (missing shebang)"
        rm -f "$temp_script"
        exit 1
    fi

    # Validate bash syntax
    local syntax_error
    syntax_error=$(bash -n "$temp_script" 2>&1) || {
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Downloaded script has syntax errors"
        echo "$syntax_error" | head -n 3 >&2
        rm -f "$temp_script"
        exit 1
    }

    # Check minimum size (script should be reasonably large)
    local file_size=$(stat -f%z "$temp_script" 2>/dev/null || stat -c%s "$temp_script" 2>/dev/null)
    if [ "$file_size" -lt 1000 ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Downloaded file suspiciously small (${file_size} bytes)"
        rm -f "$temp_script"
        exit 1
    fi

    mv "$temp_script" "$0"
    setup_blocklist_permissions
}

setup_iptables_rule iptables IPv4 PREROUTING "$IPV4_SET" src
setup_iptables_rule iptables IPv4 OUTPUT "$IPV4_SET" dst

setup_iptables_rule ip6tables IPv6 PREROUTING "$IPV6_SET" src
setup_iptables_rule ip6tables IPv6 OUTPUT "$IPV6_SET" dst

setup_iptables_string_rule() {
    local pattern="$1"
    local algo="$2"

    if ! iptables -t raw -C PREROUTING -m string --string "$pattern" --algo "$algo" --to 65535 -j DROP >/dev/null 2>&1; then
        iptables -t raw -A PREROUTING -m string --string "$pattern" --algo "$algo" --to 65535 -j DROP
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] IPv4: добавлено строковое правило для '$pattern' (Torrent)"
    fi
}

setup_iptables_string_rule "announce_peers" kmp
setup_iptables_string_rule "announce" kmp
setup_iptables_string_rule "get_peers" kmp
setup_iptables_string_rule "info_hash" kmp
setup_iptables_string_rule "find_node" kmp
setup_iptables_string_rule "announce.php?passkey=" kmp
setup_iptables_string_rule "bittorrent-announce" kmp
setup_iptables_string_rule "BitTorrent protocol" kmp
setup_iptables_string_rule "BitTorrent" kmp
setup_iptables_string_rule "peer_id" kmp
setup_iptables_string_rule ".exe?/c_tftp" bm
setup_iptables_string_rule ".exe?/c+dir" bm
setup_iptables_string_rule "/default.ida?" bm
setup_iptables_string_rule "info_hash" bm
setup_iptables_string_rule "announce" bm
setup_iptables_string_rule "torrent" bm
setup_iptables_string_rule "announce.php?passkey=" bm
setup_iptables_string_rule ".torrent" bm
setup_iptables_string_rule "peer_id=" bm
setup_iptables_string_rule "BitTorrent protocol" bm
setup_iptables_string_rule "BitTorrent" bm

download_and_validate_update

rm -rf "$TMP"
