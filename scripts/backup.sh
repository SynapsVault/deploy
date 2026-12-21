#!/usr/bin/env bash
#
# backup.sh — Full backup pipeline for the Soroban dApp backend.
#
# Responsibilities:
#   1. Dump the Postgres database via pg_dump (using DATABASE_URL).
#   2. Capture contract state (contract IDs + on-chain state snapshots via Soroban RPC).
#   3. Encrypt the resulting archive with age or gpg (using BACKUP_ENCRYPTION_KEY).
#   4. Upload the encrypted archive to object storage (S3-compatible via the
#      AWS CLI, or Supabase Storage via its REST API) using BACKUP_STORAGE_*
#      credentials.
#   5. Emit a JSON manifest with timestamp, checksum, size, and source metadata.
#   6. Expose a Prometheus textfile metric for backup success/failure and
#      last-success timestamp.
#
# This script is intended to be run from cron / a systemd timer / CI.
# scripts/restore.sh consumes the archives and manifests it produces.
#
# Set BACKUP_OUTPUT_DIR to also keep a local copy of the manifest (and a
# `manifest.json` pointing at the latest run), e.g. for CI artifact upload.
#
# ---------------------------------------------------------------------------
# Component combinations and restorability
# ---------------------------------------------------------------------------
#
# A *full restore* requires BOTH the database dump and the contract snapshot,
# each with a valid SHA-256 digest recorded in the manifest's
# `componentChecksums` block. scripts/validate-archive.py enforces this.
#
# Supported combinations:
#
#   BACKUP_SKIP_DB  BACKUP_SKIP_CONTRACTS  Classification   Full restore?
#   --------------  ---------------------  ---------------  -------------
#   0               0                      full             yes
#   1               0                      partial          no
#   0               1                      partial          no
#   1               1                      partial          no
#
# Partial exports are still permitted (e.g. for ad-hoc contract snapshots),
# but they are explicitly marked in the manifest:
#
#   "backupType": "partial"
#   "restorable": false
#   "missingComponents": ["database"]        (or ["contracts"], or both)
#
# and their `componentChecksums` block contains ONLY the components that were
# actually included, each with a valid SHA-256 digest. Automatic full-restore
# selection (restore.sh / validate-archive.py) skips any manifest whose
# `backupType` is not "full" or whose `restorable` flag is not true.
#
# By default, a partial combination is rejected before any dump, upload or
# success metric is recorded, so operators cannot accidentally publish a
# partial backup as if it were a full one. Set BACKUP_ALLOW_PARTIAL=1 to
# explicitly opt in to producing a marked partial export.
#
# Exit codes:
#   0  success
#   1  generic failure
#   2  configuration error
#   3  dependency missing

set -Eeuo pipefail
umask 077

# ---------------------------------------------------------------------------
# Configuration & defaults
# ---------------------------------------------------------------------------

# Timestamp (UTC) used for artifact naming and manifest.
BACKUP_TIMESTAMP="${BACKUP_TIMESTAMP:-$(date -u +%Y%m%dT%H%M%SZ)}"
BACKUP_DATE_ISO="${BACKUP_DATE_ISO:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"

