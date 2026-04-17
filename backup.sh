#!/usr/bin/env bash

set -u
set -o pipefail

PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export AWS_PAGER=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF_PATH="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
LOCK_FILE="${TMPDIR:-/tmp}/aws-sync.lock"

DRY_RUN=0
CONFIG_PATH=""
MANIFEST_FILE=""
MARKER_FILE=""
AWS_CONFIG_RUNTIME_FILE=""
PARTIAL_FAILURE=0
PROCESSED_SOURCES=0
SUCCESSFUL_SOURCES=0
FAILED_SOURCES=0
SKIPPED_SOURCES=0
TOTAL_SOURCES=0
MARKER_UPDATED=0
LOG_INITIALIZED=0
RUN_STARTED_AT=0

AWS_BIN=""
PYTHON_BIN=""
AWS_PROFILE=""
AWS_BUCKET=""
AWS_REGION=""
AWS_STORAGE_CLASS=""
AWS_S3_MAX_CONCURRENT_REQUESTS=""
AWS_S3_MAX_QUEUE_SIZE=""
AWS_S3_MULTIPART_THRESHOLD=""
AWS_S3_MULTIPART_CHUNKSIZE=""
AWS_S3_MAX_BANDWIDTH=""
HOST_ID=""
LOG_DIR=""
RUN_LOG_PATH=""
TREE_DEPTH="${AWS_SYNC_TREE_DEPTH:-3}"

CURRENT_SOURCE_LABEL=""
CURRENT_SOURCE_KIND=""
CURRENT_SOURCE_PATH=""
CURRENT_SOURCE_DELETE_REMOTE=""

declare -a DEFAULT_EXCLUDES=()
declare -a CURRENT_SOURCE_EXCLUDES=()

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
  return 0
}

initialize_logging() {
  local latest_log_path=""
  local run_id=""
  local preferred_log_dir=""
  local fallback_log_dir=""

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
    if [ -n "$LOG_DIR" ]; then
      printf '%s [%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "WARN" \
        "Preferred log directory is not writable; falling back to $fallback_log_dir"
    fi
  fi

  [ -n "$LOG_DIR" ] || die "Unable to create a writable log directory."

  run_id="$(date '+%Y%m%dT%H%M%S%z')-$$"
  RUN_LOG_PATH="$LOG_DIR/run-${run_id}.log"

  (
    umask 077
    : > "$RUN_LOG_PATH"
  ) || die "Unable to create run log file: $RUN_LOG_PATH"

  LOG_INITIALIZED=1
  RUN_STARTED_AT="$(date +%s)"
  latest_log_path="$LOG_DIR/latest.log"

  if ln -sfn "$RUN_LOG_PATH" "$latest_log_path" >/dev/null 2>&1; then
    log "INFO" "Updated latest log symlink: $latest_log_path"
  else
    log "WARN" "Unable to update latest log symlink: $latest_log_path"
  fi

  log "INFO" "Run log: $RUN_LOG_PATH"
  log "INFO" "Working directory: $PWD"
  log "INFO" "Config path: $CONFIG_PATH"

  if [ "${AWS_SYNC_TRACE:-0}" = "1" ]; then
    log "WARN" "Shell tracing enabled via AWS_SYNC_TRACE=1."
    set -x
  fi
}

cleanup() {
  local exit_status=$?
  local finished_at=0
  local duration=0

  if [ -n "$MANIFEST_FILE" ] && [ -f "$MANIFEST_FILE" ]; then
    rm -f "$MANIFEST_FILE"
  fi

  if [ -n "$MARKER_FILE" ] && [ -f "$MARKER_FILE" ]; then
    rm -f "$MARKER_FILE"
  fi

  if [ -n "$AWS_CONFIG_RUNTIME_FILE" ] && [ -f "$AWS_CONFIG_RUNTIME_FILE" ]; then
    rm -f "$AWS_CONFIG_RUNTIME_FILE"
  fi

  if [ "$LOG_INITIALIZED" -eq 1 ]; then
    finished_at="$(date +%s)"
    if [ "$RUN_STARTED_AT" -gt 0 ] 2>/dev/null; then
      duration=$((finished_at - RUN_STARTED_AT))
      log "INFO" "Run finished with exit code $exit_status after ${duration}s."
    else
      log "INFO" "Run finished with exit code $exit_status."
    fi
    log "INFO" "Detailed log saved to $RUN_LOG_PATH"
  fi

  return "$exit_status"
}

trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: backup.sh --config /absolute/path/to/backup.yml [--dry-run]

Options:
  --config PATH   Absolute path to the backup YAML config file.
  --dry-run       Print the AWS CLI work that would be performed.
  -h, --help      Show this help text.

Environment:
  AWS_SYNC_LOG_DIR  Override the default log directory.
  AWS_SYNC_TRACE    Set to 1 to enable shell tracing in the log file.
  AWS_SYNC_TREE_DEPTH
                    Maximum directory tree depth to log before each sync.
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

  case "$TREE_DEPTH" in
    ''|*[!0-9]*)
      die "AWS_SYNC_TREE_DEPTH must be a non-negative integer."
      ;;
  esac
}

acquire_lock() {
  if [ "${AWS_SYNC_LOCK_HELD:-0}" = "1" ]; then
    return 0
  fi

  export AWS_SYNC_LOCK_HELD=1
  /usr/bin/lockf -s -t 0 -k -w "$LOCK_FILE" "$SELF_PATH" "$@"
  local status=$?

  if [ "$status" -eq 75 ]; then
    log "WARN" "Another backup run is already in progress."
    exit 2
  fi

  exit "$status"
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
  [ -x /usr/bin/lockf ] || die "lockf is not available on this system."

  AWS_BIN="$(command -v aws 2>/dev/null || true)"
  [ -n "$AWS_BIN" ] || die "AWS CLI not found in PATH. Run ./install.sh first."
  log "INFO" "Using AWS CLI: $("$AWS_BIN" --version 2>&1)"

  PYTHON_BIN="$(find_python)" || die "Homebrew-managed python3 not found. Run ./install.sh first."
  log "INFO" "Using Python: $("$PYTHON_BIN" --version 2>&1) ($PYTHON_BIN)"
}

preflight_profile() {
  local configured_profiles=""

  configured_profiles="$("$AWS_BIN" configure list-profiles 2>/dev/null || true)"
  if [ -n "$AWS_PROFILE" ] && ! printf '%s\n' "$configured_profiles" | grep -Fx "$AWS_PROFILE" >/dev/null 2>&1; then
    die "AWS profile '$AWS_PROFILE' is not configured locally. Available profiles: ${configured_profiles:-none}"
  fi
}

has_aws_s3_overrides() {
  [ -n "$AWS_S3_MAX_CONCURRENT_REQUESTS" ] || \
  [ -n "$AWS_S3_MAX_QUEUE_SIZE" ] || \
  [ -n "$AWS_S3_MULTIPART_THRESHOLD" ] || \
  [ -n "$AWS_S3_MULTIPART_CHUNKSIZE" ] || \
  [ -n "$AWS_S3_MAX_BANDWIDTH" ]
}

apply_aws_s3_setting() {
  local key="$1"
  local value="$2"
  local -a cmd=()

  [ -n "$value" ] || return 0

  cmd=("$AWS_BIN" configure set)

  if [ "$AWS_PROFILE" = "default" ]; then
    cmd+=("default.s3.${key}" "$value")
  else
    cmd+=("s3.${key}" "$value" --profile "$AWS_PROFILE")
  fi

  log "INFO" "Applying AWS S3 transfer setting ${key}=${value}"
  if ! env AWS_CONFIG_FILE="$AWS_CONFIG_RUNTIME_FILE" "${cmd[@]}" >/dev/null 2>&1; then
    die "Unable to apply AWS S3 transfer setting '${key}'."
  fi
}

