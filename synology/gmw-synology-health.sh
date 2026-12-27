#!/bin/sh
# GMW Systems Health Report — Synology DSM collector.
#
# Same model as the Windows agent: one scheduled script, no resident process,
# a single JSON report POSTed to the apps portal. On DSM, run it from a
# Task Scheduler user-defined script (root for the full set of facts: SMART
# disk health and btrfs scrub need root; the basic OS/uptime/CPU/memory/
# volume/RAID set works as an ordinary user).
#
# Usage:
#   ./gmw-synology-health.sh              # collect and send
#   ./gmw-synology-health.sh --dry-run    # print the JSON, send nothing
#   ./gmw-synology-health.sh --fast       # skip the 1 s CPU sample
#
# Files beside the script:
#   agent.env   AGENT_ID, AGENT_KEY, REPORT_URL (0600)
#   spool/      retained reports awaiting a successful POST
#   health.log  status lines; never contains the key
#
# Version 0.2.0-synology adds storage.physicalDisks (SMART, root), per-volume
# storage.volumes[].scrub (btrfs, root) and per-disk resets24h from syslog.
# Version 0.3.0-synology adds dsmUpdate (Synology update availability via
# synoupgrade --check-smallupdate, with /usr/syno/etc/autoupdate.notify fallback).
# Version 0.3.1-synology adds the DSM 7.4+ path (synoupgrade --check + the
# /var/update/check_result/update JSON; --check-smallupdate is gone there).

set -u
PATH=/usr/syno/bin:/usr/syno/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
export PATH

BASE=$(cd "$(dirname "$0")" && pwd)
ENV_FILE="$BASE/agent.env"
SPOOL="$BASE/spool"
TMP="$BASE/tmp"
LOG="$BASE/health.log"

DRY=0
FAST=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY=1 ;;
        --fast) FAST=1 ;;
        --help|-h) echo "usage: $0 [--dry-run] [--fast]"; exit 0 ;;
        *) echo "unknown argument: $arg" >&2; exit 2 ;;
    esac
done

umask 077
mkdir -p "$SPOOL" "$TMP" || exit 1
touch "$LOG" 2>/dev/null || true

log() {
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG" 2>/dev/null || true
}

json_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\r\n'
}

if [ ! -f "$ENV_FILE" ]; then
    echo "missing $ENV_FILE" >&2
    exit 1
fi
. "$ENV_FILE"
if [ -z "${AGENT_ID:-}" ] || [ -z "${AGENT_KEY:-}" ] || [ -z "${REPORT_URL:-}" ]; then
    echo "agent.env must set AGENT_ID, AGENT_KEY and REPORT_URL" >&2
    exit 1
fi

command -v curl >/dev/null 2>&1 || { echo "curl not found" >&2; exit 1; }

START_TS=$(date +%s)
log "start"

# ----------------------------------------------------------------- OS / uptime
. /etc/VERSION 2>/dev/null || true
productversion=${productversion:-unknown}
buildnumber=${buildnumber:-0}
smallfixnumber=${smallfixnumber:-0}
if [ "$smallfixnumber" -gt 0 ] 2>/dev/null; then
    os_build="${buildnumber}u${smallfixnumber}"
else
    os_build="${buildnumber}"
fi
os_product="Synology DSM ${productversion}"
hostname=$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname 2>/dev/null || echo synology)
uptime_hours=$(awk '{printf "%.1f", $1/3600}' /proc/uptime 2>/dev/null || echo 0)

# ----------------------------------------------------------------------- CPU
read_cpu() {
    awk '/^cpu /{t=0; for (i=2; i<=NF; i++) t+=$i; print t, $5+$6}' /proc/stat 2>/dev/null
}
if [ "$FAST" = 1 ]; then
    cpus=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)
    [ "$cpus" -gt 0 ] 2>/dev/null || cpus=1
    load1=$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo 0)
    cpu_pct=$(awk -v l="$load1" -v n="$cpus" 'BEGIN{p=100*l/n; if(p<0)p=0; if(p>100)p=100; printf "%.1f", p}')
