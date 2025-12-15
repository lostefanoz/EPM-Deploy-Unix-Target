#!/bin/bash
set -euo pipefail
IFS=$'\n\t'
umask 077

trap 'rc=$?; if [[ $rc -ne 0 ]]; then echo "[ERROR] Script aborted (exit code $rc)." >&2; fi' EXIT

if [[ -f ".env" ]]; then
    # shellcheck source=/dev/null
    source ".env"
fi

RUN_ID=${RUN_ID:-$(date +%Y%m%d_%H%M%S)}

SERVERS_FILE=${SERVERS_FILE:-servers.csv}
REMOTE_USER=${REMOTE_USER:-epmuser}
REMOTE_TMP=${REMOTE_TMP:-/tmp}
LOG_DIR=${LOG_DIR:-logs}
EPM_STATUS_CSV=${EPM_STATUS_CSV:-"$LOG_DIR/epm_status_report_${RUN_ID}.csv"}
REMOTE_EPM_DIR=${REMOTE_EPM_DIR:-/tmp/epm}
LOCAL_ZIP_RHEL7=${LOCAL_ZIP_RHEL7:-epm7.zip}
LOCAL_ZIP_RHEL8=${LOCAL_ZIP_RHEL8:-${LOCAL_ZIP:-epm.zip}}
LOCAL_ZIP_RHEL9=${LOCAL_ZIP_RHEL9:-epm9.zip}

KEY_FILE_RHEL7=${KEY_FILE_RHEL7:-activation7.key}
KEY_FILE_RHEL8=${KEY_FILE_RHEL8:-${KEY_FILE:-activation.key}}
KEY_FILE_RHEL9=${KEY_FILE_RHEL9:-activation9.key}

REMOTE_ZIP_NAME=${REMOTE_ZIP_NAME:-epm.zip}
MASTER_LOG=${MASTER_LOG:-"$LOG_DIR/master_${RUN_ID}.log"}
COMPRESS_LOGS=${COMPRESS_LOGS:-0}
ARCHIVE_DIR=${ARCHIVE_DIR:-archive}
LOG_CHMOD=${LOG_CHMOD:-1}
ENCRYPT_LOGS=${ENCRYPT_LOGS:-0}
PKG_RETRY_COUNT=${PKG_RETRY_COUNT:-3}
PKG_RETRY_DELAY=${PKG_RETRY_DELAY:-5}

DRY_RUN=0
SKIP_KERNEL=0
CLEANUP_ONLY=0
KEEP_ARTIFACTS=0
ONLY_HOSTS=()
PROMPT_USER=0
USER_MODE_FROM_ARGS=0
PROMPT_AUTH=0
AUTH_SCOPE_FROM_ARGS=0
AUTH_MODE=${AUTH_MODE:-password} # password|key
AUTH_MODE_FROM_ARGS=0
SSH_KEY_PATH=${SSH_KEY_PATH:-}
HOSTKEY_CHECK=${HOSTKEY_CHECK:-accept-new} # accept-new|ask|no
DISABLE_SSH_AGENT_USER_SET=0
if [[ -n "${DISABLE_SSH_AGENT+x}" ]]; then
    DISABLE_SSH_AGENT_USER_SET=1
fi
DISABLE_SSH_AGENT=${DISABLE_SSH_AGENT:-0} # 1 to force passphrase prompt (no ssh-agent)
DISABLE_SSH_AGENT_FROM_ARGS=0
SSH_MUX=${SSH_MUX:-1} # 1 to reuse per-host connection (prompts once per host)
SSH_CONTROL_DIR=${SSH_CONTROL_DIR:-}

usage() {
    cat <<'EOF'
Usage:
  ./EPM_deploy_new.sh [options]

Options:
  --dry-run            Do not change anything; only checks and reporting.
  --user <username>    Remote SSH username (overrides REMOTE_USER).
  --prompt-user        Prompt for remote SSH username (for each host).
  --auth <mode>        SSH auth mode: password|key (default: password).
  --prompt-auth        Prompt for SSH auth (password/key) for each host.
  --ssh-key <path>     Private key path (used with auth=key).
  --hostkey-check <m>  Host key policy: accept-new|ask|no (default: accept-new).
  --no-agent           Disable ssh-agent usage (forces key passphrase prompt).
  --use-agent          Allow ssh-agent usage (may avoid passphrase prompts).
  --only <host>        Run only for a specific host (repeatable).
  --skip-kernel        Skip enabling kernel mode.
  --cleanup-only       Only cleanup /tmp artifacts (controlled via markers).
  --keep-artifacts     Keep /tmp artifacts (skip remote cleanup).
  --help               Show this help.

Environment:
  SERVERS_FILE, REMOTE_USER, REMOTE_TMP, LOG_DIR
  LOCAL_ZIP_RHEL7, LOCAL_ZIP_RHEL8, LOCAL_ZIP_RHEL9
  KEY_FILE_RHEL7, KEY_FILE_RHEL8, KEY_FILE_RHEL9
  REMOTE_EPM_DIR, REMOTE_ZIP_NAME
  COMPRESS_LOGS=1, ARCHIVE_DIR
  LOG_CHMOD=0|1, ENCRYPT_LOGS=0|1
  HOSTKEY_CHECK=accept-new|ask|no
  DISABLE_SSH_AGENT=0|1
  SSH_MUX=0|1
  SSH_CONTROL_DIR=/path/to/dir
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --user)
            [[ $# -lt 2 ]] && { echo "ERROR: --user requires a username"; exit 1; }
            REMOTE_USER="$2"
            USER_MODE_FROM_ARGS=1
            shift 2
            ;;
        --prompt-user) PROMPT_USER=1; USER_MODE_FROM_ARGS=1; shift ;;
        --auth)
            [[ $# -lt 2 ]] && { echo "ERROR: --auth requires a value: password|key"; exit 1; }
            case "$2" in
                password|key) AUTH_MODE="$2" ;;
                *) echo "ERROR: Invalid --auth '$2' (expected: password|key)"; exit 1 ;;
            esac
            AUTH_MODE_FROM_ARGS=1
            shift 2
            ;;
        --prompt-auth)
            PROMPT_AUTH=1
            AUTH_SCOPE_FROM_ARGS=1
            shift
            ;;
        --ssh-key)
            [[ $# -lt 2 ]] && { echo "ERROR: --ssh-key requires a path"; exit 1; }
            SSH_KEY_PATH="$2"
            AUTH_MODE="key"
            AUTH_MODE_FROM_ARGS=1
            shift 2
            ;;
        --hostkey-check)
            [[ $# -lt 2 ]] && { echo "ERROR: --hostkey-check requires a value: accept-new|ask|no"; exit 1; }
            case "$2" in
                accept-new|ask|no) HOSTKEY_CHECK="$2" ;;
                *) echo "ERROR: Invalid --hostkey-check '$2' (expected: accept-new|ask|no)"; exit 1 ;;
            esac
            shift 2
            ;;
        --no-agent)
            DISABLE_SSH_AGENT=1
            DISABLE_SSH_AGENT_FROM_ARGS=1
            shift
            ;;
        --use-agent)
            DISABLE_SSH_AGENT=0
            DISABLE_SSH_AGENT_FROM_ARGS=1
            shift
            ;;
        --only)
            [[ $# -lt 2 ]] && { echo "ERROR: --only requires a host argument"; exit 1; }
            ONLY_HOSTS+=("$2")
            shift 2
            ;;
        --skip-kernel) SKIP_KERNEL=1; shift ;;
        --cleanup-only) CLEANUP_ONLY=1; shift ;;
        --keep-artifacts) KEEP_ARTIFACTS=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) echo "ERROR: Unknown option: $1"; usage; exit 1 ;;
    esac
done

SSH_ARGS=(-o ConnectTimeout=10 -o BatchMode=no)
if [[ -n "${SSH_OPTS:-}" ]]; then
    _old_ifs=$IFS
    IFS=' '
    read -r -a SSH_ARGS <<<"${SSH_OPTS}"
    IFS=$_old_ifs
    unset _old_ifs
