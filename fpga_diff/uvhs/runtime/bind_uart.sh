#!/usr/bin/env bash

set -euo pipefail

sh_quote() {
  local s=$1
  local q="'"
  local rep="'\\''"
  printf "'%s'" "${s//$q/$rep}"
}

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
host_dir=$(cd -- "$script_dir/../io/host" && pwd)

runtime_host=${FPGA_RUNTIME-}
remote_env=${REMOTE_ENV-}
uart_mode=${FPGA_UART_MODE:-physical}
vuart_board=${UVHS_VUART_BOARD:-0}
vuart_fpga=${UVHS_VUART_FPGA:-0}
vuart_instance=${UVHS_VUART_INSTANCE:-0}
vuart_burst_words=${UVHS_VUART_BURST_WORDS:-16}
vuart_gbus_host=${UVHS_GBUS_HOST:-127.0.0.1}
vuart_gbus_backend=${UVHS_GBUSD_BACKEND:-direct}
vuart_mock_sock=${UVHS_GBUSD_MOCK_SOCK:-}
vuart_gbus_sock=${UVHS_GBUSD_SOCK:-/tmp/uvhs-gbusd.sock}
vuart_gbusd=${UVHS_GBUSD:-}
vuart_vuartd=${UVHS_VUARTD:-}
vuart_pty_link=${UVHS_VUART_PTY_LINK:-}
vuart_ro_pty_link=${UVHS_VUART_RO_PTY_LINK:-}
vuart_sock=${UVHS_VUART_SOCK:-}
vuart_log=${UVHS_VUART_LOG:-}
vuart_rx_mode=${UVHS_VUART_RX_MODE:-exclusive}
vuart_replay_mode=${UVHS_VUART_REPLAY_MODE:-full}
vuart_replay_bytes=${UVHS_VUART_REPLAY_BYTES:-65536}

usage() {
  cat >&2 <<'EOF'
Usage: bind_uart.sh [options]
  --mode physical|vuart       UART backend (default: physical or $FPGA_UART_MODE)
  --board N                   UVHS board index (default: 0)
  --fpga N                    UVHS FPGA index (default: 0)
  --instance N                GBus instance (default: 0)
  --burst-words N             TX/RX burst words 1..48 (default: 16)
  --gbus-host HOST            UVHS runtime daemon host (default: 127.0.0.1)
  --gbus-backend direct|mock  uvhs_gbusd backend when starting broker (default: direct)
  --mock-sock PATH            Upstream mock GBus socket when --gbus-backend mock
  --gbus-sock PATH            uvhs_gbusd Unix socket (default: /tmp/uvhs-gbusd.sock)
  --gbusd PATH                Path to uvhs_gbusd binary
  --vuartd PATH               Path to uvhs_vuartd binary
  --pty-link PATH             Primary RW PTY symlink path
  --ro-pty-link PATH          Optional RO monitor PTY symlink path
  --sock PATH                 Optional Unix socket hub path
  --log PATH                  Optional continuous capture log path
  --rx-mode exclusive|shared  RX write mode (default: exclusive)
  --replay-mode full|tail|none Replay mode (default: full)
  --replay-bytes N            Replay buffer bytes (default: 65536)
EOF
  exit 2
}

while [[ $# -gt 0 ]]; do
  case $1 in
    --mode) uart_mode=$2; shift 2 ;;
    --board) vuart_board=$2; shift 2 ;;
    --fpga) vuart_fpga=$2; shift 2 ;;
    --instance) vuart_instance=$2; shift 2 ;;
    --burst-words) vuart_burst_words=$2; shift 2 ;;
    --gbus-host) vuart_gbus_host=$2; shift 2 ;;
    --gbus-backend) vuart_gbus_backend=$2; shift 2 ;;
    --mock-sock) vuart_mock_sock=$2; shift 2 ;;
    --gbus-sock) vuart_gbus_sock=$2; shift 2 ;;
    --gbusd) vuart_gbusd=$2; shift 2 ;;
    --vuartd) vuart_vuartd=$2; shift 2 ;;
    --pty-link) vuart_pty_link=$2; shift 2 ;;
    --ro-pty-link) vuart_ro_pty_link=$2; shift 2 ;;
    --sock) vuart_sock=$2; shift 2 ;;
    --log) vuart_log=$2; shift 2 ;;
    --rx-mode) vuart_rx_mode=$2; shift 2 ;;
    --replay-mode) vuart_replay_mode=$2; shift 2 ;;
    --replay-bytes) vuart_replay_bytes=$2; shift 2 ;;
    -h|--help) usage ;;
    *) echo "ERROR: unknown option: $1" >&2; usage ;;
  esac
done

case $uart_mode in
  physical|vuart) ;;
  *) echo "ERROR: --mode must be physical or vuart, got $uart_mode" >&2; exit 2 ;;