else
    cpu1=$(read_cpu)
    t1=${cpu1% *}; i1=${cpu1#* }
    sleep 1
    cpu2=$(read_cpu)
    t2=${cpu2% *}; i2=${cpu2#* }
    cpu_pct=$(awk -v t1="$t1" -v i1="$i1" -v t2="$t2" -v i2="$i2" \
        'BEGIN{dt=t2-t1; di=i2-i1; if(dt<=0){print "0.0"; exit} p=100*(dt-di)/dt; if(p<0)p=0; if(p>100)p=100; printf "%.1f", p}')
fi

# -------------------------------------------------------------------- memory
mem_pct=$(awk '
    /^MemTotal:/{t=$2}
    /^MemAvailable:/{a=$2}
    /^MemFree:/{f=$2}
    /^Buffers:/{b=$2}
    /^Cached:/{c=$2}
    END{
        if (a=="") a=f+b+c;
        if (t<=0) { print "0.0"; exit }
        p=100*(t-a)/t; if(p<0)p=0; if(p>100)p=100; printf "%.1f", p
    }' /proc/meminfo 2>/dev/null || echo 0)

# ------------------------------------------------------------------- volumes
scrub_json_for() {
    _sv=$1
    command -v btrfs >/dev/null 2>&1 || return 0
    _sout=$(btrfs scrub status "$_sv" 2>/dev/null) || return 0
    [ -n "$_sout" ] || return 0
    _state=""
    _started=""
    _dur=""
    if printf '%s\n' "$_sout" | awk '/^[ \t]*Status:/ { found=1 } END { exit !found }'; then
        _state=$(printf '%s\n' "$_sout" | awk '/^[ \t]*Status:/ { sub(/^[^:]*:[ \t]*/, ""); gsub(/[ \t]+$/, ""); print tolower($0); exit }')
        _started=$(printf '%s\n' "$_sout" | sed -n 's/^[ \t]*Scrub started:[ \t]*//p' | head -n 1)
        _dur=$(printf '%s\n' "$_sout" | sed -n 's/^[ \t]*Duration:[ \t]*//p' | head -n 1)
    else
        _oldline=$(printf '%s\n' "$_sout" | grep -i 'scrub started at' | head -n 1)
        if [ -n "$_oldline" ]; then
            case "$_oldline" in
                *"finished after"*)
                    _state=finished
                    _srest=${_oldline#*scrub started at }
                    _started=${_srest%% and finished after *}
                    _dur=${_srest##* and finished after }
                    ;;
                *"still running"*|*"running for"*)
                    _state=running
                    ;;
                *interrupted*|*aborted*)
                    _state=aborted
                    ;;
                *)
                    _state=unknown
                    ;;
            esac
        elif printf '%s\n' "$_sout" | grep -qi 'no stats available'; then
            _state=none
        else
            _state=unknown
        fi
    fi
    case "$_state" in
        finished) ;;
        running) ;;
        aborted|interrupted) _state=aborted ;;
        none) ;;
        *) _state=unknown ;;
    esac
    _errors=null
    _eline=$(printf '%s\n' "$_sout" | awk '/^[ \t]*Error summary:/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }')
    if [ -n "$_eline" ]; then
        case "$_eline" in
            *"no errors"*) _errors=0 ;;
            *)
                _esum=$(printf '%s\n' "$_eline" | grep -o '[0-9][0-9]*' | awk '{s+=$1} END{print s+0}')
                case "$_esum" in
                    ''|*[!0-9]*) ;;
                    *) _errors=$_esum ;;
                esac
                ;;
        esac
    else
        _eold=$(printf '%s\n' "$_sout" | grep -o 'with [0-9][0-9]* error' | grep -o '[0-9][0-9]*' | head -n 1)
        [ -n "$_eold" ] && _errors=$_eold
    fi
    _last=null
    if [ "$_state" = finished ] || [ "$_state" = aborted ]; then
        _started=$(printf '%s' "$_started" | sed -e 's/^[ \t]*//' -e 's/[ \t]*$//')
        _dur=$(printf '%s' "$_dur" | sed -e 's/^[ \t]*//' -e 's/[ \t]*$//')
        if [ -n "$_started" ] && [ -n "$_dur" ]; then
            _se=$(date -d "$_started" +%s 2>/dev/null) || _se=""
            _ds=$(printf '%s' "$_dur" | awk -F: '{ if (NF>=3) printf "%d", $1*3600+$2*60+$3; else if (NF==2) printf "%d", $1*60+$2; else printf "" }')
            if [ -n "$_se" ] && [ -n "$_ds" ]; then
                _iso=$(date -u -d "@$(( _se + _ds ))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
                [ -n "$_iso" ] && _last="\"$_iso\""
            fi
        fi
    fi
    printf '{"state":"%s","lastEndUtc":%s,"errors":%s}' "$_state" "$_last" "$_errors"
}