fi

mkdir -p "$LOG_DIR"
SSH_KNOWN_HOSTS=${SSH_KNOWN_HOSTS:-"$LOG_DIR/known_hosts_${RUN_ID}"}
if [[ -z "${SSH_OPTS:-}" ]]; then
    case "$HOSTKEY_CHECK" in
        accept-new)
            SSH_ARGS+=(-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$SSH_KNOWN_HOSTS")
            ;;
        ask)
            SSH_ARGS+=(-o StrictHostKeyChecking=ask -o UserKnownHostsFile="$SSH_KNOWN_HOSTS")
            ;;
        no)
            SSH_ARGS+=(-o StrictHostKeyChecking=no)
            ;;
        *)
            echo "ERROR: Invalid HOSTKEY_CHECK='$HOSTKEY_CHECK' (expected: accept-new|ask|no)" >&2
            exit 1
            ;;
    esac
fi
touch "$SSH_KNOWN_HOSTS" 2>/dev/null || true
if [[ "$LOG_CHMOD" == "1" ]] && command -v chmod >/dev/null 2>&1; then
    chmod 600 "$SSH_KNOWN_HOSTS" 2>/dev/null || true
fi

if [[ -z "${SSH_CONTROL_DIR:-}" ]]; then
    SSH_CONTROL_DIR="$LOG_DIR/ssh_mux_${RUN_ID}"
fi
if [[ "$SSH_MUX" == "1" ]]; then
    mkdir -p "$SSH_CONTROL_DIR" 2>/dev/null || true
    if [[ "$LOG_CHMOD" == "1" ]] && command -v chmod >/dev/null 2>&1; then
        chmod 700 "$SSH_CONTROL_DIR" 2>/dev/null || true
    fi
fi

require_cmd() {
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: Missing required command '$cmd'." >&2; exit 1; }
    done
}

read_from_tty_or_stdin() {
    local prompt="$1"
    local __outvar="$2"
    local input=""

    if [[ -r /dev/tty ]]; then
        read -r -p "$prompt" input </dev/tty || input=""
    else
        read -r -p "$prompt" input || input=""
    fi

    input=${input//$'\r'/}
    input=$(echo "$input" | xargs)
    printf -v "$__outvar" '%s' "$input"
}

read_secret_from_tty_or_stdin() {
    local prompt="$1"
    local __outvar="$2"
    local input=""

    if [[ -r /dev/tty ]]; then
        read -r -s -p "$prompt" input </dev/tty || input=""
        echo "" >/dev/tty
    else
        read -r -s -p "$prompt" input || input=""
        echo ""
    fi

    input=${input//$'\r'/}
    printf -v "$__outvar" '%s' "$input"
}

choose_user_mode() {
    local choice=""
    echo ""
    echo "==============================================="
    echo "           SSH USERNAME MODE"
    echo "==============================================="
    echo "1) Use default user: $REMOTE_USER"
    echo "2) Prompt for username for each host"
    read_from_tty_or_stdin "Select [1-2] (default 1): " choice
    case "$choice" in
        2) PROMPT_USER=1 ;;
        ""|1) PROMPT_USER=0 ;;
        *) echo "WARN: invalid selection '$choice' -> defaulting to 1"; PROMPT_USER=0 ;;
    esac
    unset choice
}

choose_auth_mode() {
    local choice=""
    echo ""
    echo "==============================================="
    echo "             SSH AUTH MODE"
    echo "==============================================="
    echo "1) Password (sshpass, prompt per host)"
    echo "2) SSH keys (publickey)"
    read_from_tty_or_stdin "Select [1-2] (default 1): " choice
    case "$choice" in
        2) AUTH_MODE="key" ;;
        ""|1) AUTH_MODE="password" ;;
        *) echo "WARN: invalid selection '$choice' -> defaulting to 1"; AUTH_MODE="password" ;;
    esac
    unset choice

    if [[ "$AUTH_MODE" == "key" && -z "${SSH_KEY_PATH:-}" ]]; then
        local key_in=""
        read_from_tty_or_stdin "Private key path (optional, press Enter to use defaults): " key_in
        if [[ -n "${key_in:-}" ]]; then
            SSH_KEY_PATH="$key_in"
        fi
        unset key_in
    fi

    if [[ "$AUTH_MODE" == "key" && "$DISABLE_SSH_AGENT_USER_SET" != "1" && "$DISABLE_SSH_AGENT_FROM_ARGS" != "1" ]]; then
        local agent_choice=""
        read_from_tty_or_stdin "Force passphrase prompt per host (disable ssh-agent)? [Y/n]: " agent_choice
        case "${agent_choice,,}" in
            n|no) DISABLE_SSH_AGENT=0 ;;
            ""|y|yes) DISABLE_SSH_AGENT=1 ;;
            *) echo "WARN: invalid selection '$agent_choice' -> defaulting to Y"; DISABLE_SSH_AGENT=1 ;;
        esac
        DISABLE_SSH_AGENT_USER_SET=1
        unset agent_choice
    fi
}

choose_auth_scope() {
    local choice=""
    echo ""
    echo "==============================================="
    echo "           SSH AUTH SCOPE"
    echo "==============================================="
    echo "1) Use selected auth mode for all hosts"
    echo "2) Prompt for auth mode for each host"
    read_from_tty_or_stdin "Select [1-2] (default 1): " choice
    case "$choice" in
        2) PROMPT_AUTH=1 ;;
        ""|1) PROMPT_AUTH=0 ;;
        *) echo "WARN: invalid selection '$choice' -> defaulting to 1"; PROMPT_AUTH=0 ;;
    esac
    unset choice
}

apply_auth_mode_to_ssh_args() {
    if [[ "$AUTH_MODE" == "key" ]]; then
        SSH_ARGS+=(
            -o PreferredAuthentications=publickey
            -o PasswordAuthentication=no
            -o KbdInteractiveAuthentication=no
        )
        if [[ -n "${SSH_KEY_PATH:-}" ]]; then
            SSH_ARGS+=(-i "$SSH_KEY_PATH" -o IdentitiesOnly=yes)
        fi
    fi

    if [[ "${DISABLE_SSH_AGENT}" == "1" ]]; then
        SSH_ARGS+=(
            -o IdentityAgent=none
            -o AddKeysToAgent=no
        )
    fi
}

