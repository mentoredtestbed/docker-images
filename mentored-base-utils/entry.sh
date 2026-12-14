#!/bin/bash
set -x

MENTORED_EXP_IFNAME="${MENTORED_EXP_IFNAME:-net1}"
TIMEOUT_CMD="${TIMEOUT_CMD:-0}"
TIME_WAIT_START="${TIME_WAIT_START:-0}"
INGRESS_KBS="${INGRESS_KBS:-99999999}"
EGRESS_KBS="${EGRESS_KBS:-99999999}"
ADD_SERVER_IP_TO_COMMAND="${ADD_SERVER_IP_TO_COMMAND:-no}"
PRE_CMD_PID=""
COMMAND_PID=""
STOP_WATCHER_PID=""

stop_runtime_processes() {
    if [ -n "$COMMAND_PID" ] && kill -0 "$COMMAND_PID" 2>/dev/null; then
        kill -TERM "$COMMAND_PID" 2>/dev/null || true
    fi
    if [ -n "$PRE_CMD_PID" ] && kill -0 "$PRE_CMD_PID" 2>/dev/null; then
        kill -TERM "$PRE_CMD_PID" 2>/dev/null || true
    fi
    if [ -f /var/run/dumpcap.pid ]; then
        DUMPCAP_PID="$(cat /var/run/dumpcap.pid 2>/dev/null || true)"
        if [ -n "$DUMPCAP_PID" ] && kill -0 "$DUMPCAP_PID" 2>/dev/null; then
            kill -TERM "$DUMPCAP_PID" 2>/dev/null || true
        fi
        rm -f /var/run/dumpcap.pid
    fi
}

trap stop_runtime_processes TERM INT USR1

watch_for_stop() {
    while [ ! -f /MENTORED_STOP ]; do
        sleep 1
    done
    echo "MENTORED_STOP detected; stopping experiment processes and packet capture"
    kill -USR1 "$$"
}

SERVER_NA_FLAGS=()
if [ -z "$SERVER_NA_NAME" ]; then
    echo "SERVER_NA_NAME is not set, defaulting to na-server for compatibility"
    SERVER_NA_NAME="na-server"
    if [ "$ADD_SERVER_IP_TO_COMMAND" = "no" ]; then
        SERVER_NA_FLAGS=(--optional)
    fi
else
    SERVER_NA_NAME="${SERVER_NA_NAME}"
    echo "SERVER_NA_NAME is set to $SERVER_NA_NAME"
fi

if [ -z "$MENTORED_MTU" ]; then
    MENTORED_MTU=1280
fi

# Executed pre-command if specified
if [ -n "$MENTORED_PRE_CMD" ]; then
    echo "MENTORED_PRE_CMD is set, executing it in the background"
    eval "$MENTORED_PRE_CMD" &
    PRE_CMD_PID=$!
fi

# 1. Modular Packet Capture Trigger
if [ "${ENABLE_CAPTURE:-false}" = "true" ]; then
    /usr/local/bin/start-capture.sh
fi

# Stop markers may be written while pods are warming up, so start watching
# before topology setup and command execution.
watch_for_stop &
STOP_WATCHER_PID=$!

# 2. Modular Firewall / IPTables Logging Trigger
if [ "${ENABLE_IPTABLES_LOGGING:-false}" = "true" ]; then
    /usr/local/bin/configure-iptables.sh
fi

# ==============================================================================
# STEP 1: WAIT FOR ALL PODS TO BE READY
# ==============================================================================
while [ ! -f /MENTORED_READY ] && [ ! -f /MENTORED_STOP ]; do
    sleep 1
done
if [ -f /MENTORED_STOP ]; then
    stop_runtime_processes
    echo "Experiment was stopped before readiness; keeping pod alive for collection"
    sleep infinity
fi
sync
sleep 1

mkdir -p /app/results
cp /MENTORED_READY /app/results/MENTORED_READY
[ -f /MENTORED_IP_LIST.json ] && cp /MENTORED_IP_LIST.json /app/results/MENTORED_IP_LIST.json
[ -f /MENTORED_IP_LIST.yaml ] && cp /MENTORED_IP_LIST.yaml /app/results/MENTORED_IP_LIST.yaml
[ -f /MENTORED_ENV.source ] && cp /MENTORED_ENV.source /app/results/MENTORED_ENV.source

# ==============================================================================
# STEP 2: MENTORED IP & ENVIRONMENT SOURCE SETUP
# ==============================================================================
if [[ -f "/MENTORED_IP_LIST.json" ]]
then
    python3 /usr/local/bin/create_env_from_mentored_ip_list.py /MENTORED_IP_LIST.json "$SERVER_NA_NAME" "$MENTORED_EXP_IFNAME" SERVER /MENTORED_ENV.source "${SERVER_NA_FLAGS[@]}"
    /usr/local/bin/setup_etc_hosts.py

    if [ ! -f /MENTORED_ENV.source ]; then
        touch /MENTORED_ENV.source
    fi

    source /MENTORED_ENV.source
    echo "source /MENTORED_ENV.source" >> /root/.bashrc

    python3 /usr/local/bin/ping_other_ips.py /MENTORED_IP_LIST.json $MENTORED_EXP_IFNAME