# Every mounted /volumeN, not just volume1; a NAS can have several pools.
: > "$TMP/volume.items"
df -P 2>/dev/null | awk 'NR>1 && $6 ~ /^\/volume[0-9]+$/ {print $6, $2, $4}' | while read -r mount_point total_kb avail_kb; do
    [ -n "$mount_point" ] || continue
    [ -n "$total_kb" ] || total_kb=0
    [ -n "$avail_kb" ] || avail_kb=0
    free_pct=$(awk -v a="$avail_kb" -v t="$total_kb" 'BEGIN{if(t<=0){print "0.0"; exit} printf "%.1f", 100*a/t}')
    free_gb=$(awk -v a="$avail_kb" 'BEGIN{printf "%.1f", a/1024/1024}')
    fs_type=$(mount 2>/dev/null | awk -v m="$mount_point" '$3==m {print $5; exit}')
    [ -n "$fs_type" ] || fs_type=unknown
    scrub_json=$(scrub_json_for "$mount_point")
    if [ -n "$scrub_json" ]; then
        printf '{"drive":"%s","fs":"%s","freePct":%s,"freeGb":%s,"scrub":%s}\n' \
            "$(json_escape "$mount_point")" "$(json_escape "$fs_type")" "$free_pct" "$free_gb" "$scrub_json" >> "$TMP/volume.items"
    else
        printf '{"drive":"%s","fs":"%s","freePct":%s,"freeGb":%s}\n' \
            "$(json_escape "$mount_point")" "$(json_escape "$fs_type")" "$free_pct" "$free_gb" >> "$TMP/volume.items"
    fi
done
volumes_json=$(tr '\n' ',' < "$TMP/volume.items" | sed 's/,$//')

# ---------------------------------------------------------------------- RAID
# DSM's system arrays can be one member short when a dedicated hot spare is
# reserved; the spare is present but not an md member. Report that as a spare,
# not as a degraded array. Data arrays report their own active/total counts.
spare_disk=""
for dev in /dev/sd?; do
    [ -b "$dev" ] || continue
    d=$(basename "$dev")
    if awk -v d="$d" '$4 ~ "^" d "[0-9]+$" {found=1} END{exit !found}' /proc/partitions 2>/dev/null; then
        continue
    fi
    if grep -q "$d[0-9]*\[" /proc/mdstat 2>/dev/null; then
        continue
    fi
    spare_disk="$d"
    break
done

: > "$TMP/raid.items"
# /proc/mdstat puts the [total/active] counts on the continuation line, not the
# mdN header, so parse the block rather than one line.
awk '
    /^md[0-9]+ :/ {
        if (name != "") print name, level, total, active
        name=$1; level=$4; total=""; active=""; next
    }
    name != "" && match($0, /\[[0-9]+\/[0-9]+\]/) {
        s=substr($0, RSTART+1, RLENGTH-2); split(s, a, "/"); total=a[1]; active=a[2]
    }
    END { if (name != "") print name, level, total, active }