esac

start_remote_socat_pty() {
  local label=$1
  local host_uart=$2
  local remote_cmd=$3
  local uart_log="${host_uart}.log"
  local ssh_command=""
  printf -v ssh_command 'env LC_ALL=C ssh -T %q %q' "$runtime_host" "$remote_cmd"

  socat -d -d "pty,link=$host_uart,rawer,echo=0,waitslave" \
    "EXEC:$ssh_command,nofork" </dev/null >"$uart_log" 2>&1 &
  local bridge_pid=$!

  cleanup_remote_bridge() {
    kill "$bridge_pid" 2>/dev/null || true
    rm -f -- "$host_uart" "$uart_log"
  }
  trap cleanup_remote_bridge EXIT

  for _ in {1..50}; do
    [[ -L $host_uart ]] && break
    kill -0 "$bridge_pid" 2>/dev/null || {
      cat "$uart_log" >&2
      echo "ERROR: failed to start ${label} bridge" >&2
      exit 1
    }
    sleep 0.1
  done
  [[ -L $host_uart ]] || {
    echo "ERROR: ${label} PTY was not created; see $uart_log" >&2
    exit 1
  }

  local cleanup_command=""
  printf -v cleanup_command \
    'kill %q 2>/dev/null || true; rm -f -- %q %q' \
    "$bridge_pid" "$host_uart" "$uart_log"
  printf 'export FPGA_UART_PORT=%q\n' "$host_uart"
  printf 'export FPGA_HOST_CLEANUP_CMD=%q\n' "$cleanup_command"
  trap - EXIT
}