configure_aws_s3_transfer() {
  local source_config_file=""

  if ! has_aws_s3_overrides; then
    return 0
  fi

  source_config_file="${AWS_CONFIG_FILE:-}"
  if [ -z "$source_config_file" ] && [ -n "${HOME:-}" ]; then
    source_config_file="$HOME/.aws/config"
  fi

  AWS_CONFIG_RUNTIME_FILE="$(mktemp "${TMPDIR:-/tmp}/aws-sync.aws-config.XXXXXX")" || die "Unable to create temporary AWS config."

  if [ -n "$source_config_file" ] && [ -f "$source_config_file" ]; then
    cp "$source_config_file" "$AWS_CONFIG_RUNTIME_FILE" || die "Unable to copy AWS config into temporary overlay."
  fi

  apply_aws_s3_setting "max_concurrent_requests" "$AWS_S3_MAX_CONCURRENT_REQUESTS"
  apply_aws_s3_setting "max_queue_size" "$AWS_S3_MAX_QUEUE_SIZE"
  apply_aws_s3_setting "multipart_threshold" "$AWS_S3_MULTIPART_THRESHOLD"
  apply_aws_s3_setting "multipart_chunksize" "$AWS_S3_MULTIPART_CHUNKSIZE"
  apply_aws_s3_setting "max_bandwidth" "$AWS_S3_MAX_BANDWIDTH"

  export AWS_CONFIG_FILE="$AWS_CONFIG_RUNTIME_FILE"
  log "INFO" "Using temporary AWS config overlay for S3 transfer tuning: $AWS_CONFIG_RUNTIME_FILE"
}

run_logged_command() {
  local description="$1"
  shift
  local start_epoch=0
  local end_epoch=0
  local duration=0
  local status=0

  log "INFO" "$description"
  log "INFO" "Command: $(quote_command "$@")"

  start_epoch="$(date +%s)"
  if [ "$LOG_INITIALIZED" -eq 1 ] && [ -n "$RUN_LOG_PATH" ]; then
    "$@" 2>&1 | tee -a "$RUN_LOG_PATH"
    status=${PIPESTATUS[0]}
  else
    "$@"
    status=$?
  fi
  end_epoch="$(date +%s)"
  duration=$((end_epoch - start_epoch))

  if [ "$status" -eq 0 ]; then
    log "INFO" "Succeeded: $description (exit=$status, duration=${duration}s)"
  else
    log "ERROR" "Failed: $description (exit=$status, duration=${duration}s)"
  fi

  return "$status"
}

log_progress_summary() {
  local completed=0

  completed=$((SUCCESSFUL_SOURCES + FAILED_SOURCES + SKIPPED_SOURCES))
  log "INFO" "Progress: ${completed}/${TOTAL_SOURCES} completed, ${SUCCESSFUL_SOURCES} successful, ${FAILED_SOURCES} failed, ${SKIPPED_SOURCES} skipped."
}

can_list_directory() {
  local path="$1"
  local probe_file=""
  local status=0

  probe_file="$(mktemp "${TMPDIR:-/tmp}/aws-sync.list-probe.XXXXXX")" || return 1
  find "$path" -mindepth 1 -maxdepth 1 -print -quit > "$probe_file" 2>/dev/null
  status=$?
  rm -f "$probe_file"

  return "$status"
}