# Unique run identifier. Every staging/archive/manifest/metrics artifact name
# includes this ID so that two concurrent invocations (even with the same
# BACKUP_TIMESTAMP) can never overwrite each other's files. Collision behavior:
#   - The run ID is derived from the PID plus a random suffix, so collisions are
#     practically impossible; if a collision were ever detected the run aborts
#     with a configuration error rather than reusing an existing artifact.
#   - An execution lock (see acquire_lock) additionally serializes runs that
#     share a lock file, so overlapping runs fail fast instead of racing.
BACKUP_RUN_ID="${BACKUP_RUN_ID:-$(printf '%s-%s' "$$" "$(od -An -N4 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' || date -u +%N)")}"
# Execution lock file. Defaults to a file inside the work directory; set
# BACKUP_LOCK_FILE to a shared path to serialize runs across processes.
# Set to 1 to skip acquiring the execution lock (not recommended).
BACKUP_SKIP_LOCK="${BACKUP_SKIP_LOCK:-0}"
# Required free bytes on the staging filesystem before a dump is created.
# Defaults to 1 GiB; override with BACKUP_REQUIRED_FREE_BYTES.
BACKUP_REQUIRED_FREE_BYTES="${BACKUP_REQUIRED_FREE_BYTES:-1073741824}"
# Set to 1 to skip the preflight free-space check.
BACKUP_SKIP_FREE_SPACE_CHECK="${BACKUP_SKIP_FREE_SPACE_CHECK:-0}"

# Working directory for staging artifacts.
WORK_DIR="${BACKUP_WORK_DIR:-$(mktemp -d -t soroban-backup-XXXXXXXX)}"
BACKUP_LOCK_FILE="${BACKUP_LOCK_FILE:-${WORK_DIR}/.backup.lock}"
# Caller-owned directories may contain unrelated files; preserve them by default.
if [[ -n "${BACKUP_WORK_DIR:-}" ]]; then
  CLEANUP_WORK_DIR="${BACKUP_CLEANUP_WORK_DIR:-0}"
else
  CLEANUP_WORK_DIR="${BACKUP_CLEANUP_WORK_DIR:-1}"
fi

# Artifact naming.
# BACKUP_NAME is validated (see validate_artifact_name) before being used to
# build any local or remote path. The run ID is appended so concurrent runs
# never share archive/manifest names.
BACKUP_NAME="${BACKUP_NAME:-soroban-backup-${BACKUP_TIMESTAMP}}"
ARCHIVE_PATH=""
ENCRYPTED_PATH=""
MANIFEST_PATH=""

# Prometheus textfile collector output and optional Pushgateway endpoint.
PROM_DIR="${PROM_DIR:-/var/lib/node_exporter/textfile_collector}"
PROM_FILE="${PROM_FILE:-${PROM_DIR}/soroban_backup.prom}"
PROM_PUSHGATEWAY_URL="${PROM_PUSHGATEWAY_URL:-}"
PROM_JOB_NAME="${PROM_JOB_NAME:-soroban_backup}"

# Encryption settings.
# BACKUP_ENCRYPTION_KEY may be:
#   - an age identity / recipient string (age1... or AGE-SECRET-KEY-...)
#   - a passphrase (used with gpg symmetric encryption)
#   - a path to a key file
BACKUP_ENCRYPTION_KEY="${BACKUP_ENCRYPTION_KEY:-}"
BACKUP_ENCRYPTION_METHOD="${BACKUP_ENCRYPTION_METHOD:-auto}" # auto|age|gpg|none
# Optional path to an age recipients file containing one or more public
# recipients (one per line, blank lines and '#' comments ignored). When set,
# the archive is encrypted to every recipient in the file so that any one of
# the authorized custodians can decrypt it. Only public recipients belong in
# this file; private identities must never be stored alongside the backup.
BACKUP_AGE_RECIPIENTS_FILE="${BACKUP_AGE_RECIPIENTS_FILE:-}"
# Optional path to an age identity file used only for verification/decryption
# during tests. It is never read by the backup pipeline itself.
BACKUP_AGE_IDENTITY_FILE="${BACKUP_AGE_IDENTITY_FILE:-}"

# Storage settings.
BACKUP_STORAGE_PROVIDER="${BACKUP_STORAGE_PROVIDER:-s3}" # s3|supabase
BACKUP_STORAGE_BUCKET="${BACKUP_STORAGE_BUCKET:-}"
BACKUP_STORAGE_PREFIX="${BACKUP_STORAGE_PREFIX:-backups}"
BACKUP_STORAGE_ENDPOINT="${BACKUP_STORAGE_ENDPOINT:-}"
BACKUP_STORAGE_REGION="${BACKUP_STORAGE_REGION:-us-east-1}"
BACKUP_STORAGE_ACCESS_KEY_ID="${BACKUP_STORAGE_ACCESS_KEY_ID:-}"
BACKUP_STORAGE_SECRET_ACCESS_KEY="${BACKUP_STORAGE_SECRET_ACCESS_KEY:-}"
BACKUP_STORAGE_SESSION_TOKEN="${BACKUP_STORAGE_SESSION_TOKEN:-}"
# Supabase Storage uses the same S3-compatible API but requires a service key.
BACKUP_STORAGE_SUPABASE_URL="${BACKUP_STORAGE_SUPABASE_URL:-}"
BACKUP_STORAGE_SUPABASE_SERVICE_KEY="${BACKUP_STORAGE_SUPABASE_SERVICE_KEY:-}"

# Database settings.
DATABASE_URL="${DATABASE_URL:-}"

# Soroban RPC settings.
SOROBAN_RPC_URL="${SOROBAN_RPC_URL:-}"
SOROBAN_NETWORK_PASSPHRASE="${SOROBAN_NETWORK_PASSPHRASE:-}"
# Comma-separated list of contract IDs to snapshot.
SOROBAN_CONTRACT_IDS="${SOROBAN_CONTRACT_IDS:-}"

# Network deadlines and bounded retry policies.
# Per-attempt deadline (seconds) for a single Soroban RPC request.
BACKUP_RPC_TIMEOUT_SECONDS="${BACKUP_RPC_TIMEOUT_SECONDS:-${SOROBAN_RPC_TIMEOUT:-30}}"
# Maximum number of retries (in addition to the first attempt) for RPC calls.
BACKUP_RPC_MAX_RETRIES="${BACKUP_RPC_MAX_RETRIES:-3}"
# Per-attempt deadline (seconds) for a single object-storage upload.
BACKUP_STORAGE_TIMEOUT_SECONDS="${BACKUP_STORAGE_TIMEOUT_SECONDS:-${BACKUP_UPLOAD_TIMEOUT:-300}}"
# Maximum number of retries (in addition to the first attempt) for uploads.
BACKUP_STORAGE_MAX_RETRIES="${BACKUP_STORAGE_MAX_RETRIES:-3}"
# Base delay (seconds) for exponential backoff between retries.
BACKUP_RETRY_BACKOFF_SECONDS="${BACKUP_RETRY_BACKOFF_SECONDS:-2}"
# Upper bound (seconds) on any single backoff sleep.
BACKUP_RETRY_MAX_BACKOFF_SECONDS="${BACKUP_RETRY_MAX_BACKOFF_SECONDS:-30}"

# Optional: path to a file containing additional contract IDs (one per line).
SOROBAN_CONTRACT_IDS_FILE="${SOROBAN_CONTRACT_IDS_FILE:-}"

# Comma-separated list of critical tables (schema.table or table) whose row
# counts are recorded at backup time so restore.sh can verify them afterwards.
# Example: BACKUP_CRITICAL_TABLES="public.accounts,public.orders"
BACKUP_CRITICAL_TABLES="${BACKUP_CRITICAL_TABLES:-}"
# Optional path to a file with one critical table per line (blank lines and
# lines starting with '#' are ignored). Merged with BACKUP_CRITICAL_TABLES.
BACKUP_CRITICAL_TABLES_FILE="${BACKUP_CRITICAL_TABLES_FILE:-}"

# Retention / behaviour toggles.
BACKUP_SKIP_DB="${BACKUP_SKIP_DB:-0}"
BACKUP_SKIP_CONTRACTS="${BACKUP_SKIP_CONTRACTS:-0}"
BACKUP_SKIP_UPLOAD="${BACKUP_SKIP_UPLOAD:-0}"
BACKUP_SKIP_PRUNE="${BACKUP_SKIP_PRUNE:-0}"
BACKUP_RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-30}"
BACKUP_VERBOSE="${BACKUP_VERBOSE:-0}"
BACKUP_OUTPUT_DIR="${BACKUP_OUTPUT_DIR:-}"

