#!/usr/bin/env bash
# keep-awake.harness.sh — focused tests for fleet-keep-awake busy/idle logic:
# documented Basalt/Strata live metrics, health fallback, auth config lifecycle,
# per-producer leases, idle grace, and the verified inhibitor lifecycle.
# Run: bash setup/gpu/tests/keep-awake.harness.sh
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/keep-awake-harness.XXXXXX")"
RUN_PID=""
cleanup_harness() {
    if [ -n "$RUN_PID" ]; then
        kill -TERM "$RUN_PID" 2>/dev/null || true
        wait "$RUN_PID" 2>/dev/null || true
        RUN_PID=""
    fi
    rm -rf "$TMP"
}
trap cleanup_harness EXIT INT TERM

PASS=0
FAIL=0
TEST_SECRET=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
ok() { PASS=$((PASS + 1)); printf 'ok %s\n' "$*"; }
not_ok() { FAIL=$((FAIL + 1)); printf 'not ok %s — %s\n' "$*" >&2; }

mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -u
url=""
auth_config=""
original_args=("$@")
while [ "$#" -gt 0 ]; do
    case "$1" in
        --config|-K) auth_config="${2:-}"; shift 2 ;;
        --write-out|-w|--header|-H|--max-time|-m) shift 2 ;;
        http://*) url="$1"; shift ;;
        *) shift ;;
    esac
done
case "$url" in
    */metrics) printf 'metrics\n' >> "$TEST_DIR/calls" ;;
    */health) printf 'health\n' >> "$TEST_DIR/calls" ;;
    *) printf 'other\n' >> "$TEST_DIR/calls" ;;
esac
if [[ "$url" == */metrics ]]; then
    if [ -n "$auth_config" ]; then
        printf '%s\n' "$auth_config" > "$TEST_DIR/auth-config-path"
        [ "$(stat -c '%a' "$auth_config" 2>/dev/null)" = 600 ] && : > "$TEST_DIR/auth-mode-ok"
        grep -Fqx "header = \"Authorization: Bearer $TEST_SECRET\"" "$auth_config" 2>/dev/null && : > "$TEST_DIR/auth-content-ok"
    fi
    for arg in "${original_args[@]}"; do
        [ "$arg" = "$TEST_SECRET" ] && : > "$TEST_DIR/secret-in-argv"
    done
    case "$TEST_SCENARIO" in
        idle|idle_proc_busy|idle_gpu_busy)
            printf '%s\n200\n' '{"live":{"state":"idle","queued":0,"running":0,"waiting":0,"admitting":0,"outside_slots":0,"slots":[{"state":"generating"}]},"requests":[{"finish":"length"}]}'
            ;;
        active_queue)
            printf '%s\n200\n' '{"live":{"state":"idle","queued":1,"running":0,"waiting":1,"admitting":0,"outside_slots":0,"slots":[{"state":"idle"}]}}'
            ;;
        active_running)
            printf '%s\n200\n' '{"live":{"state":"generating","queued":0,"running":1,"waiting":0,"admitting":0,"outside_slots":0}}'
            ;;
        active_admitting)
            printf '%s\n200\n' '{"live":{"state":"admitting","queued":0,"running":0,"waiting":0,"admitting":1}}'
            ;;
        unknown_shape)
            printf '%s\n200\n' '{"loaded":true,"queue":{"waiting":2}}'
            ;;
        no_live)
            printf '%s\n200\n' '{"loaded":true}'
            ;;
        malformed_json)
            printf '%s\n200\n' 'not-json'
            ;;
        http401)
            printf '%s\n401\n' '{"error":"unauthorized"}'
            ;;
        curl_error)
            exit 7
            ;;
        *)
            printf '%s\n500\n' '{"error":"unexpected scenario"}'
            ;;
    esac
else
    case "$TEST_SCENARIO" in
        basalt_generating) printf '%s\n200\n' '{"live":{"state":"generating"}}' ;;
        basalt_idle) printf '%s\n200\n' '{"live":{"state":"idle"}}' ;;
        basalt_waiting) printf '%s\n200\n' '{"live":{"state":"idle"},"queue_limits":{"waiting":2}}' ;;
        *)
            health_body="${FAKE_HEALTH_BODY:-}"
            [ -n "$health_body" ] || health_body='{"loaded":true}'
            printf '%s\n%s\n' "$health_body" "${FAKE_HEALTH_STATUS:-200}"
            ;;
    esac