log_directory_tree() {
  local label="$1"
  local path="$2"
  local entries_file=""
  local errors_file=""
  local entry=""
  local relative=""
  local slashes=""
  local depth=0
  local indent=""
  local name=""
  local find_status=0

  log "INFO" "Directory tree for '$label' (max depth=${TREE_DEPTH}):"
  log "INFO" "."

  if [ "$TREE_DEPTH" -eq 0 ]; then
    return 0
  fi

  entries_file="$(mktemp "${TMPDIR:-/tmp}/aws-sync.tree.entries.XXXXXX")" || {
    log "WARN" "Unable to create a temporary file for directory tree logging."
    return 1
  }
  errors_file="$(mktemp "${TMPDIR:-/tmp}/aws-sync.tree.errors.XXXXXX")" || {
    rm -f "$entries_file"
    log "WARN" "Unable to create a temporary file for directory tree logging."
    return 1
  }

  find "$path" -mindepth 1 -maxdepth "$TREE_DEPTH" -print > "$entries_file" 2> "$errors_file"
  find_status=$?

  if [ -s "$errors_file" ] || [ "$find_status" -ne 0 ]; then
    log "WARN" "Tree view for '$label' is incomplete because one or more subpaths could not be read."
  fi

  LC_ALL=C sort "$entries_file" | while IFS= read -r entry; do
    relative="${entry#$path/}"
    slashes="${relative//[^\/]/}"
    depth=${#slashes}
    indent=""

    while [ "$depth" -gt 0 ]; do
      indent="${indent}  "
      depth=$((depth - 1))
    done

    name="${entry##*/}"
    if [ -d "$entry" ]; then
      name="${name}/"
    fi

    log "INFO" "${indent}- ${name}"
  done

  rm -f "$entries_file" "$errors_file"
  return 0
}

generate_manifest() {
  local start_epoch=0
  local end_epoch=0
  local duration=0
  local parser_stderr=""
  local status=0

  MANIFEST_FILE="$(mktemp "${TMPDIR:-/tmp}/aws-sync.manifest.XXXXXX")" || die "Unable to create manifest file."
  parser_stderr="$(mktemp "${TMPDIR:-/tmp}/aws-sync.parser.stderr.XXXXXX")" || die "Unable to create parser stderr file."
  log "INFO" "Validating config and generating source manifest."
  log "INFO" "Command: $(quote_command "$PYTHON_BIN" "$SCRIPT_DIR/scripts/parse_config.py" --config "$CONFIG_PATH")"

  start_epoch="$(date +%s)"
  "$PYTHON_BIN" "$SCRIPT_DIR/scripts/parse_config.py" --config "$CONFIG_PATH" > "$MANIFEST_FILE" 2> "$parser_stderr"
  status=$?
  end_epoch="$(date +%s)"
  duration=$((end_epoch - start_epoch))

  if [ -s "$parser_stderr" ]; then
    while IFS= read -r line; do
      log "ERROR" "Config parser: $line"
    done < "$parser_stderr"
  fi

  rm -f "$parser_stderr"

  if [ "$status" -ne 0 ]; then
    log "ERROR" "Config validation failed after ${duration}s."
    die "Config validation failed."
  fi

  log "INFO" "Generated source manifest in ${duration}s."
  TOTAL_SOURCES="$(awk -F'\t' '$1=="SOURCE"{count++} END{print count+0}' "$MANIFEST_FILE")"
  log "INFO" "Config includes $TOTAL_SOURCES source(s)."
}

quote_command() {
  local output=""
  local part=""

  for part in "$@"; do
    output="${output}$(printf '%q ' "$part")"
  done

  printf '%s' "${output% }"
}

reset_current_source() {
  CURRENT_SOURCE_LABEL=""
  CURRENT_SOURCE_KIND=""
  CURRENT_SOURCE_PATH=""
  CURRENT_SOURCE_DELETE_REMOTE=""
  CURRENT_SOURCE_EXCLUDES=()
}

validate_manifest_meta() {
  [ -n "$AWS_PROFILE" ] || die "Manifest error: aws.profile is missing."
  [ -n "$AWS_BUCKET" ] || die "Manifest error: aws.bucket is missing."
  [ -n "$AWS_STORAGE_CLASS" ] || die "Manifest error: aws.storage_class is missing."
  [ -n "$HOST_ID" ] || die "Manifest error: runtime.host_id is missing."
}

sync_current_source() {
  local destination_prefix=""
  local destination=""
  local pattern=""
  local source_number=0
  local -a cmd=()

  [ -n "$CURRENT_SOURCE_LABEL" ] || return 0
  validate_manifest_meta

  source_number=$((PROCESSED_SOURCES + 1))
  log "INFO" "Starting source ${source_number}/${TOTAL_SOURCES}: '$CURRENT_SOURCE_LABEL'"
  PROCESSED_SOURCES=$((PROCESSED_SOURCES + 1))

  if [ ! -e "$CURRENT_SOURCE_PATH" ]; then
    log "WARN" "Skipping missing source '$CURRENT_SOURCE_LABEL': $CURRENT_SOURCE_PATH"
    SKIPPED_SOURCES=$((SKIPPED_SOURCES + 1))
    PARTIAL_FAILURE=1
    log_progress_summary
    reset_current_source
    return 0
  fi

  if [ ! -d "$CURRENT_SOURCE_PATH" ]; then
    log "ERROR" "Skipping source '$CURRENT_SOURCE_LABEL' because it is not a directory: $CURRENT_SOURCE_PATH"
    FAILED_SOURCES=$((FAILED_SOURCES + 1))
    PARTIAL_FAILURE=1
    log_progress_summary
    reset_current_source
    return 0
  fi

  if ! can_list_directory "$CURRENT_SOURCE_PATH"; then
    FAILED_SOURCES=$((FAILED_SOURCES + 1))
    PARTIAL_FAILURE=1
    log "ERROR" "Source '$CURRENT_SOURCE_LABEL' cannot be read by the current process: $CURRENT_SOURCE_PATH"
    log "ERROR" "On macOS this usually means the terminal, cron daemon, or launchd job does not have permission to access a protected folder or volume."
    log "ERROR" "Grant Files and Folders access or Full Disk Access for the process that runs this script, then rerun the backup."
    log_progress_summary
    reset_current_source
    return 0
  fi

  if [ "$CURRENT_SOURCE_KIND" = "timemachine_volume" ]; then
    destination_prefix="time-machine"
  else
    destination_prefix="sources"
  fi

  destination="s3://${AWS_BUCKET}/${HOST_ID}/${destination_prefix}/${CURRENT_SOURCE_LABEL}/"

  cmd=("$AWS_BIN")

  if [ -n "$AWS_REGION" ]; then
    cmd+=(--region "$AWS_REGION")
  fi

  cmd+=(--profile "$AWS_PROFILE" s3 sync "$CURRENT_SOURCE_PATH" "$destination" --storage-class "$AWS_STORAGE_CLASS")

  if [ "$CURRENT_SOURCE_DELETE_REMOTE" = "true" ]; then
    cmd+=(--delete)
  fi

  if [ "$CURRENT_SOURCE_KIND" = "path" ]; then
    for pattern in "${DEFAULT_EXCLUDES[@]}"; do
      cmd+=(--exclude "$pattern")
    done
  fi

  for pattern in "${CURRENT_SOURCE_EXCLUDES[@]}"; do
    cmd+=(--exclude "$pattern")
  done

  if [ "$DRY_RUN" -eq 1 ]; then
    cmd+=(--dryrun)
  fi

  log "INFO" "Preparing source '$CURRENT_SOURCE_LABEL' (kind=$CURRENT_SOURCE_KIND, delete_remote=$CURRENT_SOURCE_DELETE_REMOTE)"
  log "INFO" "Source path: $CURRENT_SOURCE_PATH"
  log "INFO" "Destination: $destination"
  log_directory_tree "$CURRENT_SOURCE_LABEL" "$CURRENT_SOURCE_PATH" || true

  if run_logged_command "Syncing source '$CURRENT_SOURCE_LABEL'" "${cmd[@]}"; then
    SUCCESSFUL_SOURCES=$((SUCCESSFUL_SOURCES + 1))
    log "INFO" "Completed source '$CURRENT_SOURCE_LABEL'."
  else
    FAILED_SOURCES=$((FAILED_SOURCES + 1))
    PARTIAL_FAILURE=1
    log "ERROR" "Sync failed for source '$CURRENT_SOURCE_LABEL'. Review the command output above."
  fi

  log_progress_summary

  reset_current_source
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
          aws_storage_class)
            AWS_STORAGE_CLASS="$field2"
            ;;
          aws_s3_max_concurrent_requests)
            AWS_S3_MAX_CONCURRENT_REQUESTS="$field2"
            ;;
          aws_s3_max_queue_size)
            AWS_S3_MAX_QUEUE_SIZE="$field2"
            ;;
          aws_s3_multipart_threshold)
            AWS_S3_MULTIPART_THRESHOLD="$field2"
            ;;
          aws_s3_multipart_chunksize)
            AWS_S3_MULTIPART_CHUNKSIZE="$field2"
            ;;
          aws_s3_max_bandwidth)
            AWS_S3_MAX_BANDWIDTH="$field2"
            ;;
          host_id)
            HOST_ID="$field2"
            ;;
          *)
            die "Unknown manifest meta field: $field1"
            ;;
        esac
        ;;
      DEFAULT_EXCLUDE)
        DEFAULT_EXCLUDES+=("$field1")
        ;;
      SOURCE)
        :
        ;;
      SOURCE_EXCLUDE)
        :
        ;;
      *)
        die "Unknown manifest record type: $record_type"
        ;;
    esac
  done < "$MANIFEST_FILE"

  log "INFO" "Resolved config: profile=$AWS_PROFILE bucket=$AWS_BUCKET host_id=$HOST_ID storage_class=$AWS_STORAGE_CLASS"
  log "INFO" "Default path exclude patterns: ${#DEFAULT_EXCLUDES[@]}"

  if has_aws_s3_overrides; then
    log "INFO" "Configured AWS S3 transfer tuning: max_concurrent_requests=${AWS_S3_MAX_CONCURRENT_REQUESTS:-default} max_queue_size=${AWS_S3_MAX_QUEUE_SIZE:-default} multipart_threshold=${AWS_S3_MULTIPART_THRESHOLD:-default} multipart_chunksize=${AWS_S3_MULTIPART_CHUNKSIZE:-default} max_bandwidth=${AWS_S3_MAX_BANDWIDTH:-default}"
  fi
}

