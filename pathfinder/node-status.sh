#!/bin/sh

# Node status report of the Pathfinder package, run as the Docker healthcheck.
# Prints one JSON line (see node_status_tools.sh in dappnode/staker-package-scripts):
# what Pathfinder is doing, from its own JSON-RPC and the snapshot marker the entrypoint
# leaves. Pathfinder is not an Ethereum client, so the report carries the verdict: the
# manifest declares this node as a status-report probe.
#
# Environment:
#   NODE_STATUS_TOOLS: Helper library to source (default /etc/profile.d/node_status_tools.sh)
#   NODE_STATUS_DIR: Directory of the snapshot marker (default /tmp/node-status)
#   NODE_STATUS_PROC: Process information directory (default /proc)
#   PATHFINDER_HTTP_RPC_ADDRESS: Pathfinder's own setting; the JSON-RPC port is taken from it

# Every call gets 2 s, so even a node that stops answering midway stays well inside the 10 s timeout
NS_TIMEOUT=${NS_TIMEOUT:-2}

# shellcheck source=/dev/null
. "${NODE_STATUS_TOOLS:-/etc/profile.d/node_status_tools.sh}" || exit 1

SNAPSHOT_MARKER="${NODE_STATUS_DIR:-/tmp/node-status}/snapshot"
PROC_DIR=${NODE_STATUS_PROC:-/proc}

# A block older than this is not the chain head, whatever starknet_syncing says. Same value as
# probe.maxHeadAgeSeconds in dappnode_package.json; Starknet blocks come every few seconds.
MAX_HEAD_AGE_SECONDS=300

NS_RPC_PORT=${PATHFINDER_HTTP_RPC_ADDRESS##*:}
case $NS_RPC_PORT in
'' | *[!0-9]*) NS_RPC_PORT=6060 ;;
esac
# Pathfinder's own methods are served under this path, not on the root
PATHFINDER_RPC_PATH=/rpc/pathfinder/v0_1

# The JSON-RPC does not answer: the entrypoint downloads or extracts a database snapshot, or
# Pathfinder is opening (and migrating) its database. The marker counts only while the
# process it names runs, so a marker left by a failed or killed run is never trusted. Progress
# is the share of the compressed snapshot that process has written (rclone) or read (zstd).
report_starting() {
    pid=""
    phase=""
    size=""
    if [ -f "$SNAPSHOT_MARKER" ]; then
        while IFS='=' read -r key value; do
            case $key in
            pid) pid=$value ;;
            phase) phase=$value ;;
            size) size=$value ;;
            esac
        done <"$SNAPSHOT_MARKER"
    fi
    case $phase in
    "Downloading snapshot") command=rclone counter=wchar ;;
    "Extracting snapshot") command=zstd counter=rchar ;;
    *) phase="" ;;
    esac
    case $pid in
    '' | *[!0-9]*) phase="" ;;
    esac
    if [ -z "$phase" ] || [ "$(process_name "$pid")" != "$command" ]; then
        ns_emit starting
        return
    fi
    progress=""
    bytes=$(sed -n "s/^$counter:[[:space:]]*//p" "$PROC_DIR/$pid/io" 2>/dev/null)
    case $size$bytes in
    *[!0-9]*) ;;
    *)
        if [ "${size:-0}" -gt 0 ] && [ -n "$bytes" ]; then
            permille=$((bytes * 1000 / size))
            progress="$((permille / 10)).$((permille % 10))"
        fi
        ;;
    esac
    ns_emit starting phase="$phase" progress="$progress"
}

# Prints the program name of a running process (basename of its first argument), nothing when
# it does not run
process_name() {
    name=$(tr '\0' '\n' 2>/dev/null <"$PROC_DIR/$1/cmdline" | head -n 1)
    printf '%s\n' "${name##*/}"
}

if ! syncing=$(ns_rpc starknet_syncing); then
    report_starting
    exit $?
fi

# Stop at the first call that fails: each one can take the full timeout. An empty database has
# no latest block yet (Pathfinder answers with an error).
height=""
head_time=""
set --
if block=$(ns_rpc starknet_getBlockWithTxHashes '["latest"]'); then
    height=$(ns_hex_to_dec "$(ns_json_get "$block" .block_number)")
    head_time=$(ns_hex_to_dec "$(ns_json_get "$block" .timestamp)")
    # Latest block whose state update Pathfinder has seen on Ethereum (L1). ns_rpc only calls the
    # root path, so this one is a plain curl with the same discipline.
    if l1=$(curl -sfg --noproxy '*' --proto '=http' --max-time "$NS_TIMEOUT" --connect-timeout "$NS_TIMEOUT" \
        -H 'Content-Type: application/json' \
        --data '{"jsonrpc":"2.0","id":1,"method":"pathfinder_lastL1AcceptedBlockHashAndNumber","params":[]}' \
        "http://127.0.0.1:$NS_RPC_PORT$PATHFINDER_RPC_PATH"); then
        verified=$(ns_json_get "$l1" '
            def commas: tostring | if length > 3 then (.[:-3] | commas) + "," + .[-3:] else . end;
            .result.block_number | numbers | floor | commas')
        [ -n "$verified" ] && set -- detail="Verified on Ethereum:Block $verified"
    fi
fi

fresh=false
case $head_time in
'' | *[!0-9]*) ;;
*) [ $(($(date +%s) - head_time)) -le "$MAX_HEAD_AGE_SECONDS" ] && fresh=true ;;
esac

# starknet_syncing is false when Pathfinder is fewer than 6 blocks behind the head it last saw,
# but also before it first asked the gateway for the head, so only a recent block makes it synced
if [ "$syncing" = "false" ] && [ "$fresh" = true ]; then
    ns_emit synced height="$height" headTime="$head_time" "$@"
    exit $?
fi

# The object: Pathfinder downloads and applies blocks one by one up to the head of the gateway
current=$(ns_json_get "$syncing" 'objects | .current_block_num')
highest=$(ns_json_get "$syncing" 'objects | .highest_block_num')
if [ -n "$current" ] && [ -n "$highest" ]; then
    ns_emit syncing phase="Downloading blocks" position="$current" target="$highest" \
        height="$height" headTime="$head_time" "$@"
    exit $?
fi

# Not reporting progress, but its latest block is old (or there is none): the head age shows how
# far behind it is
ns_emit syncing height="$height" headTime="$head_time" "$@"
exit $?