' /proc/mdstat 2>/dev/null | while read -r name level total active; do
    [ -n "$name" ] || continue
    [ -n "$total" ] || continue
    [ -n "$active" ] || continue
    state=healthy
    spare=""
    if [ "$active" -lt "$total" ] 2>/dev/null; then
        if [ $((total - active)) -eq 1 ] && [ -n "$spare_disk" ]; then
            state="healthy (hot spare)"
            spare="$spare_disk"
        else
            state=degraded
        fi
    fi
    if [ -n "$spare" ]; then
        spare_json=$(printf '"%s"' "$spare")
    else
        spare_json=null
    fi
    printf '{"name":"%s","level":"%s","state":"%s","active":%s,"total":%s,"spare":%s}\n' \
        "$name" "$level" "$state" "$active" "$total" "$spare_json" >> "$TMP/raid.items"
done
raid_json=$(tr '\n' ',' < "$TMP/raid.items" | sed 's/,$//')

# --------------------------------------------------------------------- disks
# 24 h count of disk reset/reconnect kernel lines per device (best effort;
# /var/log/messages is root-only on DSM 7, so this is "null" without root).
disk_resets_24h() {
    _drdev=$1
    [ -r /var/log/messages ] || { printf 'null'; return; }
    _cutoff=$(( $(date +%s) - 86400 ))
    _drn=$(LC_ALL=C awk -v dev="$_drdev" -v cutoff="$_cutoff" '
        BEGIN {
            m["Jan"]=1; m["Feb"]=2; m["Mar"]=3; m["Apr"]=4; m["May"]=5; m["Jun"]=6
            m["Jul"]=7; m["Aug"]=8; m["Sep"]=9; m["Oct"]=10; m["Nov"]=11; m["Dec"]=12
            y = strftime("%Y") + 0; cm = strftime("%m") + 0
        }
        {
            if (!($1 in m)) next
            mo = m[$1]; dy = $2 + 0
            split($3, t, ":"); hh = t[1] + 0; mi = t[2] + 0; ss = t[3] + 0
            yy = y; if (mo > cm) yy = y - 1
            ep = mktime(yy " " mo " " dy " " hh " " mi " " ss)
            if (ep < cutoff) next
            low = tolower($0)
            if (low !~ ("(^|[^a-z0-9_])" dev "([^a-z0-9_]|$)")) next
            if (low ~ /(reset|resetting|link .*down|link is up|reconnect|failed command|failed result|i\/o error|sense key|medium error|unrecovered read error|hard reset|device offline|device online)/) c++
        }
        END { print c + 0 }
    ' /var/log/messages 2>/dev/null) || _drn=""
    case "$_drn" in
        ''|*[!0-9]*) printf 'null' ;;
        *) printf '%s' "$_drn" ;;
    esac
}