process_manifest_sources() {
  local record_type=""
  local field1=""
  local field2=""
  local field3=""
  local field4=""

  reset_current_source

  while IFS=$'\t' read -r record_type field1 field2 field3 field4; do
    [ -n "$record_type" ] || continue

    case "$record_type" in
      SOURCE)
        sync_current_source
        CURRENT_SOURCE_LABEL="$field1"
        CURRENT_SOURCE_KIND="$field2"
        CURRENT_SOURCE_PATH="$field3"
        CURRENT_SOURCE_DELETE_REMOTE="$field4"
        ;;
      SOURCE_EXCLUDE)
        if [ "$CURRENT_SOURCE_LABEL" != "$field1" ]; then
          die "Manifest error: source exclude is out of order for '$field1'."
        fi
        CURRENT_SOURCE_EXCLUDES+=("$field2")
        ;;
      META|DEFAULT_EXCLUDE)
        :
        ;;
      *)
        die "Unknown manifest record type: $record_type"
        ;;
    esac
  done < "$MANIFEST_FILE"

  sync_current_source
}

write_success_marker() {
  local destination=""
  local generated_at_utc=""
  local -a cmd=()

  if [ "$DRY_RUN" -eq 1 ]; then
    log "INFO" "Dry run completed; success marker was not updated."
    return 0
  fi

  MARKER_FILE="$(mktemp "${TMPDIR:-/tmp}/aws-sync.marker.XXXXXX")" || die "Unable to create success marker."
  generated_at_utc="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  destination="s3://${AWS_BUCKET}/${HOST_ID}/_meta/last-success.json"

  cat > "$MARKER_FILE" <<EOF
{
  "generated_at_utc": "$generated_at_utc",
  "host_id": "$HOST_ID",
  "source_count": $SUCCESSFUL_SOURCES,
  "storage_class": "$AWS_STORAGE_CLASS"
}
EOF

  cmd=("$AWS_BIN")

  if [ -n "$AWS_REGION" ]; then
    cmd+=(--region "$AWS_REGION")
  fi

  cmd+=(--profile "$AWS_PROFILE" s3 cp "$MARKER_FILE" "$destination" --content-type application/json --storage-class "$AWS_STORAGE_CLASS")

  log "INFO" "Updating success marker at $destination"

  if ! run_logged_command "Uploading success marker" "${cmd[@]}"; then
    PARTIAL_FAILURE=1
    log "ERROR" "Failed to update the success marker."
    return 1
  fi

  MARKER_UPDATED=1
  return 0
}