if [[ $uart_mode == vuart ]]; then
  if [[ -z $vuart_gbusd ]]; then
    if [[ -x $host_dir/build/uvhs_gbusd_uvhs ]]; then
      vuart_gbusd=$host_dir/build/uvhs_gbusd_uvhs
    else
      vuart_gbusd=$host_dir/build/uvhs_gbusd
    fi
  fi
  if [[ -z $vuart_vuartd ]]; then
    if [[ -x $host_dir/build/uvhs_vuartd_uvhs ]]; then
      vuart_vuartd=$host_dir/build/uvhs_vuartd_uvhs
    else
      vuart_vuartd=$host_dir/build/uvhs_vuartd
    fi
  fi

  if [[ -z $runtime_host ]]; then
    # Local execution directly on the UVHS runtime host
    [[ -x $vuart_vuartd ]] || {
      echo "ERROR: uvhs_vuartd executable not found: $vuart_vuartd" >&2
      exit 1
    }
    ref_lock="${vuart_gbus_sock}.ref.lock"
    clients_dir="${vuart_gbus_sock}.clients"
    managed_pid_file="${vuart_gbus_sock}.managed_pid"
    gbusd_log="${vuart_gbus_sock}.log"

    # Serialize broker startup and client refcount registration under flock so
    # concurrent endpoints never race on uvhs_gbusd and closing one endpoint
    # never stops a shared broker still serving another live uvhs_vuartd.
    bind_reg_file="${clients_dir}/$$"
    (
      flock -x 9
      # Create clients_dir inside ref_lock so teardown rmdir never races
      mkdir -p "$clients_dir"
      # Register our own shell PID immediately while holding ref_lock so no
      # concurrent teardown can reap the broker before uvhs_vuartd launches.
      printf '%s\n' "$$" >"$bind_reg_file"

      # Verify live broker via an actual OP_PING RPC (when uvhs_gbusd is present)
      # so a stale socket inode or an initializing external broker is never misclassified.
      broker_live=0
      if [[ -x $vuart_gbusd && -S $vuart_gbus_sock ]]; then
        if "$vuart_gbusd" --ping-sock "$vuart_gbus_sock" >/dev/null 2>&1; then
          broker_live=1
        fi
      elif [[ -S $vuart_gbus_sock ]]; then
        broker_live=1
      fi

      if [[ $broker_live == 0 ]]; then
        [[ -x $vuart_gbusd ]] || {
          rm -f -- "$bind_reg_file"
          echo "ERROR: uvhs_gbusd executable not found and $vuart_gbus_sock not listening" >&2
          exit 1
        }
        # Never unlink $vuart_gbus_sock here: only uvhs_gbusd holding <sock>.lock
        # unlinks/binds and serves OP_PING. If an external broker already holds
        # <sock>.lock while initializing its backend, our launched competitor
        # exits cleanly and we keep polling --ping-sock until the winner is ready.
        gbusd_args=(--sock "$vuart_gbus_sock" --backend "$vuart_gbus_backend")
        if [[ $vuart_gbus_backend == mock ]]; then
          gbusd_args+=(--mock-sock "$vuart_mock_sock")
        else
          gbusd_args+=(--gbus-host "$vuart_gbus_host")
        fi
        "$vuart_gbusd" "${gbusd_args[@]}" </dev/null >"$gbusd_log" 2>&1 9>&- &
        started_gbusd_pid=$!
        broker_ready=0
        broker_reused=0
        competitor_exited=0
        for _ in {1..50}; do
          if "$vuart_gbusd" --ping-sock "$vuart_gbus_sock" >/dev/null 2>&1; then
            lock_pid=$(cat "${vuart_gbus_sock}.lock" 2>/dev/null || true)
            if [[ "$lock_pid" != "$started_gbusd_pid" ]]; then
              broker_reused=1
            fi
            broker_ready=1
            break
          fi
          if [[ $competitor_exited == 0 ]] && ! kill -0 "$started_gbusd_pid" 2>/dev/null; then
            competitor_exited=1
            # Only keep waiting if another broker actively holds <sock>.lock
            if [[ ! -f "${vuart_gbus_sock}.lock" ]] || flock -n "${vuart_gbus_sock}.lock" true 2>/dev/null; then
              rm -f -- "$bind_reg_file"
              cat "$gbusd_log" >&2
              echo "ERROR: failed to start uvhs_gbusd" >&2
              exit 1
            fi
          fi
          sleep 0.1
        done
        [[ $broker_ready == 1 ]] || {
          kill "$started_gbusd_pid" 2>/dev/null || true
          rm -f -- "$bind_reg_file"
          echo "ERROR: uvhs_gbusd socket not ready: $vuart_gbus_sock" >&2
          exit 1
        }
        [[ $broker_reused == 1 ]] || printf '%s\n' "$started_gbusd_pid" >"$managed_pid_file"
      fi
    ) 9>"$ref_lock"

    ep_tag=""
    if [[ $vuart_board != 0 || $vuart_fpga != 0 || $vuart_instance != 0 ]]; then
      ep_tag="b${vuart_board}-f${vuart_fpga}-i${vuart_instance}-"
    fi
    primary_pty=${vuart_pty_link:-"/tmp/uvhs-${ep_tag}vuart0-${UID}-$$.pty"}
    vuartd_log="/tmp/uvhs-${ep_tag}vuartd0-${UID}-$$.log"
    vuartd_args=(
      --transport broker
      --gbus-sock "$vuart_gbus_sock"
      --board "$vuart_board"
      --fpga "$vuart_fpga"
      --instance "$vuart_instance"
      --burst-words "$vuart_burst_words"
      --rx-mode "$vuart_rx_mode"
      --replay-mode "$vuart_replay_mode"
      --replay-bytes "$vuart_replay_bytes"
      --pty-link "${primary_pty}:rw"
    )
    [[ -z $vuart_ro_pty_link ]] || vuartd_args+=(--pty-link "${vuart_ro_pty_link}:ro")
    [[ -z $vuart_sock ]] || vuartd_args+=(--sock "$vuart_sock")
    [[ -z $vuart_log ]] || vuartd_args+=(--log "$vuart_log")

    "$vuart_vuartd" "${vuartd_args[@]}" </dev/null >"$vuartd_log" 2>&1 &
    vuartd_pid=$!
    client_reg_file="${clients_dir}/${vuartd_pid}"
    (
      flock -x 9
      printf '%s\n' "$vuartd_pid" >"$client_reg_file"
      rm -f -- "$bind_reg_file"
    ) 9>"$ref_lock"

    q_client_reg=$(sh_quote "$client_reg_file")
    q_bind_reg=$(sh_quote "$bind_reg_file")
    q_clients_dir=$(sh_quote "$clients_dir")
    q_managed_pid=$(sh_quote "$managed_pid_file")
    q_lock_file=$(sh_quote "${vuart_gbus_sock}.lock")
    q_gbusd_log=$(sh_quote "$gbusd_log")
    q_ref_lock=$(sh_quote "$ref_lock")
    q_vuartd_pid=$(sh_quote "$vuartd_pid")

    # Exported cleanup command must be POSIX /bin/sh compatible so callers using
    # dash/make traps do not skip bash-only syntax and leak the broker.
    release_broker_ref_cmd="(flock -x 9; rm -f -- ${q_client_reg} ${q_bind_reg}; alive=0; for f in ${q_clients_dir}/*; do [ -f \"\$f\" ] || continue; p=\$(basename \"\$f\"); if kill -0 \"\$p\" 2>/dev/null; then alive=1; else rm -f -- \"\$f\"; fi; done; if [ \"\$alive\" = 0 ] && [ -f ${q_managed_pid} ]; then bp=\$(cat ${q_managed_pid} 2>/dev/null || true); lp=\$(cat ${q_lock_file} 2>/dev/null || true); if [ -n \"\$bp\" ] && [ \"\$bp\" = \"\$lp\" ]; then kill \"\$bp\" 2>/dev/null || true; i=0; while [ \"\$i\" -lt 30 ]; do kill -0 \"\$bp\" 2>/dev/null || break; sleep 0.05; i=\$((i + 1)); done; fi; rm -f -- ${q_managed_pid} ${q_gbusd_log}; rmdir ${q_clients_dir} 2>/dev/null || true; fi) 9>${q_ref_lock}"

    cleanup_cmd="kill ${q_vuartd_pid} 2>/dev/null || true"
    cleanup_cmd+="; i=0; while [ \"\$i\" -lt 30 ]; do kill -0 ${q_vuartd_pid} 2>/dev/null || break; sleep 0.05; i=\$((i + 1)); done"
    cleanup_cmd+="; rm -f -- $(sh_quote "$primary_pty") $(sh_quote "$vuartd_log")"
    [[ -z $vuart_ro_pty_link ]] || cleanup_cmd+=" $(sh_quote "$vuart_ro_pty_link")"
    cleanup_cmd+="; ${release_broker_ref_cmd}"

    cleanup_local_vuart() {
      eval "$cleanup_cmd" || true
    }
    trap cleanup_local_vuart EXIT

    for _ in {1..50}; do
      [[ -L $primary_pty ]] && break
      kill -0 "$vuartd_pid" 2>/dev/null || {
        cat "$vuartd_log" >&2
        echo "ERROR: failed to start uvhs_vuartd" >&2
        exit 1
      }
      sleep 0.1
    done
    [[ -L $primary_pty ]] || {
      cat "$vuartd_log" >&2
      echo "ERROR: vUART PTY symlink was not created: $primary_pty" >&2
      exit 1
    }

    printf 'export FPGA_UART_PORT=%s\n' "$(sh_quote "$primary_pty")"
    [[ -z $vuart_ro_pty_link ]] || printf 'export FPGA_UART_RO_PORT=%s\n' "$(sh_quote "$vuart_ro_pty_link")"
    [[ -z $vuart_sock ]] || printf 'export FPGA_UART_SOCK=%s\n' "$(sh_quote "$vuart_sock")"
    printf 'export FPGA_HOST_CLEANUP_CMD=%s\n' "$(sh_quote "$cleanup_cmd")"
    trap - EXIT
    exit 0
  fi

  # Remote runtime host mode: bridge remote uvhs_vuartd Unix socket hub to local PTY via ssh+socat
  command -v socat >/dev/null || {
    echo "ERROR: socat is required on the FPGA host" >&2
    exit 2
  }
  ep_tag=""
  if [[ $vuart_board != 0 || $vuart_fpga != 0 || $vuart_instance != 0 ]]; then
    ep_tag="b${vuart_board}-f${vuart_fpga}-i${vuart_instance}-"
  fi
  remote_sock=${vuart_sock:-"/tmp/uvhs-${ep_tag}vuart0.sock"}
  host_uart=${vuart_pty_link:-"/tmp/fpga-remote-${ep_tag}vuart0-${UID}-$$"}

  remote_check="$remote_env [[ -S $(printf '%q' "$remote_sock") ]] || {"
  remote_check+=" echo 'ERROR: remote uvhs_vuartd socket not found: $remote_sock (start uvhs_vuartd --sock $remote_sock on $runtime_host)' >&2; exit 1; }"
  env LC_ALL=C ssh -T "$runtime_host" "$remote_check"

  remote_bridge_cmd="$remote_env exec socat - UNIX-CONNECT:$(printf '%q' "$remote_sock")"
  start_remote_socat_pty "remote vUART" "$host_uart" "$remote_bridge_cmd"
  exit 0
fi

# Physical UART mode (legacy default, 100% backward compatible)
if [[ -z $runtime_host ]]; then
  printf 'export FPGA_UART_PORT=%q\n' /dev/ttyUSB0
  exit 0
fi

command -v socat >/dev/null || {
  echo "ERROR: socat is required on the FPGA host" >&2
  exit 2
}

host_uart="/tmp/fpga-remote-uart-${UID}-$$"
remote_uart_check="$remote_env command -v fuser >/dev/null || {"
remote_uart_check+=" echo 'ERROR: fuser is required on the FPGA runtime' >&2; exit 127; };"
remote_uart_check+=" if fuser /dev/ttyUSB0 >/dev/null 2>&1; then"
remote_uart_check+=" echo 'ERROR: /dev/ttyUSB0 already has a reader' >&2;"
remote_uart_check+=" fuser -v /dev/ttyUSB0 >&2; exit 1; fi"
env LC_ALL=C ssh -T "$runtime_host" "$remote_uart_check"

remote_uart_command="$remote_env exec socat - /dev/ttyUSB0,rawer,b115200"
start_remote_socat_pty "UART" "$host_uart" "$remote_uart_command"
