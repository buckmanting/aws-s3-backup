#!/usr/bin/env bash

set -u
set -o pipefail

PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export AWS_PAGER=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

CONFIG_PATH=""
DRY_RUN=0
MANIFEST_FILE=""
LOG_INITIALIZED=0
LOG_DIR=""
RUN_LOG_PATH=""
STATE_DIR=""
ALERT_MARKER_DIR=""

AWS_BIN=""
PYTHON_BIN=""
AWS_PROFILE=""
AWS_BUCKET=""
AWS_REGION=""
HOST_ID=""
NOTIFY_SNS_TOPIC_ARN=""
NOTIFY_COMMAND=""
NOTIFY_LONG_RUN_HOURS_CSV="12,48,120,168"
NOTIFY_MAX_HOURS_BETWEEN_RUNS="192"
NOTIFY_MAX_HOURS_SINCE_SUCCESS="192"

declare -a NOTIFY_LONG_RUN_HOURS=()

log() {
  local level="$1"
  shift
  local line=""

  line="$(printf '%s [%s] %s' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$level" "$*")"
  printf '%s\n' "$line"

  if [ "$LOG_INITIALIZED" -eq 1 ] && [ -n "$RUN_LOG_PATH" ]; then
    printf '%s\n' "$line" >> "$RUN_LOG_PATH"
  fi
}

die() {
  log "ERROR" "$1"
  exit 1
}

default_log_dir() {
  if [ -n "${AWS_SYNC_LOG_DIR:-}" ]; then
    printf '%s\n' "$AWS_SYNC_LOG_DIR"
    return 0
  fi

  if [ -n "${HOME:-}" ]; then
    printf '%s\n' "$HOME/Library/Logs/aws-sync"
    return 0
  fi

  printf '%s\n' "$SCRIPT_DIR/logs"
}

prepare_log_dir() {
  local candidate="$1"

  mkdir -p "$candidate" >/dev/null 2>&1 || return 1
  [ -d "$candidate" ] || return 1
  [ -w "$candidate" ] || return 1
  printf '%s\n' "$candidate"
}