main() {
  parse_args "$@"
  acquire_lock "$@"
  initialize_logging

  log "INFO" "Starting backup run."

  if [ "$DRY_RUN" -eq 1 ]; then
    log "INFO" "Running in dry-run mode."
  fi

  preflight_environment
  generate_manifest
  read_manifest_metadata
  preflight_profile
  configure_aws_s3_transfer
  process_manifest_sources

  if [ "$PROCESSED_SOURCES" -eq 0 ]; then
    die "No sources were parsed from the config."
  fi

  if [ "$PARTIAL_FAILURE" -eq 0 ]; then
    write_success_marker || true
  else
    log "WARN" "Skipping success marker update because one or more sources were skipped or failed."
  fi

  log "INFO" "Final status: total=$TOTAL_SOURCES successful=$SUCCESSFUL_SOURCES failed=$FAILED_SOURCES skipped=$SKIPPED_SOURCES marker_updated=$MARKER_UPDATED dry_run=$DRY_RUN"

  if [ "$PARTIAL_FAILURE" -eq 0 ]; then
    log "INFO" "Backup run completed successfully. Synced $SUCCESSFUL_SOURCES source(s)."
    exit 0
  fi

  log "WARN" "Backup run completed with partial failures. Successful sources: $SUCCESSFUL_SOURCES/$PROCESSED_SOURCES."
  exit 2
}

main "$@"