fi
EOF
cat > "$TMP/bin/systemd-inhibit" <<'EOF'
#!/usr/bin/env bash
printf 'start\n' >> "$TEST_DIR/inhibit-log"
exec -a 'systemd-inhibit --what=sleep --mode=delay' /usr/bin/sleep 300
EOF
cat > "$TMP/bin/nvidia-smi" <<'EOF'
#!/usr/bin/env bash
if [ "${TEST_SCENARIO:-}" = idle_gpu_busy ]; then
    printf '1, 1024\n'
else
    exit 1
fi
EOF
cat > "$TMP/bin/pgrep" <<'EOF'
#!/usr/bin/env bash
if [ "${TEST_SCENARIO:-}" = idle_proc_busy ] && [[ " $* " == *" busyproc "* ]]; then
    exit 0
fi
exit 1
EOF
chmod +x "$TMP/bin/curl" "$TMP/bin/systemd-inhibit" "$TMP/bin/nvidia-smi" "$TMP/bin/pgrep"

wait_for_file() {
    local file="$1" tries=0
    while [ "$tries" -lt 120 ]; do
        [ -s "$file" ] && return 0
        /bin/sleep 0.05
        tries=$((tries + 1))
    done
    return 1
}

wait_for_grep() {
    local pattern="$1" file="$2" tries=0
    while [ "$tries" -lt 120 ]; do
        grep -q "$pattern" "$file" 2>/dev/null && return 0
        /bin/sleep 0.05
        tries=$((tries + 1))
    done
    return 1
}

wait_for_lines() {
    local file="$1" want="$2" tries=0 count
    while [ "$tries" -lt 120 ]; do
        count="$(wc -l < "$file" 2>/dev/null || printf '0')"
        [ "${count:-0}" -ge "$want" ] && return 0
        /bin/sleep 0.05
        tries=$((tries + 1))
    done
    return 1
}

start_daemon() {
    local case_dir="$1" home="$2" conf="$3"
    shift 3
    env TEST_DIR="$case_dir" HOME="$home" PATH="$TMP/bin:$PATH" FLEET_GPU_CONF="$conf" \
      KEEP_AWAKE_STATE_DIR="$case_dir/state" BACKSTOP_TOUCH="$case_dir/worker-activity" \
      KEEP_AWAKE_JOB_LEASE_FILE="$case_dir/worker-activity.jobs" \
      KEEP_AWAKE_INTERVAL_SEC="${KEEP_AWAKE_INTERVAL_SEC:-1}" \
      KEEP_AWAKE_IDLE_GRACE_SEC="${KEEP_AWAKE_IDLE_GRACE_SEC:-1}" \
      "$@" bash "$REPO/setup/gpu/keep-awake.sh" > "$case_dir/log" 2>&1 &
    RUN_PID=$!
}

stop_daemon() {
    [ -n "$RUN_PID" ] || return 0
    kill -TERM "$RUN_PID" 2>/dev/null || true
    wait "$RUN_PID" 2>/dev/null || true
    RUN_PID=""
}

make_case() {
    local name="$1"
    local case_dir="$TMP/$name" home="$TMP/$name/home"
    mkdir -p "$case_dir" "$home/.config/fleet" "$case_dir/state"
    printf 'STRATA_API_KEY=%s\n' "$TEST_SECRET" > "$home/.config/fleet/strata_api_key.env"
    chmod 600 "$home/.config/fleet/strata_api_key.env"
    printf '%s\n' "$case_dir"
}