cleanup_remote_artifacts() {
    local log_file="$1"
    local remote_zip_marker="${REMOTE_TMP}/.epm_zip_marker"
    local remote_dir_marker="${REMOTE_EPM_DIR}/.epm_deploy_marker"

    if [[ "$KEEP_ARTIFACTS" == "1" ]]; then
        log_info "KEEP_ARTIFACTS=1, skipping remote cleanup"
        return 0
    fi

    set +e
    run_remote_script >>"$log_file" 2>&1 <<EOF
if [[ -f "$remote_dir_marker" ]]; then
    dir_to_remove=\$(cat "$remote_dir_marker" 2>/dev/null || true)
    if [[ "\$dir_to_remove" == "$REMOTE_EPM_DIR" ]]; then
        rm -rf "$REMOTE_EPM_DIR"
    fi
fi

if [[ -f "$remote_zip_marker" ]]; then
    zip_to_remove=\$(cat "$remote_zip_marker" 2>/dev/null || true)
    case "\$zip_to_remove" in
        "$REMOTE_TMP"/*.zip) rm -f "\$zip_to_remove" ;;
    esac
    rm -f "$remote_zip_marker"
fi
EOF
    set -e
}

parse_epm_status() {
    local output="$1"

    local epmcli_present="unknown"
    local agent_running="unknown"
    local kernel_mode="unknown"

    if echo "$output" | grep -qiE '(/opt/cyberark/epm/bin/epmcli:.*not found|command not found|No such file|epmcli: not found)'; then
        epmcli_present="no"
    elif echo "$output" | grep -qiE 'EPM Agent|Kernel mode:'; then
        epmcli_present="yes"
    fi

    if echo "$output" | grep -qi "EPM Agent is running"; then
        agent_running="yes"
    elif echo "$output" | grep -qi "EPM Agent is not running"; then
        agent_running="no"
    fi

    if echo "$output" | grep -qi "Kernel mode: on"; then
        kernel_mode="on"
    elif echo "$output" | grep -qi "Kernel mode: off"; then
        kernel_mode="off"
    fi

    printf "%s|%s|%s\n" "$epmcli_present" "$agent_running" "$kernel_mode"
}

load_activation_key() {
    local key_file="$1"
    [[ ! -f "$key_file" ]] && { log_error "Activation key file not found: $key_file"; return 1; }
    local key
    key=$(tr -d '\r' <"$key_file" | xargs)
    [[ -z "$key" ]] && { log_error "Activation key file is empty: $key_file"; return 1; }
    echo "$key"
}

sanitize_csv_field() {
    local value="${1-}"
    value=${value//$'\r'/}
    value=${value//$'\n'/ }
    value=${value//,/;}
    value=${value//\"/\'}
    value=${value:0:300}
    echo "$value"
}

run_bg_with_progress() {
    local label="$1"
    local log_file="$2"
    shift 2

    local start_ts
    start_ts=$(date +%s)

    "$@" >>"$log_file" 2>&1 &
    local pid=$!

    if [[ -t 1 ]]; then
        local spin=$'|/-\\'
        local i=0
        while kill -0 "$pid" 2>/dev/null; do
            local now elapsed size
            now=$(date +%s)
            elapsed=$((now - start_ts))
            size=$(wc -c <"$log_file" 2>/dev/null || echo 0)
            printf "\r%s %c (elapsed %ss, log %s bytes)" "$label" "${spin:i%4:1}" "$elapsed" "$size"
            i=$((i + 1))
            sleep 0.2
        done
        wait "$pid"
        local rc=$?
        printf "\r%s %s (exit %s)%s\n" "$label" "done" "$rc" "                           "
        return "$rc"
    fi

    echo "$label"
    wait "$pid"
}

timestamp() {
    date +"%Y-%m-%d %H:%M:%S"
}

log_line() {
    local level="$1"
    shift
    local message="$*"
    local prefix
    prefix="[$(timestamp)][$level]"
    if [[ -n "${HOST-}" ]]; then
        prefix="${prefix}[${HOST}]"
    fi
    local line="${prefix} ${message}"
    echo "$line"
    echo "$line" >>"$MASTER_LOG"
    if [[ -n "${LOG_FILE-}" ]]; then
        echo "$line" >>"$LOG_FILE"
    fi
}

log_info() { log_line "INFO" "$*"; }
log_warn() { log_line "WARN" "$*"; }
log_error() { log_line "ERROR" "$*"; }

set_status_error() {
    local host="$1"
    local code="$2"
    local message="${3-}"
    STATUS_ERROR_CODE["$host"]="$code"
    if [[ -n "$message" ]]; then
        message=${message//$'\r'/}
        message=${message//$'\n'/ }
        STATUS_ERROR_MSG["$host"]="${message:0:200}"
    fi
}

step_begin() {
    local step_label="$1"
    STEP_START_TS=$(date +%s)
    log_info "$step_label started"
}

step_end() {
    local step_label="$1"
    local rc="${2:-0}"
    local end_ts dur
    end_ts=$(date +%s)
    dur=$((end_ts - STEP_START_TS))
    if [[ $rc -eq 0 ]]; then
        log_info "$step_label completed in ${dur}s"
    else
        log_warn "$step_label failed in ${dur}s (rc=$rc)"
    fi
}

should_process_host() {
    local host="$1"
    if [[ ${#ONLY_HOSTS[@]} -eq 0 ]]; then
        return 0
    fi
    for oh in "${ONLY_HOSTS[@]}"; do
        if [[ "$oh" == "$host" ]]; then
            return 0
        fi
    done
    return 1
}

log_banner() {
    echo "==============================================="
    cat <<'EOF'
 $$$$$$\            $$\                            $$$$$$\            $$\       
$$  __$$\           $$ |                          $$  __$$\           $$ |      
$$ /  \__|$$\   $$\ $$$$$$$\   $$$$$$\   $$$$$$\  $$ /  $$ | $$$$$$\  $$ |  $$\ 
$$ |      $$ |  $$ |$$  __$$\ $$  __$$\ $$  __$$\ $$$$$$$$ |$$  __$$\ $$ | $$  |
$$ |      $$ |  $$ |$$ |  $$ |$$$$$$$$ |$$ |  \__|$$  __$$ |$$ |  \__|$$$$$$  / 
$$ |  $$\ $$ |  $$ |$$ |  $$ |$$   ____|$$ |      $$ |  $$ |$$ |      $$  _$$<  
\$$$$$$  |\$$$$$$$ |$$$$$$$  |\$$$$$$$\ $$ |      $$ |  $$ |$$ |      $$ | \$$\ 
 \______/  \____$$ |\_______/  \_______|\__|      \__|  \__|\__|      \__|  \__|
          $$\   $$ |                                                            
          \$$$$$$  |                                                            
           \______/                                                             
EOF
    echo "        CyberArk EPM Deployment Script"
    echo "==============================================="
}

touch "$MASTER_LOG"

[[ ! -f "$SERVERS_FILE" ]] && { log_error "File $SERVERS_FILE not found."; exit 1; }

require_cmd ssh scp grep

declare -A REPORT
# shellcheck disable=SC2034
declare -A REPORT_DETAIL
# shellcheck disable=SC2034
declare -A REPORT_ERROR
declare -A STATUS_EPMCLI_PRESENT
declare -A STATUS_AGENT_RUNNING
declare -A STATUS_KERNEL_MODE
declare -A STATUS_REMOTE_HOSTNAME
declare -A STATUS_OS
declare -A STATUS_KERNEL
declare -A STATUS_EPM_VERSION
declare -A STATUS_OS_ID
declare -A STATUS_OS_VERSION_ID
declare -A STATUS_OS_MAJOR
declare -A STATUS_SOURCE
declare -A STATUS_DETAIL
declare -A STATUS_ERROR_CODE
declare -A STATUS_ERROR_MSG
declare -A STATUS_TIMESTAMP
declare -A SEEN_HOST
HOSTS_ORDER=()
log_banner

echo "host,ssh,remote_hostname,os,os_id,os_version_id,os_major,kernel,epm_version,epmcli_present,agent_running,kernel_mode,source,detail,error_code,error_message,timestamp" >"$EPM_STATUS_CSV"

if [[ "$USER_MODE_FROM_ARGS" != "1" ]]; then
    if [[ -t 0 || -r /dev/tty ]]; then
        choose_user_mode
    fi
fi

if [[ "$AUTH_MODE_FROM_ARGS" != "1" ]]; then
    if [[ -t 0 || -r /dev/tty ]]; then
        choose_auth_mode
    fi
fi

if [[ "$AUTH_SCOPE_FROM_ARGS" != "1" ]]; then
    if [[ -t 0 || -r /dev/tty ]]; then
        choose_auth_scope
    fi
fi

if [[ "$AUTH_MODE" == "key" || "$PROMPT_AUTH" == "1" ]]; then
    if [[ "$DISABLE_SSH_AGENT_USER_SET" != "1" && "$DISABLE_SSH_AGENT_FROM_ARGS" != "1" ]]; then
        DISABLE_SSH_AGENT=1
    fi
fi

if [[ "$PROMPT_AUTH" == "1" && "$DISABLE_SSH_AGENT_USER_SET" != "1" && "$DISABLE_SSH_AGENT_FROM_ARGS" != "1" ]]; then
    if [[ -t 0 || -r /dev/tty ]]; then
        _agent_choice=""
        read_from_tty_or_stdin "When using SSH keys, force passphrase prompt per host (disable ssh-agent)? [Y/n]: " _agent_choice
        case "${_agent_choice,,}" in
            n|no) DISABLE_SSH_AGENT=0 ;;
            ""|y|yes) DISABLE_SSH_AGENT=1 ;;
            *) echo "WARN: invalid selection '$_agent_choice' -> defaulting to Y"; DISABLE_SSH_AGENT=1 ;;
        esac
        DISABLE_SSH_AGENT_USER_SET=1
        unset _agent_choice
    fi
fi

if [[ "$PROMPT_AUTH" != "1" && "$AUTH_MODE" == "password" ]]; then
    require_cmd sshpass
fi

unset SSH_PASS

while IFS=',' read -r HOST_ENTRY _rest <&4 || [[ -n "${HOST_ENTRY:-}" ]]; do
    HOST_ENTRY=$(echo "${HOST_ENTRY:-}" | tr -d '\r' | xargs)
    [[ -z "$HOST_ENTRY" ]] && continue

    HOST_REMOTE_USER="$REMOTE_USER"
    HOST="$HOST_ENTRY"
    if [[ "$HOST_ENTRY" == *"@"* ]]; then
        HOST_REMOTE_USER="${HOST_ENTRY%@*}"
        HOST="${HOST_ENTRY#*@}"
    fi

    if [[ "$PROMPT_USER" == "1" ]]; then
        _input_user=""
        read_from_tty_or_stdin "Remote SSH user for $HOST [$HOST_REMOTE_USER]: " _input_user
        if [[ -n "${_input_user:-}" ]]; then
            HOST_REMOTE_USER="$_input_user"
        fi
        unset _input_user
    fi

    HOST_AUTH_MODE="$AUTH_MODE"
    if [[ "$PROMPT_AUTH" == "1" ]]; then
        _input_auth=""
        read_from_tty_or_stdin "SSH auth for $HOST [$HOST_AUTH_MODE] (password/key): " _input_auth
        case "${_input_auth,,}" in
            "" ) : ;;
            p|pass|password) HOST_AUTH_MODE="password" ;;
            k|key|pubkey|publickey) HOST_AUTH_MODE="key" ;;
            *) echo "WARN: invalid SSH auth '$_input_auth' -> defaulting to $HOST_AUTH_MODE" ;;
        esac
        unset _input_auth
    fi

    should_process_host "$HOST" || continue

    if [[ -z "${SEEN_HOST[$HOST]+x}" ]]; then
        SEEN_HOST["$HOST"]=1
        HOSTS_ORDER+=("$HOST")
    fi

    if [[ "$HOST_AUTH_MODE" == "password" ]]; then
        if ! command -v sshpass >/dev/null 2>&1; then
            log_error "Missing required command 'sshpass' (needed for password auth)."
            REPORT["$HOST"]="FAIL - SSH"
            REPORT_DETAIL["$HOST"]="sshpass_missing"
            REPORT_ERROR["$HOST"]="sshpass_missing"
            set_status_error "$HOST" "SSHPASS_MISSING" "sshpass is required for password auth"
            STATUS_SOURCE["$HOST"]="ssh_check"
            STATUS_TIMESTAMP["$HOST"]="$(timestamp)"
            continue
        fi
        read_secret_from_tty_or_stdin "Enter SSH password for user $HOST_REMOTE_USER on $HOST: " SSH_PASS
    else
        unset SSH_PASS
    fi

    HOST_START_TS=$(date +%s)
    LOG_FILE="$LOG_DIR/${RUN_ID}_${HOST}.log"
    touch "$LOG_FILE"
    if [[ "$LOG_CHMOD" == "1" ]] && command -v chmod >/dev/null 2>&1; then
        chmod 600 "$LOG_FILE" "$MASTER_LOG" "$EPM_STATUS_CSV" 2>/dev/null || true
    fi

    HOST_SSH_ARGS=("${SSH_ARGS[@]}")
    if [[ "$HOST_AUTH_MODE" == "key" ]]; then
        HOST_SSH_ARGS+=(
            -o PreferredAuthentications=publickey
            -o PasswordAuthentication=no
            -o KbdInteractiveAuthentication=no
        )
        if [[ -n "${SSH_KEY_PATH:-}" ]]; then
            HOST_SSH_ARGS+=(-i "$SSH_KEY_PATH" -o IdentitiesOnly=yes)
        fi
        if [[ "${DISABLE_SSH_AGENT}" == "1" ]]; then
            HOST_SSH_ARGS+=(
                -o IdentityAgent=none
                -o AddKeysToAgent=no
            )
        fi
        if [[ "$SSH_MUX" == "1" ]]; then
            HOST_SSH_ARGS+=(
                -o ControlMaster=auto
                -o ControlPersist=300
                -o ControlPath="$SSH_CONTROL_DIR/%C"
            )
        fi
    fi

    echo "-----------------------------------------------"
    echo "Server: $HOST"
    echo "Log: $LOG_FILE"
    echo "-----------------------------------------------"
    log_info "Host processing started"

    run_remote() {
        if [[ "$HOST_AUTH_MODE" == "password" ]]; then
            sshpass -p "$SSH_PASS" ssh "${HOST_SSH_ARGS[@]}" "$HOST_REMOTE_USER@$HOST" "$@" </dev/null
        else
            # shellcheck disable=SC2029
            ssh "${HOST_SSH_ARGS[@]}" "$HOST_REMOTE_USER@$HOST" "$@" </dev/null
        fi
    }

    run_remote_script() {
        if [[ "$HOST_AUTH_MODE" == "password" ]]; then
            sshpass -p "$SSH_PASS" ssh "${HOST_SSH_ARGS[@]}" "$HOST_REMOTE_USER@$HOST" bash -s -- "$@"
        else
            ssh "${HOST_SSH_ARGS[@]}" "$HOST_REMOTE_USER@$HOST" bash -s -- "$@"
        fi
    }

    step_begin "[1/11] SSH connectivity check"
    log_info "Target: ${HOST_REMOTE_USER}@${HOST}"
    log_info "SSH options: ${HOST_SSH_ARGS[*]}"
    set +e
    SSH_CHECK_OUTPUT=$(run_remote "echo SSH_OK" 2>&1)
    SSH_CHECK_STATUS=$?
    set -e
    step_end "[1/11] SSH connectivity check" "$SSH_CHECK_STATUS"
    {
        echo "=== SSH CHECK ==="
        echo "Target: ${HOST_REMOTE_USER}@${HOST}"
        echo "SSH options: ${HOST_SSH_ARGS[*]}"
        echo "$SSH_CHECK_OUTPUT"
        echo "SSH CHECK exit code: $SSH_CHECK_STATUS"
    } >>"$LOG_FILE"

    if [[ $SSH_CHECK_STATUS -ne 0 ]]; then
        log_error "SSH connection failed"
        log_error "Reason: $SSH_CHECK_OUTPUT"
        log_warn "Hint: verify password, connectivity (ping/route), SSH port 22, and allowed auth methods."
        REPORT["$HOST"]="FAIL - SSH"
        REPORT_DETAIL["$HOST"]="${SSH_CHECK_OUTPUT//$'\r'/}"
        REPORT_ERROR["$HOST"]="${SSH_CHECK_OUTPUT//$'\r'/}"
        STATUS_REMOTE_HOSTNAME["$HOST"]="unknown"
        STATUS_OS["$HOST"]="unknown"
        STATUS_KERNEL["$HOST"]="unknown"
        STATUS_EPM_VERSION["$HOST"]="unknown"
        STATUS_EPMCLI_PRESENT["$HOST"]="unknown"
        STATUS_AGENT_RUNNING["$HOST"]="unknown"
        STATUS_KERNEL_MODE["$HOST"]="unknown"
        STATUS_SOURCE["$HOST"]="ssh_check"
        _ssh_detail=${SSH_CHECK_OUTPUT//$'\r'/}
        STATUS_DETAIL["$HOST"]="${_ssh_detail:0:200}"
        unset _ssh_detail
        set_status_error "$HOST" "SSH_FAILED" "$SSH_CHECK_OUTPUT"
        STATUS_TIMESTAMP["$HOST"]="$(timestamp)"
        unset SSH_PASS
        continue
    fi

    step_begin "[2/11] Collect remote system info"
    set +e
    REMOTE_INFO_OUTPUT=$(run_remote_script 2>&1 <<'EOF'
set -e
hn=$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo "")
os=""
os_id=""
os_ver=""
os_major=""
if [[ -f /etc/os-release ]]; then
    . /etc/os-release
    os="${PRETTY_NAME:-}"
    os_id="${ID:-}"
    os_ver="${VERSION_ID:-}"
    os_major="${os_ver%%.*}"
fi
krn=$(uname -r 2>/dev/null || echo "")
epmv=""
if [[ -x /opt/cyberark/epm/bin/epmcli ]]; then
    epmv=$(/opt/cyberark/epm/bin/epmcli --version 2>/dev/null | head -n1 || true)
fi
echo "HOSTNAME=${hn}"
echo "OS=${os}"
echo "OS_ID=${os_id}"
echo "OS_VERSION_ID=${os_ver}"
echo "OS_MAJOR=${os_major}"
echo "KERNEL=${krn}"
echo "EPM_VERSION=${epmv}"
EOF
    )
    REMOTE_INFO_STATUS=$?
    set -e
    step_end "[2/11] Collect remote system info" "$REMOTE_INFO_STATUS"
    echo "=== REMOTE INFO ===" >>"$LOG_FILE"
    echo "$REMOTE_INFO_OUTPUT" >>"$LOG_FILE"
    if [[ $REMOTE_INFO_STATUS -eq 0 ]]; then
        while IFS='=' read -r k v; do
            case "$k" in
                HOSTNAME) STATUS_REMOTE_HOSTNAME["$HOST"]="${v:-unknown}" ;;
                OS) STATUS_OS["$HOST"]="${v:-unknown}" ;;
                OS_ID) STATUS_OS_ID["$HOST"]="${v:-unknown}" ;;
                OS_VERSION_ID) STATUS_OS_VERSION_ID["$HOST"]="${v:-unknown}" ;;
                OS_MAJOR) STATUS_OS_MAJOR["$HOST"]="${v:-unknown}" ;;
                KERNEL) STATUS_KERNEL["$HOST"]="${v:-unknown}" ;;
                EPM_VERSION) STATUS_EPM_VERSION["$HOST"]="${v:-unknown}" ;;
            esac
        done <<<"$REMOTE_INFO_OUTPUT"
    else
        STATUS_REMOTE_HOSTNAME["$HOST"]="unknown"
        STATUS_OS["$HOST"]="unknown"
        STATUS_OS_ID["$HOST"]="unknown"
        STATUS_OS_VERSION_ID["$HOST"]="unknown"
        STATUS_OS_MAJOR["$HOST"]="unknown"
        STATUS_KERNEL["$HOST"]="unknown"
        STATUS_EPM_VERSION["$HOST"]="unknown"
        set_status_error "$HOST" "REMOTE_INFO_FAILED" "$REMOTE_INFO_OUTPUT"
    fi

    os_major="${STATUS_OS_MAJOR[$HOST]-unknown}"
    HOST_LOCAL_ZIP="$LOCAL_ZIP_RHEL8"
    HOST_KEY_FILE="$KEY_FILE_RHEL8"
    if [[ "$os_major" == "7" ]]; then
        HOST_LOCAL_ZIP="$LOCAL_ZIP_RHEL7"
        HOST_KEY_FILE="$KEY_FILE_RHEL7"
    elif [[ "$os_major" == "9" ]]; then
        HOST_LOCAL_ZIP="$LOCAL_ZIP_RHEL9"
        HOST_KEY_FILE="$KEY_FILE_RHEL9"
    fi
    HOST_REMOTE_ZIP_NAME=$(basename "$HOST_LOCAL_ZIP")
    REMOTE_ZIP_NAME="$HOST_REMOTE_ZIP_NAME"

    log_info "Detected OS: ${STATUS_OS[$HOST]-unknown} (id=${STATUS_OS_ID[$HOST]-unknown}, version=${STATUS_OS_VERSION_ID[$HOST]-unknown}, major=${STATUS_OS_MAJOR[$HOST]-unknown})"
    log_info "Selected package: $HOST_LOCAL_ZIP (activation key: $HOST_KEY_FILE)"
    echo "Remote hostname: ${STATUS_REMOTE_HOSTNAME[$HOST]-unknown}"
    echo "OS detected on $HOST: ${STATUS_OS[$HOST]-unknown} (major ${STATUS_OS_MAJOR[$HOST]-unknown})"
    echo "Package to copy: $HOST_LOCAL_ZIP"

    if [[ "$CLEANUP_ONLY" == "1" ]]; then
        log_info "CLEANUP_ONLY=1, running remote cleanup and skipping install steps"
        cleanup_remote_artifacts "$LOG_FILE"
        REPORT["$HOST"]="SUCCESS - cleanup-only"
        REPORT_DETAIL["$HOST"]="cleanup_only"
        STATUS_SOURCE["$HOST"]="cleanup_only"
        STATUS_TIMESTAMP["$HOST"]="$(timestamp)"
        HOST_END_TS=$(date +%s)
        log_info "Host processing completed in $((HOST_END_TS - HOST_START_TS))s (result: ${REPORT[$HOST]})"
        unset SSH_PASS
        continue
    fi

    if [[ "$DRY_RUN" == "1" ]]; then
        log_info "DRY_RUN=1, skipping install steps"
        REPORT["$HOST"]="SUCCESS - dry-run"
        REPORT_DETAIL["$HOST"]="dry_run package=$HOST_LOCAL_ZIP"
        STATUS_SOURCE["$HOST"]="dry_run"
        STATUS_TIMESTAMP["$HOST"]="$(timestamp)"
        HOST_END_TS=$(date +%s)
        log_info "Host processing completed in $((HOST_END_TS - HOST_START_TS))s (result: ${REPORT[$HOST]})"
        unset SSH_PASS
        continue
    fi

    HOST_ACTIVATE_KEY=$(load_activation_key "$HOST_KEY_FILE") || {
        REPORT["$HOST"]="FAIL - activation key"
        REPORT_DETAIL["$HOST"]="activation_key_missing"
        set_status_error "$HOST" "ACTIVATION_KEY_MISSING" "$HOST_KEY_FILE"
        unset SSH_PASS
        continue
    }

    [[ -f "$HOST_LOCAL_ZIP" ]] || {
        log_error "Package not found: $HOST_LOCAL_ZIP"
        REPORT["$HOST"]="FAIL - package"
        REPORT_DETAIL["$HOST"]="package_missing"
        set_status_error "$HOST" "PACKAGE_MISSING" "$HOST_LOCAL_ZIP"
        unset SSH_PASS
        continue
    }

    ZIP_BYTES=$(wc -c <"$HOST_LOCAL_ZIP" 2>/dev/null || echo 0)
    ZIP_KB=$(( (ZIP_BYTES + 1023) / 1024 ))
    TMP_REQUIRED_KB=$(( ZIP_KB * 2 + 51200 ))

    step_begin "[3/11] Remote prereqs check"
    set +e
    PREREQ_OUTPUT=$(run_remote_script "$REMOTE_TMP" "$TMP_REQUIRED_KB" 2>&1 <<'EOF'
tmpdir="$1"
need_kb="$2"

sudo_ok=0
sudo_err=""
if ! sudo -n true 2>/tmp/epm_sudo_check.err; then
    sudo_ok=1
    sudo_err=$(cat /tmp/epm_sudo_check.err 2>/dev/null || true)
fi
rm -f /tmp/epm_sudo_check.err 2>/dev/null || true

avail_kb=$(df -Pk "$tmpdir" 2>/dev/null | awk 'NR==2 {print $4}' || echo "")
if [[ -z "$avail_kb" ]]; then
    avail_kb=0
fi

lock=""
for pidfile in /var/run/yum.pid /var/run/dnf.pid; do
    if [[ -f "$pidfile" ]]; then
        pid=$(cat "$pidfile" 2>/dev/null || true)
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            lock="$pidfile:$pid"
            break
        fi
    fi
done

echo "SUDO_OK=$sudo_ok"
echo "SUDO_ERR=$sudo_err"
echo "TMP_AVAIL_KB=$avail_kb"
echo "TMP_NEED_KB=$need_kb"
echo "PKG_LOCK=$lock"
EOF
    )
    PREREQ_STATUS=$?
    set -e
    step_end "[3/11] Remote prereqs check" "$PREREQ_STATUS"
    echo "=== PREREQS ===" >>"$LOG_FILE"
    echo "$PREREQ_OUTPUT" >>"$LOG_FILE"

    if [[ $PREREQ_STATUS -ne 0 ]]; then
        REPORT["$HOST"]="FAIL - prereqs"
        REPORT_DETAIL["$HOST"]="prereqs_check_failed"
        set_status_error "$HOST" "PREREQS_CHECK_FAILED" "$PREREQ_OUTPUT"
        cleanup_remote_artifacts "$LOG_FILE"
        unset SSH_PASS
        continue
    fi

    sudo_ok=0
    sudo_err=""
    tmp_avail_kb=0
    tmp_need_kb=$TMP_REQUIRED_KB
    pkg_lock=""
    while IFS='=' read -r k v; do
        case "$k" in
            SUDO_OK) sudo_ok="$v" ;;
            SUDO_ERR) sudo_err="$v" ;;
            TMP_AVAIL_KB) tmp_avail_kb="$v" ;;
            TMP_NEED_KB) tmp_need_kb="$v" ;;
            PKG_LOCK) pkg_lock="$v" ;;
        esac
    done <<<"$PREREQ_OUTPUT"

    if [[ "$sudo_ok" != "0" ]]; then
        REPORT["$HOST"]="FAIL - sudo"
        REPORT_DETAIL["$HOST"]="sudo_noninteractive_failed"
        if echo "$sudo_err" | grep -qiE "a password is required"; then
            set_status_error "$HOST" "SUDO_PASSWORD_REQUIRED" "$sudo_err"
        elif echo "$sudo_err" | grep -qiE "not in the sudoers"; then
            set_status_error "$HOST" "SUDO_DENIED" "$sudo_err"
        else
            set_status_error "$HOST" "SUDO_FAILED" "$sudo_err"
        fi
        cleanup_remote_artifacts "$LOG_FILE"
        unset SSH_PASS
        continue
    fi

    if [[ "$pkg_lock" != "" ]]; then
        REPORT["$HOST"]="FAIL - pkg lock"
        REPORT_DETAIL["$HOST"]="pkg_mgr_locked"
        set_status_error "$HOST" "PKG_MGR_LOCKED" "$pkg_lock"
        cleanup_remote_artifacts "$LOG_FILE"
        unset SSH_PASS
        continue
    fi

    if [[ "$tmp_avail_kb" -lt "$tmp_need_kb" ]]; then
        REPORT["$HOST"]="FAIL - /tmp space"
        REPORT_DETAIL["$HOST"]="tmp_no_space"
        set_status_error "$HOST" "TMP_NO_SPACE" "avail_kb=$tmp_avail_kb need_kb=$tmp_need_kb"
        cleanup_remote_artifacts "$LOG_FILE"
        unset SSH_PASS
        continue
    fi

    step_begin "[4/11] Pre-check EPM (epmcli --status)"
    set +e
    PRECHECK_OUTPUT=$(run_remote_script 2>&1 <<'EOF'
sudo /opt/cyberark/epm/bin/epmcli --status
EOF
    )
    PRECHECK_STATUS=$?
    set -e
    step_end "[4/11] Pre-check EPM (epmcli --status)" "$PRECHECK_STATUS"
    {
        echo "=== PRE-CHECK epmcli --status ==="
        echo "$PRECHECK_OUTPUT"
        echo "PRE-CHECK exit code: $PRECHECK_STATUS"
    } >>"$LOG_FILE"

    if [[ $PRECHECK_STATUS -eq 255 ]]; then
        log_error "SSH connection failed during pre-check"
        log_error "Reason: $PRECHECK_OUTPUT"
        REPORT["$HOST"]="FAIL - SSH"
        REPORT_DETAIL["$HOST"]="${PRECHECK_OUTPUT//$'\r'/}"
        REPORT_ERROR["$HOST"]="${PRECHECK_OUTPUT//$'\r'/}"
        STATUS_EPMCLI_PRESENT["$HOST"]="unknown"
        STATUS_AGENT_RUNNING["$HOST"]="unknown"
        STATUS_KERNEL_MODE["$HOST"]="unknown"
        STATUS_SOURCE["$HOST"]="precheck"
        _precheck_detail=${PRECHECK_OUTPUT//$'\r'/}
        STATUS_DETAIL["$HOST"]="${_precheck_detail:0:200}"
        unset _precheck_detail
        set_status_error "$HOST" "SSH_FAILED" "$PRECHECK_OUTPUT"
        STATUS_TIMESTAMP["$HOST"]="$(timestamp)"
        unset SSH_PASS
        continue
    fi

    if [[ $PRECHECK_STATUS -ne 0 ]]; then
        if echo "$PRECHECK_OUTPUT" | grep -qiE '(/opt/cyberark/epm/bin/epmcli:.*not found|command not found|No such file|epmcli: not found)'; then
            set_status_error "$HOST" "EPMCLI_MISSING" "epmcli_not_found"
        elif echo "$PRECHECK_OUTPUT" | grep -qiE "sudo: a password is required"; then
            set_status_error "$HOST" "SUDO_PASSWORD_REQUIRED" "sudo_password_required"
        elif echo "$PRECHECK_OUTPUT" | grep -qiE "not in the sudoers"; then
            set_status_error "$HOST" "SUDO_DENIED" "sudo_denied"
        else
            set_status_error "$HOST" "PRECHECK_FAILED" "precheck_rc=$PRECHECK_STATUS"
        fi
    fi

    IFS='|' read -r _epmcli_present _agent_running _kernel_mode <<<"$(parse_epm_status "$PRECHECK_OUTPUT")"
    STATUS_EPMCLI_PRESENT["$HOST"]="$_epmcli_present"
    STATUS_AGENT_RUNNING["$HOST"]="$_agent_running"
    STATUS_KERNEL_MODE["$HOST"]="$_kernel_mode"
    STATUS_SOURCE["$HOST"]="precheck"
    STATUS_DETAIL["$HOST"]="epmcli_exit=$PRECHECK_STATUS agent_running=$_agent_running kernel_mode=$_kernel_mode"
    STATUS_TIMESTAMP["$HOST"]="$(timestamp)"

    if [[ $PRECHECK_STATUS -eq 0 ]]; then
        AGENT_OK=$(echo "$PRECHECK_OUTPUT" | grep -q "EPM Agent is running"; echo $?)
        KERNEL_OK=$(echo "$PRECHECK_OUTPUT" | grep -q "Kernel mode: on"; echo $?)

        if [[ $AGENT_OK -eq 0 ]]; then
            if [[ $KERNEL_OK -eq 0 ]]; then
                REPORT["$HOST"]="SUCCESS - already active"
                REPORT_DETAIL["$HOST"]="agent=running kernel=on"
                log_info "EPM already active (kernel mode ON) - skipping further commands"
            else
                REPORT["$HOST"]="SUCCESS - already active (kernel off)"
                REPORT_DETAIL["$HOST"]="agent=running kernel=off"
                log_info "EPM already active (kernel mode OFF) - skipping further commands"
            fi
            cleanup_remote_artifacts "$LOG_FILE"
            unset SSH_PASS
            continue
        fi

        REPORT["$HOST"]="INSTALLED - agent not running"
        REPORT_DETAIL["$HOST"]="agent=not_running"
        log_warn "EPM detected but agent NOT running - skipping further commands"
        cleanup_remote_artifacts "$LOG_FILE"
        unset SSH_PASS
        continue
    else
        log_info "EPM is not installed or epmcli is not available; proceeding with installation"
        REPORT_DETAIL["$HOST"]="precheck_exit=$PRECHECK_STATUS"
    fi

    step_begin "[5/11] Copying package"
    SCP_PREFIX=()
    if [[ "$HOST_AUTH_MODE" == "password" ]]; then
        SCP_PREFIX=(sshpass -p "$SSH_PASS")
    fi
    if ! "${SCP_PREFIX[@]}" scp "${HOST_SSH_ARGS[@]}" "$HOST_LOCAL_ZIP" "$HOST_REMOTE_USER@$HOST:$REMOTE_TMP/$REMOTE_ZIP_NAME" >>"$LOG_FILE" 2>&1 </dev/null; then
        REPORT["$HOST"]="FAIL - SCP"
        REPORT_DETAIL["$HOST"]="scp_failed"
        REPORT_ERROR["$HOST"]="scp_failed"
        set_status_error "$HOST" "SCP_FAILED" ""
        cleanup_remote_artifacts "$LOG_FILE"
        unset SSH_PASS
        unset SCP_PREFIX
        continue
    fi
    unset SCP_PREFIX
    step_end "[5/11] Copying package" 0
    run_remote "echo \"$REMOTE_TMP/$REMOTE_ZIP_NAME\" > \"$REMOTE_TMP/.epm_zip_marker\"" >>"$LOG_FILE" 2>&1 || true

    step_begin "[6/11] Preparing remote temp directory"
    run_remote_script "$REMOTE_EPM_DIR" >>"$LOG_FILE" 2>&1 <<'EOF'
mkdir -p "$1"
echo "$1" > "$1/.epm_deploy_marker"
EOF
    step_end "[6/11] Preparing remote temp directory" 0

    step_begin "[7/11] Unzipping package"
    run_remote_script "$REMOTE_EPM_DIR" "$REMOTE_TMP" "$REMOTE_ZIP_NAME" "$PKG_RETRY_COUNT" "$PKG_RETRY_DELAY" >>"$LOG_FILE" 2>&1 <<'EOF'
cd "$1" || exit 1
if ! command -v unzip >/dev/null 2>&1; then
    retries="$4"
    delay="$5"
    attempt=1
    while [[ $attempt -le $retries ]]; do
        echo "Installing unzip (attempt ${attempt}/${retries})..."
        if command -v dnf >/dev/null 2>&1; then
            sudo dnf install -y unzip && break
        else
            sudo yum install -y unzip && break
        fi
        echo "unzip install failed, retrying in ${delay}s..."
        sleep "$delay"
        attempt=$((attempt + 1))
        delay=$((delay * 2))
    done
fi
command -v unzip >/dev/null 2>&1 || { echo "ERROR: unzip not available"; exit 1; }
unzip -o "$2/$3"
EOF
    step_end "[7/11] Unzipping package" 0

    echo "[8/11] Installing RPM..."
    install_rpm_remote() {
        run_remote_script "$REMOTE_EPM_DIR" "$PKG_RETRY_COUNT" "$PKG_RETRY_DELAY" <<'EOF'
cd "$1" || exit 1
retries="$2"
delay="$3"
RPMFILE=$(find . -type f -iname 'epm-RHEL8*.rpm' | head -n1)
[[ -z "$RPMFILE" ]] && { echo "RPM not found"; exit 1; }

attempt=1
while [[ $attempt -le $retries ]]; do
    echo "Installing RPM (attempt ${attempt}/${retries})..."
    if command -v dnf >/dev/null 2>&1; then
        sudo dnf -v install -y "$RPMFILE" && exit 0
    else
        sudo yum -v install -y "$RPMFILE" && exit 0
    fi
    echo "RPM install failed, retrying in ${delay}s..."
    sleep "$delay"
    attempt=$((attempt + 1))
    delay=$((delay * 2))
done

echo "ERROR: RPM installation failed after retries. Rolling back..." >&2
sudo yum remove -y epm-RHEL8*.rpm || true
exit 1
EOF
    }

    if ! run_bg_with_progress "[8/11] Installing RPM (verbose)" "$LOG_FILE" install_rpm_remote; then
        REPORT["$HOST"]="FAIL - yum install"
        REPORT_DETAIL["$HOST"]="rpm_install_failed"
        REPORT_ERROR["$HOST"]="rpm_install_failed"
        set_status_error "$HOST" "RPM_INSTALL_FAILED" ""
        cleanup_remote_artifacts "$LOG_FILE"
        unset SSH_PASS
        continue
    fi

    step_begin "[9/11] Activating EPM"
    set +e
    ACTIVATION_OUTPUT=$(run_remote_script 2>&1 <<EOF
sudo /opt/cyberark/epm/bin/epmcli --activate \
    -c "$REMOTE_EPM_DIR/CyberArkEPMAgentSetupLinux.config" \
    -k "$HOST_ACTIVATE_KEY" || {
    echo "ERROR: Activation failed. Rolling back..." >&2
    sudo yum remove -y epm-RHEL8*.rpm
    exit 1
}
EOF
    )
    ACTIVATION_STATUS=$?
    set -e
    step_end "[9/11] Activating EPM" "$ACTIVATION_STATUS"
    echo "=== ACTIVATION OUTPUT ===" >>"$LOG_FILE"
    echo "$ACTIVATION_OUTPUT" >>"$LOG_FILE"
    if [[ $ACTIVATION_STATUS -ne 0 ]]; then
        REPORT["$HOST"]="FAIL - activation"
        REPORT_DETAIL["$HOST"]="activation_failed"
        REPORT_ERROR["$HOST"]="${ACTIVATION_OUTPUT//$'\r'/}"
        set_status_error "$HOST" "ACTIVATION_FAILED" "$ACTIVATION_OUTPUT"
        cleanup_remote_artifacts "$LOG_FILE"
        unset SSH_PASS
        continue
    fi

    step_begin "[10/11] Checking/Enabling Kernel Mode"
    set +e
    KERNEL_STATUS=$(run_remote_script 2>&1 <<'EOF'
sudo /opt/cyberark/epm/bin/epmcli --status | grep -i "Kernel mode" || true
EOF
    )
    set -e
    echo "$KERNEL_STATUS" >>"$LOG_FILE"

    if echo "$KERNEL_STATUS" | grep -qi "Kernel mode: on"; then
        log_info "Kernel mode already ON"
    elif [[ "$SKIP_KERNEL" == "1" ]]; then
        log_info "SKIP_KERNEL=1, skipping kernel mode enable"
    else
        log_info "Enabling Kernel Mode (sudo su)..."
        if ! run_remote_script >>"$LOG_FILE" 2>&1 <<'EOF'
set -e
sudo su <<'EOSU'
echo "ROOT_CHECK user=$(whoami) pwd=$(pwd)"
/opt/cyberark/epm/bin/epmcli --kernel-mode on
exit
EOSU
EOF
        then
            REPORT["$HOST"]="PARTIAL - kernel mode failed"
            REPORT_DETAIL["$HOST"]="kernel_mode_failed"
            REPORT_ERROR["$HOST"]="kernel_mode_failed"
            set_status_error "$HOST" "KERNEL_MODE_FAILED" ""
            log_warn "Kernel mode activation failed"
        fi
    fi
    step_end "[10/11] Checking/Enabling Kernel Mode" 0

    step_begin "[11/11] Final verification"
    set +e
    FINAL_STATUS=$(run_remote_script 2>&1 <<'EOF'
sudo /opt/cyberark/epm/bin/epmcli --status
EOF
    )
    set -e
    echo "$FINAL_STATUS" >>"$LOG_FILE"
    step_end "[11/11] Final verification" 0

    IFS='|' read -r _epmcli_present _agent_running _kernel_mode <<<"$(parse_epm_status "$FINAL_STATUS")"
    STATUS_EPMCLI_PRESENT["$HOST"]="$_epmcli_present"
    STATUS_AGENT_RUNNING["$HOST"]="$_agent_running"
    STATUS_KERNEL_MODE["$HOST"]="$_kernel_mode"
    STATUS_SOURCE["$HOST"]="final"
    STATUS_DETAIL["$HOST"]="post_install"
    STATUS_TIMESTAMP["$HOST"]="$(timestamp)"

    if echo "$FINAL_STATUS" | grep -q "EPM Agent is running"; then
        if echo "$FINAL_STATUS" | grep -q "Kernel mode: on"; then
            REPORT["$HOST"]="SUCCESS"
            REPORT_DETAIL["$HOST"]="installed agent=running kernel=on"
            log_info "EPM installed successfully"
        else
            REPORT["$HOST"]="PARTIAL - kernel off"
            REPORT_DETAIL["$HOST"]="installed agent=running kernel=off"
            log_warn "EPM installed, but kernel mode OFF"
        fi
    else
        REPORT["$HOST"]="FAIL - post check"
        REPORT_DETAIL["$HOST"]="post_check_failed"
        REPORT_ERROR["$HOST"]="post_check_failed"
        set_status_error "$HOST" "POST_CHECK_FAILED" ""
        log_error "Final verification failed"
    fi

    cleanup_remote_artifacts "$LOG_FILE"
    if [[ "$HOST_AUTH_MODE" == "key" && "$SSH_MUX" == "1" ]]; then
        ssh "${HOST_SSH_ARGS[@]}" -O exit "$HOST_REMOTE_USER@$HOST" </dev/null >/dev/null 2>&1 || true
    fi
    HOST_END_TS=$(date +%s)
    log_info "Host processing completed in $((HOST_END_TS - HOST_START_TS))s (result: ${REPORT[$HOST]})"
    unset SSH_PASS

done 4<"$SERVERS_FILE"

echo ""
echo "==============================================="
echo "              FINAL REPORT"
echo "==============================================="
for H in "${HOSTS_ORDER[@]}"; do
    status="${REPORT[$H]-NOT PROCESSED}"
    printf "%-35s : %s\n" "$H" "$status"
done

echo ""
echo "==============================================="
echo "          EPM STATUS REPORT (CSV)"
echo "==============================================="
for H in "${HOSTS_ORDER[@]}"; do
    ssh_state="ok"
    if [[ "${REPORT[$H]-}" == "FAIL - SSH" ]]; then
        ssh_state="fail"
    fi
    printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n" \
        "$H" \
        "$ssh_state" \
        "$(sanitize_csv_field "${STATUS_REMOTE_HOSTNAME[$H]-unknown}")" \
        "$(sanitize_csv_field "${STATUS_OS[$H]-unknown}")" \
        "$(sanitize_csv_field "${STATUS_OS_ID[$H]-unknown}")" \
        "$(sanitize_csv_field "${STATUS_OS_VERSION_ID[$H]-unknown}")" \
        "$(sanitize_csv_field "${STATUS_OS_MAJOR[$H]-unknown}")" \
        "$(sanitize_csv_field "${STATUS_KERNEL[$H]-unknown}")" \
        "$(sanitize_csv_field "${STATUS_EPM_VERSION[$H]-unknown}")" \
        "${STATUS_EPMCLI_PRESENT[$H]-unknown}" \
        "${STATUS_AGENT_RUNNING[$H]-unknown}" \
        "${STATUS_KERNEL_MODE[$H]-unknown}" \
        "${STATUS_SOURCE[$H]-unknown}" \
        "$(sanitize_csv_field "${STATUS_DETAIL[$H]-}")" \
        "$(sanitize_csv_field "${STATUS_ERROR_CODE[$H]-}")" \
        "$(sanitize_csv_field "${STATUS_ERROR_MSG[$H]-}")" \
        "${STATUS_TIMESTAMP[$H]-$(timestamp)}" >>"$EPM_STATUS_CSV"
done
echo "EPM status CSV: $EPM_STATUS_CSV"
echo "Master log: $MASTER_LOG"

ARCHIVE_FILE=""
if [[ "$COMPRESS_LOGS" == "1" ]]; then
    mkdir -p "$ARCHIVE_DIR"
    if command -v tar >/dev/null 2>&1; then
        status_dir=$(dirname "$EPM_STATUS_CSV")
        status_base=$(basename "$EPM_STATUS_CSV")
        archive_path="$ARCHIVE_DIR/epm_logs_${RUN_ID}.tar.gz"
        (
            shopt -s nullglob
            cd "$LOG_DIR" || exit 1
            files=("${RUN_ID}_"*.log "master_${RUN_ID}.log")
            if [[ "$status_dir" == "$LOG_DIR" && -f "$status_base" ]]; then
                files+=("$status_base")
            elif [[ "$status_dir" != "$LOG_DIR" ]]; then
                echo "[$(timestamp)][WARN] Skipping EPM status CSV in archive (not under LOG_DIR): $EPM_STATUS_CSV" >>"$MASTER_LOG"
            fi
            tar -czf "../$archive_path" "${files[@]}" >>"$MASTER_LOG" 2>&1
        ) || log_warn "Log compression failed"
        ARCHIVE_FILE="$archive_path"
        unset status_dir status_base archive_path
    elif command -v zip >/dev/null 2>&1; then
        archive_path="$ARCHIVE_DIR/epm_logs_${RUN_ID}.zip"
        (
            shopt -s nullglob
            cd "$LOG_DIR" || exit 1
            files=("${RUN_ID}_"*.log "master_${RUN_ID}.log")
            status_dir=$(dirname "$EPM_STATUS_CSV")
            status_base=$(basename "$EPM_STATUS_CSV")
            if [[ "$status_dir" == "$LOG_DIR" && -f "$status_base" ]]; then
                files+=("$status_base")
            fi
            zip -q "../$archive_path" "${files[@]}" >>"$MASTER_LOG" 2>&1
        ) || log_warn "Log compression failed"
        ARCHIVE_FILE="$archive_path"
        unset archive_path status_dir status_base
    else
        log_warn "Compression requested but neither 'tar' nor 'zip' is available"
    fi
fi

if [[ "$ENCRYPT_LOGS" == "1" ]]; then
    if [[ -z "$ARCHIVE_FILE" ]]; then
        log_warn "ENCRYPT_LOGS=1 requested but no archive was created; set COMPRESS_LOGS=1"
    elif command -v openssl >/dev/null 2>&1; then
        read -r -s -p "Enter passphrase to encrypt logs archive: " LOG_ARCHIVE_PASSPHRASE </dev/tty
        echo ""
        enc_out="${ARCHIVE_FILE}.enc"
        if echo -n "$LOG_ARCHIVE_PASSPHRASE" | openssl enc -aes-256-cbc -pbkdf2 -salt -pass stdin -in "$ARCHIVE_FILE" -out "$enc_out" >>"$MASTER_LOG" 2>&1; then
            rm -f "$ARCHIVE_FILE" 2>/dev/null || true
            log_info "Encrypted logs archive created: $enc_out"
        else
            log_warn "Log encryption failed"
        fi
        unset LOG_ARCHIVE_PASSPHRASE enc_out
    else
        log_warn "ENCRYPT_LOGS=1 requested but 'openssl' is not available"
    fi
fi

echo ""
echo "Detailed logs available in: $LOG_DIR/"
