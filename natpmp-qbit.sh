#!/bin/sh
# NAT-PMP port forwarding for qBittorrent via ProtonVPN
# Runs on Unifi Dream Machine (UDM/UDR) as a systemd service
#
# ProtonVPN's NAT-PMP server only responds to the direct WireGuard peer.
# This script runs on the gateway (the WG peer), requests a port mapping,
# sets iptables rules to forward traffic, and updates qBittorrent's
# listening port via the WebUI API.
set -eu

# --- Required env vars (set in natpmp-qbit.env) ---
: "${GATEWAY:?Set GATEWAY in env file (NAT-PMP server IP, e.g. 10.2.0.1)}"
: "${WG_IFACE:?Set WG_IFACE in env file (WireGuard interface, e.g. wgclt1)}"
: "${WG_SRC:?Set WG_SRC in env file (local WireGuard IP, e.g. 10.2.0.2)}"
: "${VLAN_IFACE:?Set VLAN_IFACE in env file (VLAN bridge interface, e.g. br971)}"
: "${QBIT_HOST:?Set QBIT_HOST in env file (qBittorrent IP address)}"

# --- Optional env vars with defaults ---
QBIT_PORT="${QBIT_PORT:-8080}"
QBIT_USER="${QBIT_USER:-admin}"
QBIT_PASS="${QBIT_PASS:-}"
LEASE_TIME="${LEASE_TIME:-60}"
REFRESH_INTERVAL="${REFRESH_INTERVAL:-45}"

# --- Internal state ---
COOKIE_FILE="/tmp/qbt_cookies"
IPTABLES_COMMENT="natpmp-qbit"
PRIMARY_PORT=""    # qBit's listening port (set once, rarely changes)
KNOWN_PORTS=""     # space-separated list of all ports seen from ProtonVPN
LOGIN_TIME=0

log() { logger -t natpmp-qbit "$*"; echo "$(date '+%Y-%m-%d %H:%M:%S') [natpmp] $*"; }

is_known_port() {
    case " $KNOWN_PORTS " in *" $1 "*) return 0 ;; esac
    return 1
}

ensure_route() {
    if ! ip route get "$GATEWAY" 2>/dev/null | grep -q "$WG_IFACE"; then
        ip route replace "$GATEWAY/32" dev "$WG_IFACE" src "$WG_SRC" 2>/dev/null || true
        log "Added host route for $GATEWAY via $WG_IFACE"
    fi
}

qbit_login() {
    local now
    now=$(date +%s)
    # Re-login at most every 5 minutes
    if [ $((now - LOGIN_TIME)) -lt 300 ] && [ -f "$COOKIE_FILE" ]; then
        return 0
    fi
    result=$(curl -sf -c "$COOKIE_FILE" \
        "http://${QBIT_HOST}:${QBIT_PORT}/api/v2/auth/login" \
        -d "username=${QBIT_USER}&password=${QBIT_PASS}" 2>&1) || return 1
    case "$result" in
        Ok*|ok*) LOGIN_TIME=$now; return 0 ;;
        *) log "Login response: $result"; return 1 ;;
    esac
}

set_qbit_port() {
    local port="$1"
    curl -sf -b "$COOKIE_FILE" \
        "http://${QBIT_HOST}:${QBIT_PORT}/api/v2/app/setPreferences" \
        -d "json={\"listen_port\":${port}}" >/dev/null 2>&1
}

get_qbit_port() {
    curl -sf -b "$COOKIE_FILE" \
        "http://${QBIT_HOST}:${QBIT_PORT}/api/v2/app/preferences" 2>/dev/null \
        | sed -n 's/.*"listen_port":\([0-9]*\).*/\1/p'
}

# Always wait for the xtables lock. UniFi holds it while it regenerates the
# firewall; without -w a check fails (looks like "rules missing" -> duplicates)
# and an add fails (exit 4 under set -e -> service restart).
ipt() { iptables -w 10 "$@"; }

# Rules live in our own chains, reached by one comment-less jump from each
# built-in chain (same pattern as NEXTDNS_REDIR). Tagged rules placed directly
# in PREROUTING/FORWARD make ubios-udapi-server log "Found unexpected rule"
# several times a second.
NAT_CHAIN="NATPMP_QBIT"
FWD_CHAIN="NATPMP_QBIT_FWD"

# Remove rules left directly in the built-in chains by older versions
clear_legacy_rules() {
    local table chain pair rule
    for pair in "nat:PREROUTING" "filter:FORWARD"; do
        table="${pair%%:*}"
        chain="${pair##*:}"
        ipt -t "$table" -S "$chain" 2>/dev/null | grep -- "--comment $IPTABLES_COMMENT" \
            | sed 's/^-A /-D /' | while read -r rule; do
            # shellcheck disable=SC2086  # rule is an iptables -S line, split on purpose
            ipt -t "$table" $rule 2>/dev/null || true
        done
    done
}

# Create our chains and their jumps if missing. Idempotent: run every cycle so
# anything UniFi wipes during a firewall regeneration comes back.
ensure_chains() {
    ipt -t nat -N "$NAT_CHAIN" 2>/dev/null || true
    ipt -t filter -N "$FWD_CHAIN" 2>/dev/null || true
    ipt -t nat -C PREROUTING -i "$WG_IFACE" -j "$NAT_CHAIN" 2>/dev/null \
        || ipt -t nat -I PREROUTING -i "$WG_IFACE" -j "$NAT_CHAIN"
    ipt -t filter -C FORWARD -i "$WG_IFACE" -o "$VLAN_IFACE" -j "$FWD_CHAIN" 2>/dev/null \
        || ipt -t filter -I FORWARD -i "$WG_IFACE" -o "$VLAN_IFACE" -j "$FWD_CHAIN"
}