: > "$TMP/disk.items"
for dev in /dev/sd?; do
    [ -b "$dev" ] || continue
    d=$(basename "$dev")
    size_gb=null
    if [ -r "/sys/block/$d/size" ]; then
        sectors=$(cat "/sys/block/$d/size" 2>/dev/null)
        case "$sectors" in
            ''|*[!0-9]*) ;;
            *) size_gb=$(awk -v s="$sectors" 'BEGIN{printf "%.1f", s*512/1073741824}') ;;
        esac
    fi
    health_val=""
    op_val=""
    temp=null; poh=null; wear=null; realloc=null; pending=null; unc=null; ctout=null; lcc=null
    if command -v smartctl >/dev/null 2>&1; then
        smart_out=$(smartctl -d sat -H -A "$dev" 2>/dev/null)
        smart_rc=$?
        if [ -z "$smart_out" ] || printf '%s\n' "$smart_out" | grep -qi 'lacks SMART\|SMART support is: *Unavailable'; then
            smart_out=$(smartctl -H -A "$dev" 2>/dev/null)
            smart_rc=$?
        fi
        if [ -n "$smart_out" ] && [ $((smart_rc & 2)) -eq 0 ]; then
            op_val=ok
            rez=$(printf '%s\n' "$smart_out" | grep -i 'overall-health' | sed 's/.*: *//' | tr 'a-z' 'A-Z' | tr -d ' \r' | head -n 1)
            case "$rez" in
                PASSED*) health_val=healthy ;;
                FAILED*) health_val=failing ;;
                *)
                    rez2=$(printf '%s\n' "$smart_out" | grep -i 'SMART Health Status' | sed 's/.*: *//' | tr 'a-z' 'A-Z' | tr -d ' \r' | head -n 1)
                    case "$rez2" in
                        OK*) health_val=healthy ;;
                        '') ;;
                        *) health_val=failing ;;
                    esac
                    ;;
            esac
            if [ $((smart_rc & 56)) -ne 0 ]; then
                health_val=failing
            fi
            attrs=$(printf '%s\n' "$smart_out" | awk '
                function firstnum(s) { if (match(s, /^[0-9]+/)) return substr(s, 1, RLENGTH); return "" }
                $1 ~ /^[0-9]+$/ && NF >= 10 {
                    id = $1 + 0
                    name = tolower($2)
                    raw = ""
                    for (i = 10; i <= NF; i++) raw = raw (i > 10 ? " " : "") $i
                    n = firstnum(raw)
                    if (id == 5) realloc = n
                    else if (id == 9) poh = n
                    else if (id == 190) temp190 = n
                    else if (id == 194) temp194 = n
                    else if (id == 197) pending = n
                    else if (id == 198) unc = n
                    else if (id == 188) ctout = n
                    else if (id == 193) lcc = n
                    if (name ~ /percentage_used|percentage used/) {
                        if (n != "") wear = n
                    } else if (name ~ /media_wearout|wear_leveling|ssd_life_left|remaining_life/ && $4 ~ /^[0-9]+$/) {
                        v = 100 - ($4 + 0); if (v < 0) v = 0; if (v > 100) v = 100; wear = v
                    }
                }
                END {
                    t = (temp194 != "" && temp194 != "0") ? temp194 : temp190
                    printf "temp=%s\npoh=%s\nwear=%s\nrealloc=%s\npending=%s\nunc=%s\nctout=%s\nlcc=%s\n", t, poh, wear, realloc, pending, unc, ctout, lcc
                }')
            for line in $attrs; do
                case "$line" in
                    temp=*) v=${line#temp=}; [ -n "$v" ] && temp=$v ;;
                    poh=*) v=${line#poh=}; [ -n "$v" ] && poh=$v ;;
                    wear=*) v=${line#wear=}; [ -n "$v" ] && wear=$v ;;
                    realloc=*) v=${line#realloc=}; [ -n "$v" ] && realloc=$v ;;
                    pending=*) v=${line#pending=}; [ -n "$v" ] && pending=$v ;;
                    unc=*) v=${line#unc=}; [ -n "$v" ] && unc=$v ;;
                    ctout=*) v=${line#ctout=}; [ -n "$v" ] && ctout=$v ;;
                    lcc=*) v=${line#lcc=}; [ -n "$v" ] && lcc=$v ;;
                esac
            done
        fi
    fi
    resets=$(disk_resets_24h "$d")
    item=$(printf '"device":"%s","sizeGb":%s' "$(json_escape "$d")" "$size_gb")
    [ -n "$health_val" ] && item="$item,\"health\":\"$health_val\""
    [ -n "$op_val" ] && item="$item,\"operational\":\"$op_val\""
    item="$item,\"temperatureC\":$temp,\"powerOnHours\":$poh,\"wearPct\":$wear,\"reallocatedSectors\":$realloc,\"pendingSectors\":$pending,\"uncorrectableSectors\":$unc,\"commandTimeouts\":$ctout,\"loadCycleCount\":$lcc,\"resets24h\":$resets"
    printf '{%s}\n' "$item" >> "$TMP/disk.items"
done
disks_json=$(tr '\n' ',' < "$TMP/disk.items" | sed 's/,$//')

# ------------------------------------------------------------------ DSM update
# DSM 6: synoupgrade --check-smallupdate checks for a patch without a major
# version change and works as an ordinary user; output looks like:
#   Available smallupdate: DSM 6.2.4-25556 Update 9, reboot type: now
# /usr/syno/etc/autoupdate.notify is a fallback if the command is unavailable.
# DSM 7.4+: --check-smallupdate is gone. synoupgrade --check writes a JSON
# result to /var/update/check_result/update (root-only; our task runs root).
dsm_checked=false
dsm_available=false
dsm_version=""
dsm_reboot=""
dsm_source=""
synoupgrade_bin=""
for cand in /usr/syno/sbin/synoupgrade /usr/syno/bin/synoupgrade; do
    if [ -x "$cand" ]; then synoupgrade_bin="$cand"; break; fi
done
dsm_major=${majorversion:-0}
case "$dsm_major" in ''|*[!0-9]*) dsm_major=0 ;; esac
if [ -n "$synoupgrade_bin" ]; then
    if [ "$dsm_major" -ge 7 ] 2>/dev/null; then
        if command -v timeout >/dev/null 2>&1; then
            timeout 30 "$synoupgrade_bin" --check >/dev/null 2>&1
        else
            "$synoupgrade_bin" --check >/dev/null 2>&1
        fi
        dsm_json_file=/var/update/check_result/update
        if [ -r "$dsm_json_file" ]; then
            dsm_json=$(cat "$dsm_json_file" 2>/dev/null)
            if [ -n "$dsm_json" ]; then
                dsm_checked=true
                dsm_source=synoupgrade
                if printf '%s\n' "$dsm_json" | grep -Eq '"blAvailable"[[:space:]]*:[[:space:]]*true'; then
                    dsm_available=true
                    v_major=$(printf '%s\n' "$dsm_json" | grep -o '"iMajor":[0-9]*' | head -n 1 | cut -d: -f2)
                    v_minor=$(printf '%s\n' "$dsm_json" | grep -o '"iMinor":[0-9]*' | head -n 1 | cut -d: -f2)
                    v_micro=$(printf '%s\n' "$dsm_json" | grep -o '"iMicro":[0-9]*' | head -n 1 | cut -d: -f2)
                    v_build=$(printf '%s\n' "$dsm_json" | grep -o '"iBuildNumber":[0-9]*' | head -n 1 | cut -d: -f2)
                    v_nano=$(printf '%s\n' "$dsm_json" | grep -o '"iNano":[0-9]*' | head -n 1 | cut -d: -f2)
                    if [ -n "$v_major" ] && [ -n "$v_minor" ] && [ -n "$v_micro" ]; then
                        dsm_version="DSM ${v_major}.${v_minor}.${v_micro}"
                    else
                        dsm_version="DSM ${productversion}"
                    fi
                    [ -n "$v_build" ] && dsm_version="${dsm_version}-${v_build}"
                    case "$v_nano" in ''|0) ;; *) dsm_version="${dsm_version} Update ${v_nano}" ;; esac
                    dsm_reboot=$(printf '%s\n' "$dsm_json" | grep -o '"[A-Za-z]*[Rr]eboot[A-Za-z]*":"[^"]*"' | head -n 1 | cut -d'"' -f4)
                fi
            fi
        fi
    else
        if command -v timeout >/dev/null 2>&1; then
            dsm_out=$(timeout 25 "$synoupgrade_bin" --check-smallupdate 2>/dev/null)
        else
            dsm_out=$("$synoupgrade_bin" --check-smallupdate 2>/dev/null)
        fi
        dsm_rc=$?
        dsm_line=$(printf '%s\n' "$dsm_out" | grep -i 'Available .*update:' | head -n 1)
        if [ -n "$dsm_line" ]; then
            dsm_checked=true
            dsm_available=true
            dsm_version=$(printf '%s\n' "$dsm_line" | sed -n 's/.*Available [^:]*update: *\([^,]*\),.*/\1/p')
            dsm_reboot=$(printf '%s\n' "$dsm_line" | sed -n 's/.*reboot type: *\([^,]*\).*/\1/p')
            dsm_source=synoupgrade
        elif [ "$dsm_rc" = 0 ] && [ -n "$(printf '%s' "$dsm_out" | tr -d '[:space:]')" ]; then
            dsm_checked=true
            dsm_available=false
            dsm_source=synoupgrade
        fi
    fi