initialize_logging() {
  local preferred_log_dir=""
  local fallback_log_dir=""
  local latest_log_path=""
  local run_id=""

  [ "$LOG_INITIALIZED" -eq 0 ] || return 0

  preferred_log_dir="$(default_log_dir)"
  fallback_log_dir="$SCRIPT_DIR/logs"

  case "$preferred_log_dir" in
    /*) ;;
    *)
      die "Log directory must be an absolute path: $preferred_log_dir"
      ;;
  esac

  LOG_DIR="$(prepare_log_dir "$preferred_log_dir" || true)"
  if [ -z "$LOG_DIR" ] && [ "$preferred_log_dir" != "$fallback_log_dir" ]; then
    LOG_DIR="$(prepare_log_dir "$fallback_log_dir" || true)"
  fi

  [ -n "$LOG_DIR" ] || die "Unable to create a writable log directory."

  run_id="$(date '+%Y%m%dT%H%M%S%z')-$$"
  RUN_LOG_PATH="$LOG_DIR/healthcheck-${run_id}.log"
  STATE_DIR="$LOG_DIR/state"
  ALERT_MARKER_DIR="$STATE_DIR/alerts"

  (
    umask 077
    : > "$RUN_LOG_PATH"
  ) || die "Unable to create healthcheck log file: $RUN_LOG_PATH"

  mkdir -p "$STATE_DIR" "$ALERT_MARKER_DIR" >/dev/null 2>&1 || die "Unable to create state directory under $LOG_DIR"

  LOG_INITIALIZED=1
  latest_log_path="$LOG_DIR/healthcheck-latest.log"

  if ln -sfn "$RUN_LOG_PATH" "$latest_log_path" >/dev/null 2>&1; then
    log "INFO" "Updated latest healthcheck log symlink: $latest_log_path"
  else
    log "WARN" "Unable to update latest healthcheck log symlink: $latest_log_path"
  fi

  log "INFO" "Healthcheck log: $RUN_LOG_PATH"
  log "INFO" "Config path: $CONFIG_PATH"
}

cleanup() {
  local exit_status=$?

  if [ -n "$MANIFEST_FILE" ] && [ -f "$MANIFEST_FILE" ]; then
    rm -f "$MANIFEST_FILE"
  fi

  if [ "$LOG_INITIALIZED" -eq 1 ]; then
    log "INFO" "Healthcheck finished with exit code $exit_status."
  fi

  return "$exit_status"
}

trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: healthcheck.sh --config /absolute/path/to/backup.yml [--dry-run]

Options:
  --config PATH   Absolute path to the backup YAML config file.
  --dry-run       Log alerts without sending them.
  -h, --help      Show this help text.
EOF
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --config)
        shift
        [ $# -gt 0 ] || die "Missing value for --config."
        CONFIG_PATH="$1"
        ;;
      --dry-run)
        DRY_RUN=1
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown argument: $1"
        ;;
    esac
    shift
  done

  [ -n "$CONFIG_PATH" ] || die "Missing required --config argument."

  case "$CONFIG_PATH" in
    /*) ;;
    *)
      die "Config path must be absolute: $CONFIG_PATH"
      ;;
  esac
}

find_python() {
  local candidate=""

  for candidate in /opt/homebrew/bin/python3 /usr/local/bin/python3 "$(command -v python3 2>/dev/null || true)"; do
    [ -n "$candidate" ] || continue
    [ -x "$candidate" ] || continue

    case "$candidate" in
      /usr/bin/python3|/Applications/Xcode.app/*)
        continue
        ;;
    esac

    printf '%s\n' "$candidate"
    return 0
  done

  return 1
}

preflight_environment() {
  [ -f "$CONFIG_PATH" ] || die "Config file not found: $CONFIG_PATH"
  [ -f "$SCRIPT_DIR/scripts/parse_config.py" ] || die "Config parser not found: $SCRIPT_DIR/scripts/parse_config.py"

  AWS_BIN="$(command -v aws 2>/dev/null || true)"
  [ -n "$AWS_BIN" ] || die "AWS CLI not found in PATH. Run ./install.sh first."
  PYTHON_BIN="$(find_python)" || die "Homebrew-managed python3 not found. Run ./install.sh first."
}

generate_manifest() {
  MANIFEST_FILE="$(mktemp "${TMPDIR:-/tmp}/aws-sync.health.manifest.XXXXXX")" || die "Unable to create manifest file."
  "$PYTHON_BIN" "$SCRIPT_DIR/scripts/parse_config.py" --config "$CONFIG_PATH" > "$MANIFEST_FILE" || die "Config validation failed."
}

parse_long_run_hours() {
  NOTIFY_LONG_RUN_HOURS=()

  if [ -n "$NOTIFY_LONG_RUN_HOURS_CSV" ]; then
    IFS=',' read -r -a NOTIFY_LONG_RUN_HOURS <<< "$NOTIFY_LONG_RUN_HOURS_CSV"
  fi
}

read_manifest_metadata() {
  local record_type=""
  local field1=""
  local field2=""
  local field3=""
  local field4=""

  while IFS=$'\t' read -r record_type field1 field2 field3 field4; do
    [ -n "$record_type" ] || continue

    case "$record_type" in
      META)
        case "$field1" in
          aws_profile)
            AWS_PROFILE="$field2"
            ;;
          aws_bucket)
            AWS_BUCKET="$field2"
            ;;
          aws_region)
            AWS_REGION="$field2"
            ;;
          notifications_sns_topic_arn)
            NOTIFY_SNS_TOPIC_ARN="$field2"
            ;;
          notifications_command)
            NOTIFY_COMMAND="$field2"
            ;;
          notifications_long_run_hours_csv)
            NOTIFY_LONG_RUN_HOURS_CSV="$field2"
            ;;
          notifications_max_hours_between_runs)
            NOTIFY_MAX_HOURS_BETWEEN_RUNS="$field2"
            ;;
          notifications_max_hours_since_success)
            NOTIFY_MAX_HOURS_SINCE_SUCCESS="$field2"
            ;;
          host_id)
            HOST_ID="$field2"
            ;;
        esac
        ;;
    esac
  done < "$MANIFEST_FILE"

  parse_long_run_hours
}

state_get() {
  local path="$1"
  local key="$2"
  local current_key=""
  local current_value=""

  [ -f "$path" ] || return 1

  while IFS=$'\t' read -r current_key current_value; do
    if [ "$current_key" = "$key" ]; then
      printf '%s\n' "$current_value"
      return 0
    fi
  done < "$path"

  return 1
}

has_notification_target() {
  [ -n "$NOTIFY_SNS_TOPIC_ARN" ] || [ -n "$NOTIFY_COMMAND" ]
}

send_sns_notification() {
  local subject="$1"
  local message="$2"
  local -a cmd=()

  [ -n "$NOTIFY_SNS_TOPIC_ARN" ] || return 0

  cmd=("$AWS_BIN")
  if [ -n "$AWS_REGION" ]; then
    cmd+=(--region "$AWS_REGION")
  fi
  cmd+=(--profile "$AWS_PROFILE" sns publish --topic-arn "$NOTIFY_SNS_TOPIC_ARN" --subject "$subject" --message "$message")

  "${cmd[@]}" >/dev/null 2>&1
}

send_command_notification() {
  local event="$1"
  local severity="$2"
  local subject="$3"
  local message="$4"

  [ -n "$NOTIFY_COMMAND" ] || return 0

  env \
    AWS_SYNC_EVENT="$event" \
    AWS_SYNC_SEVERITY="$severity" \
    AWS_SYNC_SUBJECT="$subject" \
    AWS_SYNC_MESSAGE="$message" \
    AWS_SYNC_CONFIG_PATH="$CONFIG_PATH" \
    AWS_SYNC_HOST_ID="$HOST_ID" \
    AWS_SYNC_BUCKET="$AWS_BUCKET" \
    AWS_SYNC_PROFILE="$AWS_PROFILE" \
    "$NOTIFY_COMMAND" "$event" "$severity" "$subject" "$message" >/dev/null 2>&1
}

notify_event() {
  local event="$1"
  local severity="$2"
  local summary="$3"
  local message="$4"
  local subject=""

  has_notification_target || return 0

  subject="aws-sync ${HOST_ID:-unknown}: ${summary}"
  subject="${subject:0:100}"

  if [ "$DRY_RUN" -eq 1 ]; then
    log "INFO" "Dry run: would notify '$subject'"
    log "INFO" "$message"
    return 0
  fi

  if send_sns_notification "$subject" "$message"; then
    log "INFO" "Sent SNS notification: $subject"
  elif [ -n "$NOTIFY_SNS_TOPIC_ARN" ]; then
    log "WARN" "Failed to send SNS notification: $subject"
  fi

  if send_command_notification "$event" "$severity" "$subject" "$message"; then
    log "INFO" "Sent command notification via $NOTIFY_COMMAND: $subject"
  elif [ -n "$NOTIFY_COMMAND" ]; then
    log "WARN" "Failed to send command notification via $NOTIFY_COMMAND: $subject"
  fi
}

alert_marker_path() {
  local marker_name="$1"
  printf '%s/%s.sent\n' "$ALERT_MARKER_DIR" "$marker_name"
}

clear_alert_marker() {
  local marker_name="$1"
  local marker_path=""

  marker_path="$(alert_marker_path "$marker_name")"
  rm -f "$marker_path" >/dev/null 2>&1 || true
}

notify_once() {
  local marker_name="$1"
  local event="$2"
  local severity="$3"
  local summary="$4"
  local message="$5"
  local marker_path=""

  marker_path="$(alert_marker_path "$marker_name")"
  if [ -f "$marker_path" ]; then
    return 0
  fi

  if ! has_notification_target; then
    log "WARN" "Alert condition matched but notifications are not configured: $summary"
    return 0
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    log "INFO" "Dry run: alert condition matched: $summary"
    return 0
  fi

  notify_event "$event" "$severity" "$summary" "$message"
  : > "$marker_path"
}

current_run_paths() {
  printf '%s\n' "$STATE_DIR/current-run.tsv"
}

last_run_path() {
  printf '%s\n' "$STATE_DIR/last-run.tsv"
}

last_success_path() {
  printf '%s\n' "$STATE_DIR/last-success.tsv"
}

check_long_running_run() {
  local current_run_file=""
  local current_status=""
  local run_pid=""
  local started_at_epoch=""
  local threshold_hours=""
  local now=0
  local duration_seconds=0
  local marker_name=""
  local message=""

  current_run_file="$(current_run_paths)"
  if [ ! -f "$current_run_file" ]; then
    for threshold_hours in "${NOTIFY_LONG_RUN_HOURS[@]}"; do
      clear_alert_marker "runtime-${threshold_hours}h"
    done
    return 0
  fi

  current_status="$(state_get "$current_run_file" status 2>/dev/null || true)"
  run_pid="$(state_get "$current_run_file" pid 2>/dev/null || true)"
  started_at_epoch="$(state_get "$current_run_file" started_at_epoch 2>/dev/null || true)"

  if [ "$current_status" != "running" ]; then
    for threshold_hours in "${NOTIFY_LONG_RUN_HOURS[@]}"; do
      clear_alert_marker "runtime-${threshold_hours}h"
    done
    return 0
  fi

  if [ -n "$run_pid" ] && ! kill -0 "$run_pid" >/dev/null 2>&1; then
    log "WARN" "Found stale current-run state for non-running pid $run_pid."
    for threshold_hours in "${NOTIFY_LONG_RUN_HOURS[@]}"; do
      clear_alert_marker "runtime-${threshold_hours}h"
    done
    return 0
  fi

  now="$(date +%s)"
  duration_seconds=$((now - started_at_epoch))

  for threshold_hours in "${NOTIFY_LONG_RUN_HOURS[@]}"; do
    marker_name="runtime-${threshold_hours}h"
    if [ "$duration_seconds" -ge $((threshold_hours * 3600)) ]; then
      message=$(cat <<EOF
Backup run has been active for at least ${threshold_hours} hour(s).

Host: ${HOST_ID:-unknown}
Bucket: ${AWS_BUCKET:-unknown}
Profile: ${AWS_PROFILE:-unknown}
Started epoch: ${started_at_epoch}
Config: ${CONFIG_PATH}
Log: $(state_get "$current_run_file" run_log_path 2>/dev/null || true)
EOF
)
      notify_once "$marker_name" "long_run_${threshold_hours}h" "WARN" "backup running for ${threshold_hours}h" "$message"
    else
      clear_alert_marker "$marker_name"
    fi
  done
}

check_missing_run() {
  local current_run_file=""
  local last_run_file=""
  local last_started_at=""
  local now=0
  local age_seconds=0
  local threshold_seconds=0
  local message=""

  current_run_file="$(current_run_paths)"
  last_run_file="$(last_run_path)"
  threshold_seconds=$((NOTIFY_MAX_HOURS_BETWEEN_RUNS * 3600))

  if [ -f "$current_run_file" ] && [ "$(state_get "$current_run_file" status 2>/dev/null || true)" = "running" ]; then
    clear_alert_marker "missing-run"
    return 0
  fi

  last_started_at="$(state_get "$last_run_file" started_at_epoch 2>/dev/null || true)"
  now="$(date +%s)"

  if [ -z "$last_started_at" ]; then
    message=$(cat <<EOF
No recorded backup run start was found.

Host: ${HOST_ID:-unknown}
Config: ${CONFIG_PATH}
State dir: ${STATE_DIR}
EOF
)
    notify_once "missing-run" "missing_run" "ERROR" "backup has not started recently" "$message"
    return 0
  fi

  age_seconds=$((now - last_started_at))
  if [ "$age_seconds" -ge "$threshold_seconds" ]; then
    message=$(cat <<EOF
No backup run has started within the configured limit.

Host: ${HOST_ID:-unknown}
Bucket: ${AWS_BUCKET:-unknown}
Profile: ${AWS_PROFILE:-unknown}
Last run start epoch: ${last_started_at}
Max hours between runs: ${NOTIFY_MAX_HOURS_BETWEEN_RUNS}
Config: ${CONFIG_PATH}
EOF
)
    notify_once "missing-run" "missing_run" "ERROR" "backup has not started recently" "$message"
  else
    clear_alert_marker "missing-run"
  fi
}

check_stale_success() {
  local success_file=""
  local run_file=""
  local last_success_epoch=""
  local last_run_epoch=""
  local now=0
  local age_seconds=0
  local threshold_seconds=0
  local message=""

  success_file="$(last_success_path)"
  run_file="$(last_run_path)"
  threshold_seconds=$((NOTIFY_MAX_HOURS_SINCE_SUCCESS * 3600))
  last_success_epoch="$(state_get "$success_file" finished_at_epoch 2>/dev/null || true)"
  last_run_epoch="$(state_get "$run_file" started_at_epoch 2>/dev/null || true)"
  now="$(date +%s)"

  if [ -z "$last_success_epoch" ]; then
    if [ -z "$last_run_epoch" ]; then
      clear_alert_marker "stale-success"
      return 0
    fi

    age_seconds=$((now - last_run_epoch))
    if [ "$age_seconds" -lt "$threshold_seconds" ]; then
      clear_alert_marker "stale-success"
      return 0
    fi

    message=$(cat <<EOF
No successful backup run has been recorded yet.

Host: ${HOST_ID:-unknown}
Config: ${CONFIG_PATH}
State dir: ${STATE_DIR}
Last run start epoch: ${last_run_epoch}
Max hours since success: ${NOTIFY_MAX_HOURS_SINCE_SUCCESS}
EOF
)
    notify_once "stale-success" "stale_success" "ERROR" "no recent successful backup" "$message"
    return 0
  fi

  age_seconds=$((now - last_success_epoch))
  if [ "$age_seconds" -ge "$threshold_seconds" ]; then
    message=$(cat <<EOF
No successful backup run has completed within the configured limit.

Host: ${HOST_ID:-unknown}
Bucket: ${AWS_BUCKET:-unknown}
Profile: ${AWS_PROFILE:-unknown}
Last success epoch: ${last_success_epoch}
Max hours since success: ${NOTIFY_MAX_HOURS_SINCE_SUCCESS}
Config: ${CONFIG_PATH}
EOF
)
    notify_once "stale-success" "stale_success" "ERROR" "no recent successful backup" "$message"
  else
    clear_alert_marker "stale-success"
  fi
}

main() {
  parse_args "$@"
  initialize_logging

  if [ "$DRY_RUN" -eq 1 ]; then
    log "INFO" "Running healthcheck in dry-run mode."
  fi

  preflight_environment
  generate_manifest
  read_manifest_metadata

  log "INFO" "Resolved config: profile=$AWS_PROFILE bucket=$AWS_BUCKET host_id=$HOST_ID"

  if ! has_notification_target; then
    log "WARN" "Notifications are not configured; the healthcheck will only log its findings."
  fi

  check_long_running_run
  check_missing_run
  check_stale_success

  log "INFO" "Healthcheck completed."
}

main "$@"