queue_case() {
    local name="$1" engine="$2" scenario="$3" want_busy="$4" want_health="$5"
    local case_dir home conf
    case_dir="$(make_case "$name")"; home="$case_dir/home"; conf="$case_dir/gpu-policy.conf"
    if [ "$engine" = "strata" ]; then
        printf 'FLEET_GPU_ENGINE="strata"\nFLEET_GPU_QUEUE_URL="http://fake/metrics"\nFLEET_GPU_QUEUE_AUTH_FILE="%s/.config/fleet/strata_api_key.env"\nFLEET_GPU_INUSE_PROCS=""\nFLEET_GPU_ENGINE_PROCS="strata|basalt|llama|ollama|vllm"\n' "$home" > "$conf"
    else
        printf 'FLEET_GPU_ENGINE="basalt"\nFLEET_GPU_QUEUE_URL="http://fake/health"\nFLEET_GPU_QUEUE_AUTH_FILE=""\nFLEET_GPU_INUSE_PROCS=""\nFLEET_GPU_ENGINE_PROCS="strata|basalt|llama|ollama|vllm"\n' > "$conf"
    fi
    [ "$scenario" = "idle_proc_busy" ] && printf 'FLEET_GPU_INUSE_PROCS="busyproc"\n' >> "$conf"
    : > "$case_dir/calls"
    : > "$case_dir/inhibit-log"
    local env_args=(TEST_SCENARIO="$scenario" TEST_SECRET="$TEST_SECRET" FAKE_HEALTH_BODY="${FAKE_HEALTH_BODY:-{\"loaded\":true\}}" FAKE_HEALTH_STATUS="${FAKE_HEALTH_STATUS:-200}")
    start_daemon "$case_dir" "$home" "$conf" "${env_args[@]}"

    if [ "$engine" = "strata" ]; then
        wait_for_file "$case_dir/calls" || not_ok "$name reached metrics probe" "log: $(tr '\n' ' ' < "$case_dir/log")"
        if [ "$want_health" = 1 ]; then
            wait_for_grep '^health$' "$case_dir/calls" || not_ok "$name fell back to health" "calls: $(tr '\n' ' ' < "$case_dir/calls")"
        fi
    else
        wait_for_file "$case_dir/calls" || not_ok "$name reached basalt health probe" "log: $(tr '\n' ' ' < "$case_dir/log")"
    fi
    # Wait until the daemon has completed one full probe tick and started the
    # next (the extra health call is only issued on unknown/fallback paths).
    wait_for_lines "$case_dir/calls" "$((2 + want_health))" \
        || not_ok "$name completed a probe tick" "calls: $(tr '\n' ' ' < "$case_dir/calls")"
    stop_daemon

    if [ "$want_busy" = 1 ]; then
        grep -q 'busy (llm-or-gpu)' "$case_dir/log" && [ -s "$case_dir/inhibit-log" ] \
            && ok "$name holds sleep" \
            || not_ok "$name holds sleep" "log: $(tr '\n' ' ' < "$case_dir/log")"
    else
        if ! grep -q 'sleep inhibitor active' "$case_dir/log" && [ ! -s "$case_dir/inhibit-log" ]; then
            ok "$name does not hold sleep"
        else
            not_ok "$name does not hold sleep" "log: $(tr '\n' ' ' < "$case_dir/log")"
        fi
    fi

    if [ "$engine" = "strata" ]; then
        if [ "$want_health" = 0 ]; then
            if grep -q '^health$' "$case_dir/calls"; then
                not_ok "$name avoids health fallback" "calls: $(tr '\n' ' ' < "$case_dir/calls")"
            else
                ok "$name avoids health fallback"
            fi
        fi
        [ -f "$case_dir/auth-mode-ok" ] && ok "$name auth config mode 600" || not_ok "$name auth config mode 600" 'marker missing'
        [ -f "$case_dir/auth-content-ok" ] && ok "$name auth header in config" || not_ok "$name auth header in config" 'marker missing'
        [ ! -f "$case_dir/secret-in-argv" ] && ok "$name secret absent from curl argv" || not_ok "$name secret absent from curl argv" 'secret in argv'
        if [ -f "$case_dir/auth-config-path" ]; then
            if [ ! -e "$(cat "$case_dir/auth-config-path")" ]; then
                ok "$name auth config removed on exit"
            else
                not_ok "$name auth config removed on exit" 'temp config remained'
            fi
        fi
        ! grep -Fq "$TEST_SECRET" "$case_dir/log" && ok "$name secret absent from log" || not_ok "$name secret absent from log" 'secret found in log'
    fi
}

# Documented live fields + health fallback + auth lifecycle.
queue_case strata-idle strata idle 0 0
queue_case strata-active-queue strata active_queue 1 0
queue_case strata-active-running strata active_running 1 0
queue_case strata-active-admitting strata active_admitting 1 0
queue_case strata-unknown-shape strata unknown_shape 1 1
queue_case strata-no-live strata no_live 1 1
queue_case strata-malformed-json strata malformed_json 1 1
queue_case strata-http401 strata http401 1 1
queue_case strata-curl-error strata curl_error 1 1
FAKE_HEALTH_BODY='{"loaded":false}' queue_case strata-unknown-health-unloaded strata unknown_shape 0 1
FAKE_HEALTH_BODY='{"loaded":true}' queue_case strata-idle-proc-busy strata idle_proc_busy 1 0
FAKE_HEALTH_BODY='{"loaded":true}' queue_case strata-idle-gpu-busy strata idle_gpu_busy 1 0

# Basalt documented live fields.
queue_case basalt-generating basalt basalt_generating 1 0
queue_case basalt-idle basalt basalt_idle 0 0
queue_case basalt-waiting basalt basalt_waiting 1 0