# Remove everything we installed
clear_fw_rules() {
    clear_legacy_rules
    ipt -t nat -D PREROUTING -i "$WG_IFACE" -j "$NAT_CHAIN" 2>/dev/null || true
    ipt -t filter -D FORWARD -i "$WG_IFACE" -o "$VLAN_IFACE" -j "$FWD_CHAIN" 2>/dev/null || true
    ipt -t nat -F "$NAT_CHAIN" 2>/dev/null || true
    ipt -t nat -X "$NAT_CHAIN" 2>/dev/null || true
    ipt -t filter -F "$FWD_CHAIN" 2>/dev/null || true
    ipt -t filter -X "$FWD_CHAIN" 2>/dev/null || true
}

# Insert a rule unless an identical one already exists. Returns 0 if it added one.
ensure_rule() {
    local table="$1" chain="$2"
    shift 2
    if ipt -t "$table" -C "$chain" "$@" 2>/dev/null; then
        return 1
    fi
    ipt -t "$table" -I "$chain" "$@"
}

# Ensure DNAT + FORWARD rules for a single external port → qBit's primary port.
# Idempotent: safe to call every cycle, re-adds only what UniFi wiped.
# No MASQUERADE — qBit's default route (via gateway) handles return traffic,
# and preserving real peer IPs avoids qBit deduplicating all inbound as one peer.
# Rules accumulate (not cleared) so all known ports stay forwarded.
add_fw_rules() {
    local ext_port="$1" int_port="$2" added=0 proto

    ensure_chains
    for proto in tcp udp; do
        # DNAT: external port on WG tunnel → qBit's primary listening port
        ensure_rule nat "$NAT_CHAIN" -p "$proto" --dport "$ext_port" \
            -j DNAT --to-destination "${QBIT_HOST}:${int_port}" && added=1
        # FORWARD: allow WG -> VLAN (int_port since DNAT already translated)
        ensure_rule filter "$FWD_CHAIN" -d "$QBIT_HOST" \
            -p "$proto" --dport "$int_port" -j ACCEPT && added=1
    done

    [ "$added" = 1 ] && log "Firewall rules added: external $ext_port -> qBit $int_port"
    return 0
}

# Clean up firewall rules on exit
cleanup() {
    log "Stopping — clearing firewall rules"
    clear_fw_rules
    exit 0
}
trap cleanup INT TERM

log "Starting NAT-PMP port forwarding (gateway=$GATEWAY, qbit=$QBIT_HOST:$QBIT_PORT)"

while true; do
    # Ensure route to VPN gateway goes through WireGuard
    ensure_route

    # Request NAT-PMP mappings (both UDP and TCP)
    natpmpc -a 1 0 udp "$LEASE_TIME" -g "$GATEWAY" >/dev/null 2>&1 || true
    TCP_OUT=$(natpmpc -a 1 0 tcp "$LEASE_TIME" -g "$GATEWAY" 2>&1) || {
        log "ERROR: natpmpc TCP request failed"
        sleep "$REFRESH_INTERVAL"
        continue
    }

    # Parse: "Mapped public port 58540 protocol TCP"
    PORT=$(echo "$TCP_OUT" | sed -n 's/.*Mapped public port \([0-9]*\).*/\1/p' | head -1)
    if [ -z "$PORT" ]; then
        log "ERROR: Could not parse port from natpmpc output"
        sleep "$REFRESH_INTERVAL"
        continue
    fi

    if [ -z "$PRIMARY_PORT" ]; then
        # First port assignment — set qBit listening port and iptables
        PRIMARY_PORT="$PORT"
        KNOWN_PORTS="$PORT"
        log "Primary port set: $PORT"
        clear_fw_rules
        add_fw_rules "$PORT" "$PORT"
        # Not fatal if qBit is down: the mismatch check below retries every cycle
        if qbit_login && set_qbit_port "$PORT"; then
            log "Updated qBittorrent listening port to $PORT"
        else
            log "WARN: could not set qBittorrent port yet; will retry"
        fi
    elif is_known_port "$PORT"; then
        # Known port rotated back — re-add any rules UniFi wiped (each rule is
        # checked individually, so a partial wipe of nat or filter is caught too)
        for p in $KNOWN_PORTS; do
            add_fw_rules "$p" "$PRIMARY_PORT"
        done
        if qbit_login; then
            ACTUAL=$(get_qbit_port)
            if [ -n "$ACTUAL" ] && [ "$ACTUAL" != "$PRIMARY_PORT" ]; then
                log "qBit port mismatch ($ACTUAL != $PRIMARY_PORT), fixing"
                set_qbit_port "$PRIMARY_PORT" || log "WARN: qBit port fix failed; will retry"
            fi
        fi
    else
        # Genuinely new port — add DNAT to primary port, don't touch qBit
        log "New port discovered: $PORT (known: $KNOWN_PORTS)"
        KNOWN_PORTS="$KNOWN_PORTS $PORT"
        add_fw_rules "$PORT" "$PRIMARY_PORT"
    fi

    sleep "$REFRESH_INTERVAL"
done