# Partial-export opt-in. When 0 (the default), any combination that omits a
# component required for a full restore is rejected before dumping/uploading.
# When 1, the run proceeds but the manifest is explicitly marked as partial
# and non-restorable so automatic full-restore selection skips it.
BACKUP_ALLOW_PARTIAL="${BACKUP_ALLOW_PARTIAL:-0}"

# Dry-run mode: print the plan (components, destination, retention actions)
# with credentials redacted, then exit without dumping, uploading or deleting.
BACKUP_DRY_RUN="${BACKUP_DRY_RUN:-0}"

# Set by main(); read by the EXIT trap to report failure metrics.
START_TS=""

# JSON array of critical-table row counts captured during the dump (manifest).
CRITICAL_TABLE_COUNTS_JSON="[]"
# Set to a short reason string when a run fails for a specific, reportable
# reason (e.g. "insufficient_space"); surfaced in the failure metric.
FAILURE_REASON=""
# File descriptor held open for the execution lock.
LOCK_FD=""

# Phase status tracking. Upload and retention are tracked independently so a
# pruning failure never masks a successful (recoverable) upload.
# Values: pending | success | failed | skipped
UPLOAD_STATUS="pending"
RETENTION_STATUS="pending"
UPLOAD_ERROR=""
RETENTION_ERROR=""
UPLOADED_SIZE_BYTES="0"

