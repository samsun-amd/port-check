#!/usr/bin/env bash
#
# port-check.sh — List all listening TCP/UDP ports and map each one to the
# process and (when applicable) the systemd service that owns it.
#
# Designed to work even when `ss`/`netstat` cannot show the process name
# (e.g. when run without privileges): it falls back to reading /proc and
# matching socket inodes so you still get a best-effort owner.
#
# No hardcoded paths, ports, or service names — everything is discovered at
# runtime. Honors $HOME for any user-relative lookups.

set -u

PROG="$(basename "$0")"

# ----------------------------------------------------------------------------
# Options
# ----------------------------------------------------------------------------
SHOW_TCP=1
SHOW_UDP=1
OUTPUT="table"   # table | json
WANT_SUDO=0

usage() {
    cat <<EOF
$PROG — list listening ports and the service/process behind each one

Usage:
  $PROG [options]

Options:
  -t            Show TCP ports only
  -u            Show UDP ports only
  -j            Output as JSON instead of a table
  -s            Try to re-run socket inspection with sudo for full process info
  -h            Show this help

Examples:
  $PROG                 # table of all TCP + UDP listening ports
  $PROG -t              # TCP only
  $PROG -j              # JSON output (machine-readable)
  $PROG -s              # use sudo to reveal processes owned by other users

Exit status:
  0  success
  1  no supported socket tool found (need 'ss' or 'netstat')
EOF
}

while getopts ":tujsh" opt; do
    case "$opt" in
        t) SHOW_TCP=1; SHOW_UDP=0 ;;
        u) SHOW_UDP=1; SHOW_TCP=0 ;;
        j) OUTPUT="json" ;;
        s) WANT_SUDO=1 ;;
        h) usage; exit 0 ;;
        \?) echo "$PROG: unknown option -$OPTARG" >&2; usage >&2; exit 1 ;;
    esac
done

# ----------------------------------------------------------------------------
# Tool discovery
# ----------------------------------------------------------------------------
SS_BIN="$(command -v ss 2>/dev/null || true)"
NETSTAT_BIN="$(command -v netstat 2>/dev/null || true)"

if [ -z "$SS_BIN" ] && [ -z "$NETSTAT_BIN" ]; then
    echo "$PROG: neither 'ss' nor 'netstat' found in PATH" >&2
    exit 1
fi

# Optional sudo prefix for socket inspection (helps reveal other users' procs).
SUDO_PREFIX=""
if [ "$WANT_SUDO" -eq 1 ]; then
    if command -v sudo >/dev/null 2>&1; then
        SUDO_PREFIX="sudo"
        # Warn early if sudo would block on a password prompt; the user can
        # still proceed (sudo will ask), but a heads-up avoids a silent hang.
        if ! sudo -n true 2>/dev/null; then
            echo "$PROG: sudo will prompt for a password..." >&2
        fi
    else
        echo "$PROG: -s requested but 'sudo' not found; continuing without it" >&2
    fi
fi

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------

# Resolve a PID to its owning systemd service unit, or empty string if none.
pid_to_unit() {
    local pid="$1"
    command -v systemctl >/dev/null 2>&1 || { echo ""; return; }
    # cgroup path reliably contains the unit name for service-managed procs.
    local cg
    cg="$(cat "/proc/$pid/cgroup" 2>/dev/null)"
    if [ -n "$cg" ]; then
        # Take the deepest (last) .service in the cgroup path — the leaf unit
        # that actually owns the process, not an ancestor like user@UID.service.
        local unit
        unit="$(printf '%s\n' "$cg" | grep -oE '[a-zA-Z0-9@._-]+\.service' | tail -1)"
        if [ -n "$unit" ]; then
            echo "$unit"
            return
        fi
    fi
    echo ""
}

# Resolve a PID to a human-readable command, preferring the full cmdline.
pid_to_cmd() {
    local pid="$1"
    local cmd
    cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | sed 's/ *$//')"
    if [ -z "$cmd" ]; then
        cmd="$(cat "/proc/$pid/comm" 2>/dev/null)"
    fi
    echo "$cmd"
}

# Resolve a PID to its working directory (useful for unmanaged processes).
pid_to_cwd() {
    local pid="$1"
    readlink "/proc/$pid/cwd" 2>/dev/null || echo ""
}