fi
# ==============================================================================
# STEP 3: CREATE VXLAN OVERLAY NETWORK (Now that DNS & Pods are Ready)
# ==============================================================================
if [ -n "$MENTORED_TOPOLOGY_CONFIG" ]; then
    echo "[Topology Setup] Executing setup-topology.py..."
    python3 /usr/local/bin/setup-topology.py
fi

# Create DNS overrides:
if [ -n "$MENTORED_DNS_NAMESERVERS" ]; then
    echo "$MENTORED_DNS_NAMESERVERS" > /etc/resolv.conf
fi
if [ -n "$MENTORED_DNS_ENV_ENTRIES" ]; then
    echo "$MENTORED_DNS_ENV_ENTRIES" > /etc/hosts
fi

# ==============================================================================
# STEP 4: CONFIGURE & BOOTSTRAP FRR ROUTING DAEMONS
# ==============================================================================
if [ -n "$FRR_CONF_CONTENT" ]; then
    echo "[FRR Setup] Enabling daemons..."
    sed -i 's/bgpd=no/bgpd=yes/' /etc/frr/daemons
    sed -i 's/zebra=no/zebra=yes/' /etc/frr/daemons

    echo "[FRR Setup] Writing /etc/frr/frr.conf..."
    echo "$FRR_CONF_CONTENT" > /etc/frr/frr.conf

    # Fix ownership and socket directory permissions
    mkdir -p /var/run/frr /var/log/frr
    chown -R frr:frr /etc/frr /var/run/frr /var/log/frr
    chmod 640 /etc/frr/frr.conf

    # Clean up lingering lockfiles if present
    rm -f /run/frr/*.pid /var/run/frr/*.pid

    echo "[FRR Setup] Starting FRR daemon service..."
    /usr/lib/frr/frrinit.sh start
fi

# ==============================================================================
# STEP 5: TIMED BENCHMARK EXECUTION
# ==============================================================================
WAIT_FOR_TIME=$(cat /MENTORED_READY)

while [ $(date +%s) -lt $WAIT_FOR_TIME ]; do
    sleep 1
done

sleep $TIME_WAIT_START

if [ -f /MENTORED_STOP ]; then
    stop_runtime_processes
    echo "Experiment was stopped before command execution; keeping pod alive for collection"
    sleep infinity
fi

CMD_SUFFIX=$SERVER_NA_NAME
if [ "$ADD_SERVER_IP_TO_COMMAND" == "no" ]; then
    CMD_SUFFIX=""
fi

COMMAND_ARGS=("$@")
if [ "$#" -eq 1 ] && [[ "$1" == *[[:space:]]* ]]; then
    echo "Single shell-form command argument detected; executing it through /bin/bash"
    if [ -n "$CMD_SUFFIX" ]; then
        COMMAND_ARGS=(/bin/bash -lc "$1 $CMD_SUFFIX")
    else
        COMMAND_ARGS=(/bin/bash -lc "$1")
    fi
elif [ -n "$CMD_SUFFIX" ]; then
    COMMAND_ARGS+=("$CMD_SUFFIX")
fi

if [ "$TIMEOUT_CMD" -gt 0 ]; then
    printf 'Executing with timeout:'
    printf ' %q' "${COMMAND_ARGS[@]}"
    printf '\n'
    timeout "$TIMEOUT_CMD" "${COMMAND_ARGS[@]}" &
    COMMAND_PID=$!
else
    printf 'Executing:'
    printf ' %q' "${COMMAND_ARGS[@]}"
    printf '\n'
    "${COMMAND_ARGS[@]}" &
    COMMAND_PID=$!
fi

if [ -f /MENTORED_STOP ]; then
    stop_runtime_processes
fi
wait "$COMMAND_PID" || true
stop_runtime_processes
wait "$COMMAND_PID" 2>/dev/null || true
if [ -n "$STOP_WATCHER_PID" ] && kill -0 "$STOP_WATCHER_PID" 2>/dev/null; then
    kill "$STOP_WATCHER_PID" 2>/dev/null || true
fi

if [ -f /MENTORED_STOP ]; then
    echo "Experiment stopped; keeping pod alive after process cleanup"
    sleep infinity
fi

if [ -z "$KILL_POD_AFTER_COMMAND" ] || [ "$KILL_POD_AFTER_COMMAND" == "false" ]; then
    echo "KILL_POD_AFTER_COMMAND is not set or set to false, sleeping forever to keep container alive"
    sleep infinity
else
    echo "KILL_POD_AFTER_COMMAND is set to true, exiting"
    exit 0
fi