# Component classification, derived by classify_backup_components().
# BACKUP_TYPE is "full" or "partial"; RESTORABLE is "true" or "false".
BACKUP_TYPE="full"
RESTORABLE="true"
MISSING_COMPONENTS_JSON="[]"

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------

log() {
  local level="$1"; shift
  printf '%s [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$*" >&2
}

info()  { log INFO  "$@"; }
warn()  { log WARN  "$@"; }
error() { log ERROR "$@"; }

debug() {
  if [[ "${BACKUP_VERBOSE}" == "1" ]]; then
    log DEBUG "$@"
  fi
}

# Redact a value for display: show only a short prefix and a length hint so
# operators can confirm configuration without leaking credentials.
redact() {
  local value="${1:-}"
  if [[ -z "${value}" ]]; then
    printf '<unset>'
    return 0
  fi
  local len=${#value}
  if [[ "${len}" -le 4 ]]; then
    printf '***'
  else
    printf '%s*** (len=%d)' "${value:0:2}" "${len}"
  fi
}

die() {
  local code="${1:-1}"; shift
  error "$@"
  exit "$code"
}

# ---------------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------------

cleanup() {
  local exit_code=$?
  if [[ "${exit_code}" -ne 0 && -n "${START_TS}" ]]; then
    local end_ts
    end_ts="$(date -u +%s)"
    # If the upload already succeeded, the backup is recoverable even though
    # the run failed later (e.g. during retention cleanup). Report the upload
    # outcome separately so operators know a usable archive exists.
    local overall_success=0
    local err_msg="backup failed with exit code ${exit_code}"
    if [[ "${UPLOAD_STATUS}" == "success" ]]; then
      err_msg="backup failed after successful upload (exit ${exit_code}); retention=${RETENTION_STATUS}"
    fi
    if [[ -n "${FAILURE_REASON}" ]]; then
      err_msg="${err_msg} (reason=${FAILURE_REASON})"
    fi
    emit_metrics "${overall_success}" "$(( end_ts - START_TS ))" \
      "${UPLOADED_SIZE_BYTES}" "$(previous_last_success)" "${err_msg}" || true
    error "Backup failed with exit code ${exit_code}"
  fi
  if [[ -n "${LOCK_FD}" ]]; then
    flock -u "${LOCK_FD}" 2>/dev/null || true
    eval "exec ${LOCK_FD}>&-" 2>/dev/null || true
    LOCK_FD=""
  fi
  if [[ "${CLEANUP_WORK_DIR}" == "1" && -d "${WORK_DIR}" ]]; then
    debug "Cleaning up work directory ${WORK_DIR}"
    rm -rf "${WORK_DIR}" || true
  else
    info "Preserving work directory ${WORK_DIR}"
  fi
  exit "${exit_code}"
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then trap cleanup EXIT; fi

# ---------------------------------------------------------------------------
# Validation helpers
# ---------------------------------------------------------------------------

# Reject artifact names / storage prefixes that could escape the intended
# directory or object namespace. Rejects:
#   - empty values
#   - any '/' (path separators)
#   - '..' or '.' path segments
#   - control characters (including newlines, tabs, NUL)
#   - leading '-' (would be parsed as an option)
# Usage: validate_artifact_name <label> <value> [allow_slash]
validate_artifact_name() {
  local label="$1"
  local value="$2"
  local allow_slash="${3:-0}"

  if [[ -z "${value}" ]]; then
    die 2 "${label} must not be empty"
  fi

  # Control characters (0x00-0x1F, 0x7F).
  if [[ "$value" =~ [[:cntrl:]] ]]; then
    die 2 "${label} contains control characters: $(printf '%q' "${value}")"
  fi

  if [[ "${value}" == -* ]]; then
    die 2 "${label} must not start with '-': $(printf '%q' "${value}")"
  fi

  if [[ "${allow_slash}" != "1" && "${value}" == */* ]]; then
    die 2 "${label} must not contain '/': $(printf '%q' "${value}")"
  fi

  # Reject '.' and '..' segments (also catches '..' anywhere when slashes are
  # disallowed, since the whole value is a single segment).
  local segment
  local IFS='/'
  for segment in ${value}; do
    if [[ "${segment}" == "." || "${segment}" == ".." ]]; then
      die 2 "${label} contains a traversal segment: $(printf '%q' "${value}")"
    fi
  done
  unset IFS

  if [[ "${value}" == *..* && "${allow_slash}" != "1" ]]; then
    die 2 "${label} contains a traversal segment: $(printf '%q' "${value}")"
  fi
}

# Validate all user-controlled names and derive artifact paths.
validate_configuration() {
  validate_artifact_name "BACKUP_NAME" "${BACKUP_NAME}"
  validate_artifact_name "BACKUP_STORAGE_PREFIX" "${BACKUP_STORAGE_PREFIX}" 1
  validate_artifact_name "BACKUP_RUN_ID" "${BACKUP_RUN_ID}"

  ARCHIVE_PATH="${WORK_DIR}/${BACKUP_NAME}-${BACKUP_RUN_ID}.tar.gz"
  ENCRYPTED_PATH="${ARCHIVE_PATH}.enc"
  MANIFEST_PATH="${WORK_DIR}/${BACKUP_NAME}-${BACKUP_RUN_ID}.manifest.json"
}

# ---------------------------------------------------------------------------
# Component combination classification
# ---------------------------------------------------------------------------

# Determine whether the configured skip flags produce a full or partial
# backup. A full restore requires BOTH the database dump and the contract
# snapshot. Sets:
#   BACKUP_TYPE              "full" | "partial"
#   RESTORABLE               "true" | "false"
#   MISSING_COMPONENTS_JSON  JSON array of omitted component names
classify_backup_components() {
  local missing=()
  if [[ "${BACKUP_SKIP_DB}" == "1" ]]; then
    missing+=("database")
  fi
  if [[ "${BACKUP_SKIP_CONTRACTS}" == "1" ]]; then
    missing+=("contracts")
  fi

  if [[ ${#missing[@]} -eq 0 ]]; then
    BACKUP_TYPE="full"
    RESTORABLE="true"
    MISSING_COMPONENTS_JSON="[]"
    return 0
  fi

  BACKUP_TYPE="partial"
  RESTORABLE="false"

  local joined="" item
  for item in "${missing[@]}"; do
    if [[ -n "${joined}" ]]; then
      joined="${joined},"
    fi
    joined="${joined}\"${item}\""
  done
  MISSING_COMPONENTS_JSON="[${joined}]"
}

# Reject component combinations that cannot produce a restorable full backup,
# unless the operator explicitly opted in to a marked partial export. Called
# before any dump, upload or success metric is recorded.
enforce_restorable_combination() {
  classify_backup_components

  if [[ "${BACKUP_TYPE}" == "full" ]]; then
    return 0
  fi

  local missing_desc
  missing_desc="$(printf '%s' "${MISSING_COMPONENTS_JSON}" | tr -d '[]"')"

  if [[ "${BACKUP_ALLOW_PARTIAL}" != "1" ]]; then
    FAILURE_REASON="partial_backup_not_allowed"
    die 2 "Refusing to create a partial backup (missing components: ${missing_desc}). A full restore requires both the database dump and the contract snapshot. Unset BACKUP_SKIP_DB/BACKUP_SKIP_CONTRACTS, or set BACKUP_ALLOW_PARTIAL=1 to explicitly produce a marked, non-restorable partial export."
  fi

  warn "Producing a PARTIAL backup (missing components: ${missing_desc}); the manifest will be marked backupType=partial and restorable=false so automatic full-restore selection skips it"
}

# ---------------------------------------------------------------------------
# Execution lock
# ---------------------------------------------------------------------------

# Acquire an exclusive, non-blocking lock so overlapping runs fail fast rather
# than racing on shared artifact names. Uses flock(1) when available; if flock
# is unavailable the unique run ID still prevents artifact collisions.
acquire_lock() {
  if [[ "${BACKUP_SKIP_LOCK}" == "1" ]]; then
    warn "Execution lock disabled (BACKUP_SKIP_LOCK=1); relying on unique run ID only"
    return 0
  fi

  if ! command -v flock >/dev/null 2>&1; then
    warn "flock not available; relying on unique run ID to avoid artifact collisions"
    return 0
  fi

  mkdir -p "$(dirname "${BACKUP_LOCK_FILE}")"
  exec {LOCK_FD}>"${BACKUP_LOCK_FILE}"
  if ! flock -n "${LOCK_FD}"; then
    eval "exec ${LOCK_FD}>&-" 2>/dev/null || true
    LOCK_FD=""
    FAILURE_REASON="lock_contention"
    die 1 "Another backup run holds the lock ${BACKUP_LOCK_FILE}; aborting to avoid overlap"
  fi
  debug "Acquired execution lock ${BACKUP_LOCK_FILE}"
}

# ---------------------------------------------------------------------------
# Preflight free-space check
# ---------------------------------------------------------------------------

# Fail early if the staging filesystem lacks BACKUP_REQUIRED_FREE_BYTES.
check_free_space() {
  if [[ "${BACKUP_SKIP_FREE_SPACE_CHECK}" == "1" ]]; then
    warn "Preflight free-space check disabled (BACKUP_SKIP_FREE_SPACE_CHECK=1)"
    return 0
  fi

  if ! [[ "${BACKUP_REQUIRED_FREE_BYTES}" =~ ^[0-9]+$ ]]; then
    die 2 "BACKUP_REQUIRED_FREE_BYTES must be a non-negative integer: ${BACKUP_REQUIRED_FREE_BYTES}"
  fi

  mkdir -p "${WORK_DIR}"
  local available
  available="$(df -Pk "${WORK_DIR}" 2>/dev/null | awk 'NR==2 {print $4}')"
  if [[ -z "${available}" ]]; then
    warn "Could not determine free space for ${WORK_DIR}; skipping preflight check"
    return 0
  fi
  # df -Pk reports 1024-byte blocks.
  local available_bytes=$(( available * 1024 ))

  if [[ "${available_bytes}" -lt "${BACKUP_REQUIRED_FREE_BYTES}" ]]; then
    FAILURE_REASON="insufficient_space"
    printf 'backup_staging_free_space_bytes %s\n' "$available_bytes" >&2
    die 1 "Insufficient free space in ${WORK_DIR}: ${available_bytes} bytes available, ${BACKUP_REQUIRED_FREE_BYTES} required (set BACKUP_REQUIRED_FREE_BYTES to adjust)"
  fi
  debug "Free space check passed: ${available_bytes} bytes available, ${BACKUP_REQUIRED_FREE_BYTES} required"
}

# ---------------------------------------------------------------------------
# Dependency checks
# ---------------------------------------------------------------------------

require_cmd() {
  local cmd="$1"
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    die 3 "Required command not found: ${cmd}"
  fi
}

check_dependencies() {
  require_cmd tar
  require_cmd sha256sum
  require_cmd date
  require_cmd mktemp

  if [[ "${BACKUP_SKIP_DB}" != "1" ]]; then
    require_cmd pg_dump
    require_cmd psql
  fi

  if [[ "${BACKUP_SKIP_CONTRACTS}" != "1" ]]; then
    require_cmd curl
  fi

  case "${BACKUP_ENCRYPTION_METHOD}" in
    age)  require_cmd age ;;
    gpg)  require_cmd gpg ;;
    none) warn "Encryption explicitly disabled (BACKUP_ENCRYPTION_METHOD=none)" ;;
    auto)
      # age cannot read a passphrase non-interactively, so it is only chosen
      # for age recipients (age1...), recipient files, or an explicit
      # BACKUP_AGE_RECIPIENTS_FILE; passphrases use gpg.
      if [[ ( "${BACKUP_ENCRYPTION_KEY}" == age1* || -f "${BACKUP_ENCRYPTION_KEY}" \
              || -n "${BACKUP_AGE_RECIPIENTS_FILE}" ) ]] \
          && command -v age >/dev/null 2>&1; then
        BACKUP_ENCRYPTION_METHOD="age"
      elif command -v gpg >/dev/null 2>&1; then
        BACKUP_ENCRYPTION_METHOD="gpg"
      else
        # Never silently fall back to uploading plaintext database dumps.
        die 3 "Neither age nor gpg found; install one or set BACKUP_ENCRYPTION_METHOD=none explicitly"
      fi
      ;;
    *)
      die 2 "Invalid BACKUP_ENCRYPTION_METHOD: ${BACKUP_ENCRYPTION_METHOD}"
      ;;
  esac

  if [[ "${BACKUP_ENCRYPTION_METHOD}" == "age" && -n "${BACKUP_AGE_RECIPIENTS_FILE}" ]]; then
    if [[ ! -f "${BACKUP_AGE_RECIPIENTS_FILE}" ]]; then
      die 2 "BACKUP_AGE_RECIPIENTS_FILE does not exist: ${BACKUP_AGE_RECIPIENTS_FILE}"
    fi
    if ! grep -Eq '^[[:space:]]*age1[0-9a-z]+' "${BACKUP_AGE_RECIPIENTS_FILE}"; then
      die 2 "BACKUP_AGE_RECIPIENTS_FILE contains no age1... recipients"
    fi
  fi

  if [[ "${BACKUP_ENCRYPTION_METHOD}" != "none" && -z "${BACKUP_ENCRYPTION_KEY}" \
      && -z "${BACKUP_AGE_RECIPIENTS_FILE}" ]]; then
    die 2 "BACKUP_ENCRYPTION_KEY or BACKUP_AGE_RECIPIENTS_FILE is required when encryption is enabled"
  fi

  if [[ "${BACKUP_ENCRYPTION_METHOD}" == "age" \
      && "${BACKUP_ENCRYPTION_KEY}" != age1* && ! -f "${BACKUP_ENCRYPTION_KEY}" \
      && -z "${BACKUP_AGE_RECIPIENTS_FILE}" ]]; then
    die 2 "age needs an age1... recipient or a recipients file; use gpg for passphrases"
  fi

  if [[ "${BACKUP_SKIP_UPLOAD}" != "1" ]]; then
    if [[ -z "${BACKUP_STORAGE_BUCKET}" ]]; then
      die 2 "BACKUP_STORAGE_BUCKET is required for upload"
    fi
    case "${BACKUP_STORAGE_PROVIDER}" in
      s3)       require_cmd aws ;;
      supabase) require_cmd curl ;;
      *)        die 2 "Unsupported BACKUP_STORAGE_PROVIDER: ${BACKUP_STORAGE_PROVIDER}" ;;
    esac
  fi
}

# ---------------------------------------------------------------------------
# Prometheus metrics
# ---------------------------------------------------------------------------

# Emit metrics to the textfile collector and/or Prometheus Pushgateway (for CI runs).
emit_metrics() {
  local success="$1"        # 1 or 0
  local duration_seconds="$2"
  local size_bytes="$3"
  local last_success_ts="$4" # unix epoch of last success (0 if unknown)
  local error_message="${5:-}"

  local payload_file="${WORK_DIR}/soroban_backup-${BACKUP_RUN_ID}.prom"
  mkdir -p "${WORK_DIR}"

  # Map phase statuses to numeric gauges: 1=success, 0=failed/skipped/pending.
  local upload_ok=0 retention_ok=0
  [[ "${UPLOAD_STATUS}" == "success" ]] && upload_ok=1
  [[ "${RETENTION_STATUS}" == "success" || "${RETENTION_STATUS}" == "skipped" ]] && retention_ok=1

  {
    printf '# HELP soroban_backup_success Whether the last backup run succeeded (1=success, 0=failure).\n'
    printf '# TYPE soroban_backup_success gauge\n'
    printf 'soroban_backup_success %s\n' "${success}"

    printf '# HELP soroban_backup_upload_success Whether the archive upload succeeded (1=success, 0=failure).\n'
    printf '# TYPE soroban_backup_upload_success gauge\n'
    printf 'soroban_backup_upload_success %s\n' "${upload_ok}"

    printf '# HELP soroban_backup_retention_success Whether retention cleanup succeeded (1=success/skipped, 0=failure).\n'
    printf '# TYPE soroban_backup_retention_success gauge\n'
    printf 'soroban_backup_retention_success %s\n' "${retention_ok}"

    printf '# HELP soroban_backup_upload_status Upload phase status (1=success, 0=failed/skipped/pending).\n'
    printf '# TYPE soroban_backup_upload_status gauge\n'
    printf 'soroban_backup_upload_status{status="%s"} 1\n' "${UPLOAD_STATUS}"

    printf '# HELP soroban_backup_retention_status Retention phase status (1=success, 0=failed/skipped/pending).\n'
    printf '# TYPE soroban_backup_retention_status gauge\n'
    printf 'soroban_backup_retention_status{status="%s"} 1\n' "${RETENTION_STATUS}"

    printf '# HELP soroban_backup_last_success_timestamp_seconds Unix timestamp of the last successful backup.\n'
    printf '# TYPE soroban_backup_last_success_timestamp_seconds gauge\n'
    printf 'soroban_backup_last_success_timestamp_seconds %s\n' "${last_success_ts}"

    printf '# HELP soroban_backup_duration_seconds Duration of the last backup run in seconds.\n'
    printf '# TYPE soroban_backup_duration_seconds gauge\n'
    printf 'soroban_backup_duration_seconds %s\n' "${duration_seconds}"

    printf '# HELP soroban_backup_size_bytes Size of the last backup archive in bytes.\n'
    printf '# TYPE soroban_backup_size_bytes gauge\n'
    printf 'soroban_backup_size_bytes %s\n' "${size_bytes}"

    printf '# HELP soroban_backup_last_run_timestamp_seconds Unix timestamp of the last backup run (success or failure).\n'
    printf '# TYPE soroban_backup_last_run_timestamp_seconds gauge\n'
    printf 'soroban_backup_last_run_timestamp_seconds %s\n' "$(date -u +%s)"

    printf '# HELP soroban_backup_restorable Whether the last produced backup supports a full restore (1=yes, 0=partial).\n'
    printf '# TYPE soroban_backup_restorable gauge\n'
    if [[ "${RESTORABLE}" == "true" ]]; then
      printf 'soroban_backup_restorable 1\n'
    else
      printf 'soroban_backup_restorable 0\n'
    fi

    if [[ -n "${error_message}" ]]; then
      printf '# HELP soroban_backup_last_error_info Information about the last backup error (always 1).\n'
      printf '# TYPE soroban_backup_last_error_info gauge\n'
      local escaped
      escaped="$(printf '%s' "${error_message}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\n/ /g')"
      printf 'soroban_backup_last_error_info{message="%s"} 1\n' "${escaped}"
    fi

    if [[ -n "${UPLOAD_ERROR}" ]]; then
      printf '# HELP soroban_backup_upload_error_info Information about the last upload error (always 1).\n'
      printf '# TYPE soroban_backup_upload_error_info gauge\n'
      local up_escaped
      up_escaped="$(printf '%s' "${UPLOAD_ERROR}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\n/ /g')"
      printf 'soroban_backup_upload_error_info{message="%s"} 1\n' "${up_escaped}"
    fi

    if [[ -n "${RETENTION_ERROR}" ]]; then
      printf '# HELP soroban_backup_retention_error_info Information about the last retention error (always 1).\n'
      printf '# TYPE soroban_backup_retention_error_info gauge\n'
      local ret_escaped
      ret_escaped="$(printf '%s' "${RETENTION_ERROR}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\n/ /g')"
      printf 'soroban_backup_retention_error_info{message="%s"} 1\n' "${ret_escaped}"
    fi
    if [[ -n "${FAILURE_REASON}" ]]; then
      printf '# HELP soroban_backup_failure_reason Whether the last run failed for a specific reason (1=yes).\n'
      printf '# TYPE soroban_backup_failure_reason gauge\n'
      local reason_escaped
      reason_escaped="$(printf '%s' "${FAILURE_REASON}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\n/ /g')"
      printf 'soroban_backup_failure_reason{reason="%s"} 1\n' "${reason_escaped}"
    fi
  } > "${payload_file}"

  if [[ -d "${PROM_DIR}" ]]; then
    local tmp
    tmp="$(mktemp "${PROM_FILE}.XXXXXX")"
    cp -f "${payload_file}" "${tmp}"
    mv -f "${tmp}" "${PROM_FILE}"
    debug "Wrote metrics to ${PROM_FILE}"
  else
    debug "Prometheus textfile directory ${PROM_DIR} does not exist; skipping local textfile write"
  fi

  if [[ -n "${BACKUP_OUTPUT_DIR}" ]]; then
    mkdir -p "${BACKUP_OUTPUT_DIR}"
    cp -f "${payload_file}" "${BACKUP_OUTPUT_DIR}/soroban_back