fi
if [ "$dsm_checked" = false ] && [ -r /usr/syno/etc/autoupdate.notify ]; then
    dsm_notify=$(sed -n 's/^version=//p' /usr/syno/etc/autoupdate.notify | head -n 1)
    if [ -n "$dsm_notify" ]; then
        dsm_checked=true
        dsm_available=true
        dsm_version="$dsm_notify"
        dsm_source=autoupdate.notify
    fi
fi

# ---------------------------------------------------------------------- meta
report_id=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || echo "")
[ -n "$report_id" ] || report_id="00000000-0000-4000-8000-$(date +%s)"
collected=$(date -u +%Y-%m-%dT%H:%M:%SZ)
if [ "$(id -u)" = "0" ]; then is_admin=true; else is_admin=false; fi
END_TS=$(date +%s)
DURATION_MS=$(( (END_TS - START_TS) * 1000 ))
[ "$DURATION_MS" -gt 0 ] 2>/dev/null || DURATION_MS=1

cat > "$TMP/report.json" <<EOF
{
  "meta": {
    "schemaVersion": 1,
    "agentVersion": "0.3.1-synology",
    "agentId": "$AGENT_ID",
    "reportId": "$report_id",
    "collectedUtc": "$collected",
    "isAdmin": $is_admin,
    "psVersion": "synology",
    "durationMs": $DURATION_MS
  },
  "os": {
    "product": "$(json_escape "$os_product")",
    "build": "$(json_escape "$os_build")",
    "hostname": "$(json_escape "$hostname")",
    "uptimeHours": $uptime_hours
  },
  "dsmUpdate": {
    "checked": $dsm_checked,
    "available": $dsm_available,
    "version": "$(json_escape "$dsm_version")",
    "rebootType": "$(json_escape "$dsm_reboot")",
    "source": "$(json_escape "$dsm_source")"
  },
  "memory": { "usedPct": $mem_pct },
  "cpu": { "loadPct": $cpu_pct },
  "storage": {
    "volumes": [ $volumes_json ],
    "physicalDisks": [ $disks_json ],
    "raid": [ $raid_json ]
  },
  "rebootRequired": { "any": false },
  "collectionErrors": []
}
EOF