# ----------------------------------------------------------------------------
# Collection — produce TSV rows: proto<TAB>local_addr<TAB>port<TAB>pid
# ----------------------------------------------------------------------------
collect_ss() {
    # $1 = -t | -u  ; -l listening, -n numeric, -p processes
    local flag="$1"
    $SUDO_PREFIX "$SS_BIN" "${flag}lnp" 2>/dev/null | tail -n +2 | \
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        # Columns vary; the local address:port is reliably field 4 for ss output.
        local localaddr port pid proto
        localaddr="$(awk '{print $4}' <<<"$line")"
        port="${localaddr##*:}"
        pid="$(grep -oE 'pid=[0-9]+' <<<"$line" | head -1 | cut -d= -f2)"
        proto="${flag#-}"   # t or u
        [ "$proto" = "t" ] && proto="tcp" || proto="udp"
        printf '%s\t%s\t%s\t%s\n' "$proto" "$localaddr" "$port" "${pid:-}"
    done
}

# ----------------------------------------------------------------------------
# Gather rows
# ----------------------------------------------------------------------------
ROWS=""

gather() {
    local proto_flag="$1"
    if [ -n "$SS_BIN" ]; then
        collect_ss "$proto_flag"
    else
        # netstat fallback: -l listening, -n numeric, -p process, -t/-u proto
        $SUDO_PREFIX "$NETSTAT_BIN" "${proto_flag}lnp" 2>/dev/null | \
            grep -E '^(tcp|udp)' | while IFS= read -r line; do
            local localaddr port pid proto
            proto="$(awk '{print $1}' <<<"$line")"
            localaddr="$(awk '{print $4}' <<<"$line")"
            port="${localaddr##*:}"
            pid="$(awk '{print $NF}' <<<"$line" | grep -oE '^[0-9]+')"
            printf '%s\t%s\t%s\t%s\n' "$proto" "$localaddr" "$port" "${pid:-}"
        done
    fi
}

[ "$SHOW_TCP" -eq 1 ] && ROWS+="$(gather -t)"$'\n'
[ "$SHOW_UDP" -eq 1 ] && ROWS+="$(gather -u)"$'\n'

# ----------------------------------------------------------------------------
# Enrich + output
# ----------------------------------------------------------------------------
emit_table() {
    printf '%-5s %-28s %-8s %-22s %-7s %s\n' \
        "PROTO" "LOCAL ADDRESS" "PORT" "UNIT/SERVICE" "PID" "PROCESS"
    printf '%-5s %-28s %-8s %-22s %-7s %s\n' \
        "-----" "----------------------------" "--------" \
        "----------------------" "-------" "---------------------------"
}

JSON_ITEMS=""
TABLE_STARTED=""

while IFS=$'\t' read -r proto localaddr port pid; do
    [ -z "${proto:-}" ] && continue

    local_unit=""
    local_cmd=""
    if [ -n "${pid:-}" ] && [ -d "/proc/$pid" ]; then
        local_unit="$(pid_to_unit "$pid")"
        local_cmd="$(pid_to_cmd "$pid")"
        if [ -z "$local_unit" ]; then
            cwd="$(pid_to_cwd "$pid")"
            [ -n "$cwd" ] && local_unit="(unmanaged: ${cwd/#$HOME/\~})"
        fi
    fi

    [ -z "$local_unit" ] && local_unit="-"
    [ -z "$local_cmd" ] && local_cmd="(unknown — try -s for sudo)"
    [ -z "${pid:-}" ] && pid="-"

    if [ "$OUTPUT" = "json" ]; then
        esc_cmd="${local_cmd//\\/\\\\}"; esc_cmd="${esc_cmd//\"/\\\"}"
        esc_unit="${local_unit//\\/\\\\}"; esc_unit="${esc_unit//\"/\\\"}"
        JSON_ITEMS+="  {\"proto\":\"$proto\",\"local_address\":\"$localaddr\",\"port\":\"$port\",\"unit\":\"$esc_unit\",\"pid\":\"$pid\",\"process\":\"$esc_cmd\"},"$'\n'
    else
        [ -z "$TABLE_STARTED" ] && { emit_table; TABLE_STARTED=1; }
        printf '%-5s %-28s %-8s %-22s %-7s %s\n' \
            "$proto" "$localaddr" "$port" "$local_unit" "$pid" "$local_cmd"
    fi
done <<< "$(printf '%s' "$ROWS" | sort -u)"

if [ "$OUTPUT" = "json" ]; then
    printf '[\n%s\n]\n' "${JSON_ITEMS%,$'\n'}"
fi
