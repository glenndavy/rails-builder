# imports/make-procfile-runner.nix
#
# Runs one Procfile role as a container's main process, plus the healthcheck
# that goes with it. Shared by make-rails-build.nix and make-rails-nix-build.nix.
#
# The role is run directly under tini rather than under a process manager, so
# the orchestrator's stop signal reaches the app itself and the orchestrator's
# grace period (docker --stop-timeout, ECS stopTimeout, Kubernetes
# terminationGracePeriodSeconds) is the only shutdown timeout. A process
# manager in between imposes its own (goreman: SIGKILL after a fixed 10s),
# which cuts off workers that are still finishing a job.
#
# Usage (from a docker entrypoint, after setting up the environment):
#   exec ${procfileRunner.exec} "''${PROCFILE_ROLE:-web}"
{pkgs}: let
  # Runs the role's command and stays alive until it has finished.
  procfileRole = pkgs.writeShellScriptBin "procfile-role" ''
    role="''${1:-''${PROCFILE_ROLE:-web}}"
    procfile="/app/''${PROCFILE_NAME:-Procfile}"

    if [[ ! "$role" =~ ^[A-Za-z0-9_-]+$ ]]; then
      echo "procfile-role: invalid role name '$role'" >&2
      exit 64
    fi
    if [ ! -f "$procfile" ]; then
      echo "procfile-role: $procfile not found" >&2
      exit 66
    fi

    cmd=""
    roles=""
    while IFS= read -r line || [ -n "$line" ]; do
      line="''${line%$'\r'}"
      if [[ "$line" =~ ^([A-Za-z0-9_-]+):[[:space:]]*(.*)$ ]]; then
        roles="$roles ''${BASH_REMATCH[1]}"
        if [ -z "$cmd" ] && [ "''${BASH_REMATCH[1]}" = "$role" ]; then
          cmd="''${BASH_REMATCH[2]}"
        fi
      fi
    done < "$procfile"

    if [ -z "$cmd" ]; then
      echo "procfile-role: no '$role' role in $procfile (roles:$roles)" >&2
      exit 64
    fi

    # PORT sets the port directly (takes precedence);
    # PROCFILE_BASE_PORT is the fallback (defaults to 5000)
    export PORT="''${PORT:-''${PROCFILE_BASE_PORT:-5000}}"

    # Pids of the other processes in this shell's process group, in $members.
    # Everything the role starts stays in the group unless it daemonises.
    read -r self_stat < /proc/$$/stat
    read -ra self_fields <<< "''${self_stat##*) }"
    pgrp="''${self_fields[2]}"
    group_members() {
      local f pid stat fields
      members=()
      for f in /proc/[0-9]*/stat; do
        pid="''${f#/proc/}"
        pid="''${pid%/stat}"
        [ "$pid" = "$$" ] && continue
        read -r stat 2>/dev/null < "$f" || continue
        read -ra fields <<< "''${stat##*) }"
        # fields: state ppid pgrp ...; skip zombies
        if [ "''${fields[2]}" = "$pgrp" ] && [ "''${fields[0]}" != "Z" ]; then
          members+=("$pid")
        fi
      done
    }

    child=""
    stopping=""

    # Stop signals go to every process in the group, so "a && b" or "a | b"
    # stops as a unit; CONT in case something was suspended (sidekiq quiet).
    stop_group() {
      local pid
      stopping=1
      group_members
      for pid in "''${members[@]}"; do
        kill -s "$1" "$pid" 2>/dev/null
        kill -s CONT "$pid" 2>/dev/null
      done
    }
    # Everything else (puma restarts, sidekiq quiet, log reopen, ...) is for
    # the app alone.
    forward() {
      [ -n "$child" ] && kill -s "$1" "$child" 2>/dev/null
    }
    for sig in TERM INT QUIT; do trap "stop_group $sig" "$sig"; done
    for sig in HUP USR1 USR2 TSTP CONT WINCH TTIN TTOU; do trap "forward $sig" "$sig"; done

    # A single command replaces this bash -c, so $child is the app itself.
    ${pkgs.bash}/bin/bash -c "$cmd" &
    child=$!

    # wait returns early whenever a trap runs, so loop until the child is gone
    while :; do
      wait "$child"
      status=$?
      if ! kill -0 "$child" 2>/dev/null; then
        wait "$child" 2>/dev/null
        last=$?
        [ "$last" -ne 127 ] && status=$last
        break
      fi
    done

    # This shell must outlive the app's graceful shutdown: once it exits, tini
    # exits and the container is torn down. With "a && b" the child shell dies
    # on the stop signal while the app is still finishing.
    if [ -n "$stopping" ]; then
      while group_members; [ "''${#members[@]}" -gt 0 ]; do
        ${pkgs.coreutils}/bin/sleep 0.2
      done
    fi

    exit "$status"
  '';

  # tini as PID 1: passes signals to procfile-role and reaps orphaned
  # processes.
  execScript = pkgs.writeShellScript "procfile-role-exec" ''
    exec ${pkgs.tini}/bin/tini -- ${procfileRole}/bin/procfile-role "$@"
  '';

  # Healthcheck script - checks the role's process and optionally HTTP endpoint
  healthcheckScript = pkgs.writeShellScriptBin "healthcheck" ''
    set -e

    # Configuration via environment variables
    ROLE="''${PROCFILE_ROLE:-web}"
    HEALTHCHECK_PORT="''${PORT:-''${PROCFILE_BASE_PORT:-5000}}"
    HEALTHCHECK_PATH="''${HEALTHCHECK_PATH:-/health}"
    HEALTHCHECK_TIMEOUT="''${HEALTHCHECK_TIMEOUT:-5}"

    # Check that procfile-role is running this role
    check_process() {
      local f args i
      for f in /proc/[0-9]*/cmdline; do
        args=()
        mapfile -d "" args < "$f" 2>/dev/null || continue
        for ((i = 0; i + 1 < ''${#args[@]}; i++)); do
          if [ "''${args[i]##*/}" = "procfile-role" ] && [ "''${args[i + 1]}" = "$ROLE" ]; then
            echo "OK: $ROLE is running"
            return 0
          fi
        done
      done
      echo "FAIL: $ROLE is not running"
      return 1
    }

    # HTTP healthcheck for web-like roles
    check_http() {
      local url="http://127.0.0.1:''${HEALTHCHECK_PORT}''${HEALTHCHECK_PATH}"
      local response
      response=$(${pkgs.curl}/bin/curl -sf -o /dev/null -w "%{http_code}" \
        --max-time "$HEALTHCHECK_TIMEOUT" "$url" 2>&1) || {
        echo "FAIL: HTTP healthcheck to $url failed"
        return 1
      }

      if [ "$response" -ge 200 ] && [ "$response" -lt 400 ]; then
        echo "OK: HTTP healthcheck returned $response"
        return 0
      else
        echo "FAIL: HTTP healthcheck returned $response"
        return 1
      fi
    }

    # Main healthcheck logic
    echo "Healthcheck for role: $ROLE"

    # Always check the role's process
    check_process || exit 1

    # For web-like roles, also check HTTP endpoint
    case "$ROLE" in
      web|server|puma|unicorn|rails)
        if [ "''${HEALTHCHECK_SKIP_HTTP:-}" != "true" ]; then
          check_http || exit 1
        fi
        ;;
      *)
        # Non-web roles: process check is sufficient
        echo "OK: Non-web role, skipping HTTP check"
        ;;
    esac

    echo "OK: All healthchecks passed"
    exit 0
  '';
in {
  inherit procfileRole healthcheckScript;
  exec = execScript;
}