if [ "$DRY" = 1 ]; then
    cat "$TMP/report.json"
    log "dry-run"
    exit 0
fi

# ---------------------------------------------------------------------- send
send_report() {
    file=$1
    code=$(curl -sS --max-time 30 --connect-timeout 10 \
        -A "GMWSystemsHealthAgent/synology-0.3.1" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $AGENT_KEY" \
        -H "X-GMWSys-Client: $AGENT_ID" \
        -o "$TMP/last-response" -w '%{http_code}' \
        --data-binary "@$file" "$REPORT_URL" 2>>"$LOG")
    case "$code" in
        2??) rm -f "$file"; log "sent $(basename "$file") status=$code"; return 0 ;;
        400|413|415) rm -f "$file"; log "discarded $(basename "$file") status=$code"; return 0 ;;
        *) log "kept $(basename "$file") status=$code"; return 1 ;;
    esac
}

for f in "$SPOOL"/*.json; do
    [ -f "$f" ] || continue
    send_report "$f" || break
done

spool_name="$(date -u +%Y%m%d-%H%M%S)-${report_id}.json"
cp "$TMP/report.json" "$SPOOL/$spool_name" || exit 1
chmod 600 "$SPOOL/$spool_name"
send_report "$SPOOL/$spool_name"
rc=$?
log "done rc=$rc"
exit "$rc"