# Per-producer leases + idle grace.
case_dir="$(make_case lease-grace)"; home="$case_dir/home"; conf="$case_dir/gpu-policy.conf"
printf 'FLEET_GPU_ENGINE=""\nFLEET_GPU_QUEUE_URL=""\nFLEET_GPU_QUEUE_AUTH_FILE=""\nFLEET_GPU_INUSE_PROCS=""\n' > "$conf"
: > "$case_dir/calls"; : > "$case_dir/inhibit-log"
now="$(date +%s)"
printf '%s 1\n' "$now" > "$case_dir/worker-activity.jobs"
printf '%s 1\n' "$now" > "$case_dir/worker-activity.jobs.container-b"
KEEP_AWAKE_IDLE_GRACE_SEC=4 start_daemon "$case_dir" "$home" "$conf" TEST_SCENARIO=leases TEST_SECRET="$TEST_SECRET"
wait_for_file "$case_dir/inhibit-log" && ok "fresh active leases acquire inhibitor" || not_ok "fresh active lease not recognized" "log: $(tr '\n' ' ' < "$case_dir/log")"
: > "$case_dir/worker-activity.jobs"
# Wait at least one interval so the daemon observes the remaining lease and
# refreshes the idle-grace deadline from that busy sample.
/bin/sleep 2
pid="$(tr -d '[:space:]' < "$case_dir/state/keep-awake-inhibit.pid" 2>/dev/null || true)"
if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    ok "one producer clearing its lease preserves the other lease"
else
    not_ok "one producer clearing its lease preserves the other lease" "pid=$pid"
fi
: > "$case_dir/worker-activity.jobs.container-b"
/bin/sleep 1
if grep -q 'idle after' "$case_dir/log"; then
    not_ok "idle grace retains inhibitor" "released too early"
else
    ok "idle grace retains inhibitor"
fi
wait_for_grep 'idle after' "$case_dir/log"
tries=0
while [ -e "$case_dir/state/keep-awake-inhibit.pid" ] && [ "$tries" -lt 120 ]; do
    /bin/sleep 0.05
    tries=$((tries + 1))
done
if grep -q 'idle after' "$case_dir/log" && [ ! -e "$case_dir/state/keep-awake-inhibit.pid" ]; then
    ok "idle grace eventually releases inhibitor and removes PID state"
else
    not_ok "idle grace eventually releases inhibitor" "log: $(tr '\n' ' ' < "$case_dir/log")"
fi
stop_daemon

for lease_state in stale malformed future; do
    case_dir="$(make_case "lease-$lease_state")"; home="$case_dir/home"; conf="$case_dir/gpu-policy.conf"
    printf 'FLEET_GPU_ENGINE=""\nFLEET_GPU_QUEUE_URL=""\nFLEET_GPU_QUEUE_AUTH_FILE=""\nFLEET_GPU_INUSE_PROCS=""\n' > "$conf"
    : > "$case_dir/calls"; : > "$case_dir/inhibit-log"
    case "$lease_state" in
        stale) printf '%s 1\n' "$(( $(date +%s) - 200 ))" > "$case_dir/worker-activity.jobs" ;;
        malformed) printf 'malformed lease\n' > "$case_dir/worker-activity.jobs" ;;
        future) printf '%s 1\n' "$(( $(date +%s) + 1000 ))" > "$case_dir/worker-activity.jobs" ;;
    esac
    start_daemon "$case_dir" "$home" "$conf" TEST_SCENARIO=leases TEST_SECRET="$TEST_SECRET"
    /bin/sleep 1
    stop_daemon
    if [ ! -s "$case_dir/inhibit-log" ] && ! grep -q 'sleep inhibitor active' "$case_dir/log"; then
        ok "$lease_state lease does not inhibit"
    else
        not_ok "$lease_state lease does not inhibit" "log: $(tr '\n' ' ' < "$case_dir/log")"
    fi
done

# Worker activity freshness.
case_dir="$(make_case activity-fresh)"; home="$case_dir/home"; conf="$case_dir/gpu-policy.conf"
printf 'FLEET_GPU_ENGINE=""\nFLEET_GPU_QUEUE_URL=""\nFLEET_GPU_QUEUE_AUTH_FILE=""\nFLEET_GPU_INUSE_PROCS=""\n' > "$conf"
: > "$case_dir/calls"; : > "$case_dir/inhibit-log"
printf 'now\n' > "$case_dir/worker-activity"
start_daemon "$case_dir" "$home" "$conf" TEST_SCENARIO=activity TEST_SECRET="$TEST_SECRET"
wait_for_file "$case_dir/inhibit-log" && ok "fresh worker activity acquires inhibitor" || not_ok "fresh worker activity not recognized" "log: $(tr '\n' ' ' < "$case_dir/log")"
stop_daemon

printf '\nkeep-awake harness: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
