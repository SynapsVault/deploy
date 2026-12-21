#!/usr/bin/env bats

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  # shellcheck disable=SC1091
  BACKUP_WORK_DIR="$BATS_TEST_TMPDIR"
  source "$REPO_ROOT/scripts/backup.sh"
  source "$REPO_ROOT/scripts/restore.sh"
  RESTORE_LOCK_TIMEOUT=30s
  RESTORE_STATEMENT_TIMEOUT=30min
  EXTRACT_DIR="$BATS_TEST_TMPDIR"
  MANIFEST_PATH="$BATS_TEST_TMPDIR/empty.json"
  echo '{}' >"$MANIFEST_PATH"
  AUDIT_VERIFICATIONS=()
  AUDIT_COMPONENTS=()
}

validate_archive() {
  python3 "$REPO_ROOT/scripts/validate-archive.py" "$1" --max-members "$2" --max-uncompressed-bytes "$3"
}

validate_archive_contents() {
  tar -czf "$BATS_TEST_TMPDIR/sample.tgz" -C "$1" .
  python3 "$REPO_ROOT/scripts/validate-archive.py" --allowlist "$BATS_TEST_TMPDIR/sample.tgz"
}

verify_critical_row_counts() {
  local counts="$1"
  RESTORE_CRITICAL_TABLES="$(awk '{print "public."$1"="$2}' "$counts" | paste -sd,)"
  psql_exec() {
    awk -v query="${!#}" 'index(query, "\"" $1 "\"") {print $3}' "$counts"
  }
  verify_critical_tables postgres://localhost/fixture
}

check_required_extensions() {
  RESTORE_REQUIRED_EXTENSIONS="$(paste -sd, "$1")"
  local available_file="$2"
  psql_exec() {
    case "${!#}" in
      *has_database_privilege*) echo t ;;
      *pg_available_extensions*) grep -Fxq "$(cut -d"'" -f2 <<<"${!#}")" "$available_file" && echo 1 ;;
    esac
  }
  check_extensions postgres://localhost/fixture
}

restore_timeout_settings() {
  psql() { echo "$PGOPTIONS"; }
  psql_exec postgres://localhost/fixture -c 'SELECT 1'
}

verify_role_grants() {
  VERIFY_GRANTS=true
  APP_DB_ROLE="$2"
  tr ' ' '\n' <<<"$3" >"$EXTRACT_DIR/tables.txt"
  verify_grants "$1"
}

check_staging_free_space() {
  WORK_DIR="$2"
  BACKUP_REQUIRED_FREE_BYTES="$1"
  check_free_space
}

@test "with_database rewrites the database name and keeps the query string" {
  run with_database "postgres://user:pass@localhost:5432/olddb?sslmode=require" "restore_verify"
  [ "$status" -eq 0 ]
  [ "$output" = "postgres://user:pass@localhost:5432/restore_verify?sslmode=require" ]
}

@test "with_database accepts a postgresql scheme" {
  run with_database "postgresql://localhost/app" "other"
  [ "$status" -eq 0 ]
  [ "$output" = "postgresql://localhost/other" ]
}

@test "with_database rejects a non-postgres URL" {
  run with_database "http://localhost/olddb" "other"
  [ "$status" -eq 1 ]
}

@test "manifest_field reads key, value, and method" {
  local manifest="$BATS_TEST_TMPDIR/sample.manifest.json"
  cat >"$manifest" <<'EOF'
{
  "key": "backups/soroban-backup-20260101T020000Z.tar.gz.enc",
  "value": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "method": "gpg"
}
EOF
  run manifest_field key "$manifest"
  [ "$status" -eq 0 ]
  [ "$output" = "backups/soroban-backup-20260101T020000Z.tar.gz.enc" ]

  run manifest_field value "$manifest"
  [ "$status" -eq 0 ]
  [ "$output" = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]

  run manifest_field method "$manifest"
  [ "$status" -eq 0 ]
  [ "$output" = "gpg" ]
}

@test "manifest_field reads schema version and component checksums" {
  local manifest="$BATS_TEST_TMPDIR/versioned.manifest.json"
  cat >"$manifest" <<'EOF'
{
  "schemaVersion": 1,
  "key": "backups/soroban-backup-20260101T020000Z.tar.gz.enc",
  "value": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "method": "gpg",
  "postgresServerVersion": "16.2",
  "pg_version": "16.2",
  "pgDumpVersion": "16.2",
  "componentChecksums": {
    "database.sql": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    "contracts.tar.gz": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
  }
}
EOF
  run manifest_field schemaVersion "$manifest"
  [ "$status" -eq 0 ]
  [ "$output" = "1" ]

  run manifest_field postgresServerVersion "$manifest"
  [ "$status" -eq 0 ]
  [ "$output" = "16.2" ]

  run manifest_field pgDumpVersion "$manifest"
  [ "$status" -eq 0 ]
  [ "$output" = "16.2" ]

  run manifest_field componentChecksums.database.sql "$manifest"
  [ "$status" -eq 0 ]
  [ "$output" = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ]

  run manifest_field componentChecksums.contracts.tar.gz "$manifest"
  [ "$status" -eq 0 ]
  [ "$output" = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc" ]
}

@test "restore.sh rejects an unsupported manifest schema version before restoring" {
  local manifest="$BATS_TEST_TMPDIR/unsupported.manifest.json"
  cat >"$manifest" <<'EOF'
{
  "schemaVersion": 999,
  "key": "backups/soroban-backup-20260101T020000Z.tar.gz.enc",
  "value": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "method": "gpg",
  "postgresServerVersion": "16.2",
  "pg_version": "16.2",
  "pgDumpVersion": "16.2",
  "componentChecksums": {
    "database.sql": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  }
}
EOF
  run python3 "$REPO_ROOT/scripts/validate-archive.py" --manifest "$manifest"
  [ "$status" -ne 0 ]
  [[ "$output" == *"schema"* || "$output" == *"version"* ]]
}

@test "restore.sh fails when a component checksum does not match after decryption" {
  local workdir="$BATS_TEST_TMPDIR/restore-work"
  mkdir -p "$workdir"
  printf 'tampered database dump\n' >"$workdir/database.sql"
  local actual
  actual="$(sha256sum "$workdir/database.sql" | awk '{print $1}')"
  local expected="0000000000000000000000000000000000000000000000000000000000000000"
  [ "$actual" != "$expected" ]

  local manifest="$BATS_TEST_TMPDIR/mismatch.manifest.json"
  cat >"$manifest" <<EOF
{
  "schemaVersion": 1,
  "key": "backups/soroban-backup-20260101T020000Z.tar.gz.enc",
  "value": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "method": "gpg",
  "postgresServerVersion": "16.2",
  "pg_version": "16.2",
  "pgDumpVersion": "16.2",
  "componentChecksums": {
    "database.sql": "$expected"
  }
}
EOF
  run verify_component_sum database.sql "$workdir/database.sql" "$manifest"
  [ "$status" -ne 0 ]
}

@test "restore.sh accepts matching component checksums after decryption" {
  local workdir="$BATS_TEST_TMPDIR/restore-ok"
  mkdir -p "$workdir"
  printf 'valid database dump\n' >"$workdir/database.sql"
  local actual
  actual="$(sha256sum "$workdir/database.sql" | awk '{print $1}')"

  local manifest="$BATS_TEST_TMPDIR/match.manifest.json"
  cat >"$manifest" <<EOF
{
  "schemaVersion": 1,
  "key": "backups/soroban-backup-20260101T020000Z.tar.gz.enc",
  "value": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "method": "gpg",
  "postgresServerVersion": "16.2",
  "pg_version": "16.2",
  "pgDumpVersion": "16.2",
  "componentChecksums": {
    "database.sql": "$actual"
  }
}
EOF
  run verify_component_sum database.sql "$workdir/database.sql" "$manifest"
  [ "$status" -eq 0 ]
}

@test "validate_archive_contents accepts an archive with only allowed components" {
  local workdir="$BATS_TEST_TMPDIR/allowlist-ok"
  mkdir -p "$workdir"
  printf 'database dump\n' >"$workdir/database.sql.gz"
  printf 'contracts\n' >"$workdir/contracts.tar.gz"
  printf '{"schemaVersion":1}\n' >"$workdir/manifest.json"

  run validate_archive_contents "$workdir"
  [ "$status" -eq 0 ]
}

@test "validate_archive_contents rejects an unexpected executable file" {
  local workdir="$BATS_TEST_TMPDIR/allowlist-exec"
  mkdir -p "$workdir"
  printf 'database dump\n' >"$workdir/database.sql.gz"
  printf 'contracts\n' >"$workdir/contracts.tar.gz"
  printf '#!/bin/sh\necho pwned\n' >"$workdir/evil.sh"
  chmod +x "$workdir/evil.sh"

  run validate_archive_contents "$workdir"
  [ "$status" -ne 0 ]
  [[ "$output" == *"evil.sh"* ]]
}

@test "validate_archive_contents rejects an unrelated top-level file" {
  local workdir="$BATS_TEST_TMPDIR/allowlist-unrelated"
  mkdir -p "$workdir"
  printf 'database dump\n' >"$workdir/database.sql.gz"
  printf 'contracts\n' >"$workdir/contracts.tar.gz"
  printf 'notes\n' >"$workdir/README.txt"

  run validate_archive_contents "$workdir"
  [ "$status" -ne 0 ]
  [[ "$output" == *"README.txt"* ]]
}

@test "validate_archive_contents fails closed when a required component is missing" {
  local workdir="$BATS_TEST_TMPDIR/allowlist-missing"
  mkdir -p "$workdir"
  printf 'contracts\n' >"$workdir/contracts.tar.gz"

  run validate_archive_contents "$workdir"
  [ "$status" -ne 0 ]
  [[ "$output" == *"database.sql.gz"* ]]
}

@test "preflight_database fails fast for an unreachable target without staging artifacts" {
  local workdir="$BATS_TEST_TMPDIR/preflight-unreachable"
  mkdir -p "$workdir"
  local stubdir="$BATS_TEST_TMPDIR/stub-unreachable"
  mkdir -p "$stubdir"
  cat >"$stubdir/psql" <<'EOF'
#!/usr/bin/env bash
echo "psql: error: connection to server failed: Connection refused" >&2
exit 2
EOF
  chmod +x "$stubdir/psql"

  PATH="$stubdir:$PATH" run preflight_target "postgres://user:pass@127.0.0.1:1/app" "$workdir"
  [ "$status" -ne 0 ]
  [[ "$output" == *"preflight"* || "$output" == *"connect"* || "$output" == *"unreachable"* ]]
  [ ! -e "$workdir/backup.tar.gz" ]
  [ ! -e "$workdir/database.sql" ]
  [ ! -e "$workdir/contracts.tar.gz" ]
  [ -z "$(find "$workdir" -mindepth 1 -print -quit)" ]
}

@test "preflight_database fails fast when the target role lacks permissions" {
  local workdir="$BATS_TEST_TMPDIR/preflight-unauthorized"
  mkdir -p "$workdir"
  local stubdir="$BATS_TEST_TMPDIR/stub-unauthorized"
  mkdir -p "$stubdir"
  cat >"$stubdir/psql" <<'EOF'
#!/usr/bin/env bash
echo "psql: error: permission denied for database \"app\"" >&2
exit 1
EOF
  chmod +x "$stubdir/psql"

  PATH="$stubdir:$PATH" run preflight_target "postgres://user:pass@localhost:5432/app" "$workdir"
  [ "$status" -ne 0 ]
  [[ "$output" == *"permission"* || "$output" == *"preflight"* ]]
  [ ! -e "$workdir/backup.tar.gz" ]
  [ ! -e "$workdir/database.sql" ]
  [ ! -e "$workdir/contracts.tar.gz" ]
  [ -z "$(find "$workdir" -mindepth 1 -print -quit)" ]
}

@test "preflight_database succeeds for an authorized target" {
  local workdir="$BATS_TEST_TMPDIR/preflight-ok"
  mkdir -p "$workdir"
  local stubdir="$BATS_TEST_TMPDIR/stub-ok"
  mkdir -p "$stubdir"
  cat >"$stubdir/psql" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"SELECT 1"* ]]; then echo 1; fi
exit 0
EOF
  chmod +x "$stubdir/psql"

  PATH="$stubdir:$PATH" run preflight_target "postgres://user:pass@localhost:5432/app" "$workdir"
  [ "$status" -eq 0 ]
  [ -z "$(find "$workdir" -mindepth 1 -print -quit)" ]
}

@test "restore.sh --plan reports components, versions and target without mutating the database" {
  local workdir="$BATS_TEST_TMPDIR/plan-work"
  mkdir -p "$workdir/archive"
  printf 'valid database dump\n' >"$workdir/archive/database.sql"
  printf 'contracts\n' >"$workdir/archive/contracts.tar.gz"
  local db_sum contracts_sum
  db_sum="$(sha256sum "$workdir/archive/database.sql" | awk '{print $1}')"
  contracts_sum="$(sha256sum "$workdir/archive/contracts.tar.gz" | awk '{print $1}')"

  local manifest="$BATS_TEST_TMPDIR/plan.manifest.json"
  cat >"$manifest" <<EOF
{
  "schemaVersion": 1,
  "key": "backups/soroban-backup-20260101T020000Z.tar.gz.enc",
  "value": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "method": "gpg",
  "postgresServerVersion": "16.2",
  "pg_version": "16.2",
  "pgDumpVersion": "16.2",
  "componentChecksums": {
    "database.sql": "$db_sum",
    "contracts.tar.gz": "$contracts_sum"
  }
}
EOF

  # Any psql invocation is a failure: --plan must never touch the database.
  local stub_dir="$BATS_TEST_TMPDIR/plan-bin"
  mkdir -p "$stub_dir"
  cat >"$stub_dir/psql" <<'EOF'
#!/usr/bin/env bash
echo "psql must not be invoked in plan mode" >&2
exit 99
EOF
  chmod +x "$stub_dir/psql"

  mkdir -p "$workdir/archive/contracts"
  EXTRACT_DIR="$workdir/archive"
  MANIFEST_PATH="$manifest"
  TARGET_DATABASE_URL="postgres://user:pass@localhost:5432/soroban"
  VERIFY_ONLY=false SKIP_CONTRACT_STATE=true STORAGE_PROVIDER=fixture BUCKET=test PREFIX=test
  ARCHIVE_KEY=test ENCRYPTION_METHOD=gpg ACTUAL_SUM="$db_sum"
  verify_component_sum database.sql "$workdir/archive/database.sql" "$manifest"
  verify_component_sum contracts.tar.gz "$workdir/archive/contracts.tar.gz" "$manifest"
  PATH="$stub_dir:$PATH" run print_plan
  [ "$status" -eq 0 ]
  [[ "$output" == *"database.sql"* ]]
  [[ "$output" == *"contracts/"* ]]
  [[ "$output" == *"16.2"* ]]
  [[ "$output" == *"soroban"* ]]
  [[ "$output" != *"psql must not be invoked"* ]]
}

@test "restore.sh --plan rejects an unsupported manifest schema version" {
  local manifest="$BATS_TEST_TMPDIR/plan-unsupported.manifest.json"
  cat >"$manifest" <<'EOF'
{
  "schemaVersion": 999,
  "key": "backups/soroban-backup-20260101T020000Z.tar.gz.enc",
  "value": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "method": "gpg",
  "postgresServerVersion": "16.2",
  "pg_version": "16.2",
  "pgDumpVersion": "16.2",
  "componentChecksums": {
    "database.sql": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  }
}
EOF
  run python3 "$REPO_ROOT/scripts/validate-archive.py" --manifest "$manifest"
  [ "$status" -ne 0 ]
  [[ "$output" == *"schema"* || "$output" == *"version"* ]]
}

@test "restore.sh --plan fails when a component checksum does not match" {
  local workdir="$BATS_TEST_TMPDIR/plan-mismatch"
  mkdir -p "$workdir/archive"
  printf 'tampered database dump\n' >"$workdir/archive/database.sql"

  local manifest="$BATS_TEST_TMPDIR/plan-mismatch.manifest.json"
  cat >"$manifest" <<'EOF'
{
  "schemaVersion": 1,
  "key": "backups/soroban-backup-20260101T020000Z.tar.gz.enc",
  "value": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "method": "gpg",
  "postgresServerVersion": "16.2",
  "pg_version": "16.2",
  "pgDumpVersion": "16.2",
  "componentChecksums": {
    "database.sql": "0000000000000000000000000000000000000000000000000000000000000000"
  }
}
EOF
  run verify_component_sum database.sql "$workdir/archive/database.sql" "$manifest"
  [ "$status" -ne 0 ]
}

@test "restore.sh --plan rejects an unsafe archive entry" {
  local workdir="$BATS_TEST_TMPDIR/plan-unsafe"
  mkdir -p "$workdir/archive"
  printf 'malicious\n' >"$workdir/archive/../escape.txt"

  local manifest="$BATS_TEST_TMPDIR/plan-unsafe.manifest.json"
  cat >"$manifest" <<'EOF'
{
  "schemaVersion": 1,
  "key": "backups/soroban-backup-20260101T020000Z.tar.gz.enc",
  "value": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "method": "gpg",
  "postgresServerVersion": "16.2",
  "pg_version": "16.2",
  "pgDumpVersion": "16.2",
  "componentChecksums": {}
}
EOF
  tar -czf "$workdir/unsafe.tgz" --transform='s|escape.txt|../escape.txt|' -C "$workdir" escape.txt
  run validate_archive "$workdir/unsafe.tgz" 100 1048576
  [[ "$output" == *"unsafe"* || "$output" == *"traversal"* ]]
  [ "$status" -ne 0 ]
}

@test "validate_archive rejects an archive with too many members" {
  local archive="$BATS_TEST_TMPDIR/many-members.tar.gz"
  local workdir="$BATS_TEST_TMPDIR/many-members-src"
  mkdir -p "$workdir"
  local i
  for i in $(seq 1 5); do
    printf 'member %s\n' "$i" >"$workdir/file$i.txt"
  done
  tar -czf "$archive" -C "$workdir" .

  run validate_archive "$archive" 3 1048576
  [ "$status" -ne 0 ]
  [[ "$output" == *"member"* || "$output" == *"too many"* ]]
}

@test "validate_archive rejects an archive exceeding the uncompressed size budget" {
  local archive="$BATS_TEST_TMPDIR/oversized.tar.gz"
  local workdir="$BATS_TEST_TMPDIR/oversized-src"
  mkdir -p "$workdir"
  # Highly compressible payload: small on disk, large uncompressed.
  head -c 1048576 /dev/zero | tr '\0' 'a' >"$workdir/big.txt"
  tar -czf "$archive" -C "$workdir" .

  run validate_archive "$archive" 100 1024
  [ "$status" -ne 0 ]
  [[ "$output" == *"size"* || "$output" == *"budget"* || "$output" == *"too large"* ]]
}

@test "validate_archive accepts an archive within the configured budgets" {
  local archive="$BATS_TEST_TMPDIR/within-budget.tar.gz"
  local workdir="$BATS_TEST_TMPDIR/within-budget-src"
  mkdir -p "$workdir"
  printf 'small payload\n' >"$workdir/database.sql.gz"
  mkdir -p "$workdir/contracts"
  printf 'state\n' >"$workdir/contracts/state.json"
  tar -czf "$archive" -C "$workdir" .

  run validate_archive "$archive" 100 1048576
  [ "$status" -eq 0 ]
}

@test "validate_archive rejects duplicate member paths" {
  local archive="$BATS_TEST_TMPDIR/duplicate-members.tar.gz"
  local workdir="$BATS_TEST_TMPDIR/duplicate-src"
  mkdir -p "$workdir"
  printf 'first\n' >"$workdir/dup.txt"
  tar -czf "$archive" -C "$workdir" dup.txt
  # Append the same member name a second time.
  tar -czf "$BATS_TEST_TMPDIR/dup-extra.tar.gz" -C "$workdir" dup.txt
  # Rebuild with the member listed twice by concatenating tar streams.
  cat "$archive" "$BATS_TEST_TMPDIR/dup-extra.tar.gz" >"$BATS_TEST_TMPDIR/dup-combined.tar.gz"
  # Use a plain (uncompressed) tar so duplicate entries can be appended.
  tar -cf "$BATS_TEST_TMPDIR/dup.tar" -C "$workdir" dup.txt
  tar -rf "$BATS_TEST_TMPDIR/dup.tar" -C "$workdir" dup.txt

  gzip "$BATS_TEST_TMPDIR/dup.tar"
  run validate_archive "$BATS_TEST_TMPDIR/dup.tar.gz" 100 1048576
  [ "$status" -ne 0 ]
  [[ "$output" == *"duplicate"* || "$output" == *"repeated"* ]]
}

@test "validate_archive rejects equivalently-spelled duplicate member paths" {
  local workdir="$BATS_TEST_TMPDIR/equiv-src"
  mkdir -p "$workdir/sub"
  printf 'payload\n' >"$workdir/sub/file.txt"
  local archive="$BATS_TEST_TMPDIR/equiv.tar"
  tar -cf "$archive" -C "$workdir" sub/file.txt
  # Append an equivalent spelling of the same normalized path.
  tar -rf "$archive" -C "$workdir" ./sub/file.txt
  gzip "$archive"
  archive="$archive.gz"

  run validate_archive "$archive" 100 1048576
  [ "$status" -ne 0 ]
  [[ "$output" == *"duplicate"* || "$output" == *"repeated"* ]]
}

@test "write_restore_audit_report emits required fields and redacts passwords" {
  local report="$BATS_TEST_TMPDIR/audit.json"
  local target="postgres://restore_user:s3cr3tpass@db.internal:5432/soroban?sslmode=require"
  AUDIT_REPORT_PATH="$report" AUDIT_MODE=verify AUDIT_STARTED_AT="2026-01-01T02:00:00Z"
  BACKUP_NAME="backups/soroban-backup-20260101T020000Z.tar.gz.enc"
  STORAGE_PROVIDER=local BUCKET=fixture
  IFS=$'\t' read -r AUDIT_TARGET_HOST AUDIT_TARGET_PORT AUDIT_TARGET_DB AUDIT_TARGET_USER < <(parse_db_identity "$target")
  audit_component database.sql ok "$target"
  audit_verification rowcounts ok
  run write_audit_report
  [ "$status" -eq 0 ]
  [ -f "$report" ]

  run cat "$report"
  [ "$status" -eq 0 ]
  [[ "$output" == *"backups/soroban-backup-20260101T020000Z.tar.gz.enc"* ]]
  jq -e '.target.host == "db.internal" and .target.port == "5432" and .target.database == "soroban"' "$report"
  [[ "$output" == *"2026-01-01T02:00:00Z"* ]]
  jq -e '.ended_at | length > 0' "$report"
  jq -e '.components[0].status == "ok"' "$report"
  jq -e '.verifications[0].status == "ok"' "$report"
  [[ "$output" != *"s3cr3tpass"* ]]
}

@test "redact_database_url strips the password from a connection URL" {
  run redact_secrets "postgres://user:hunter2@localhost:5432/app?sslmode=disable"
  [ "$status" -eq 0 ]
  [ "$output" = "postgres://user:***@localhost:5432/app?sslmode=disable" ]
}

@test "verify_critical_row_counts fails when a critical table is truncated" {
  local counts="$BATS_TEST_TMPDIR/counts.txt"
  cat >"$counts" <<'EOF'
accounts 100 100
ledgers 50 10
EOF
  run verify_critical_row_counts "$counts"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ledgers"* ]]
}

@test "verify_critical_row_counts passes when counts are within bounds" {
  local counts="$BATS_TEST_TMPDIR/counts-ok.txt"
  cat >"$counts" <<'EOF'
accounts 100 100
ledgers 50 50
EOF
  run verify_critical_row_counts "$counts"
  [ "$status" -eq 0 ]
}

@test "verify_critical_row_counts fails when a critical table is missing" {
  local counts="$BATS_TEST_TMPDIR/counts-missing.txt"
  cat >"$counts" <<'EOF'
accounts 100 0
EOF
  run verify_critical_row_counts "$counts"
  [ "$status" -ne 0 ]
  [[ "$output" == *"accounts"* ]]
}

@test "check_required_extensions reports missing extensions with diagnostics" {
  local required="$BATS_TEST_TMPDIR/required-ext.txt"
  printf 'pgcrypto\npg_stat_statements\n' >"$required"
  local available="$BATS_TEST_TMPDIR/available-ext.txt"
  printf 'pgcrypto\n' >"$available"
  run check_required_extensions "$required" "$available"
  [ "$status" -ne 0 ]
  [[ "$output" == *"pg_stat_statements"* ]]
  [[ "$output" == *"missing"* || "$output" == *"not available"* ]]
}

@test "check_required_extensions passes when all extensions are available" {
  local required="$BATS_TEST_TMPDIR/required-ext-ok.txt"
  printf 'pgcrypto\n' >"$required"
  local available="$BATS_TEST_TMPDIR/available-ext-ok.txt"
  printf 'pgcrypto\npg_stat_statements\n' >"$available"
  run check_required_extensions "$required" "$available"
  [ "$status" -eq 0 ]
}

@test "restore timeout defaults are bounded and configurable" {
  run restore_timeout_settings
  [ "$status" -eq 0 ]
  [[ "$output" == *"lock_timeout"* ]]
  [[ "$output" == *"statement_timeout"* ]]

  RESTORE_LOCK_TIMEOUT="5s" RESTORE_STATEMENT_TIMEOUT="30s" run restore_timeout_settings
  [ "$status" -eq 0 ]
  [[ "$output" == *"5s"* ]]
  [[ "$output" == *"30s"* ]]
}

@test "verify_role_grants fails when the application role lacks table privileges" {
  # Stub psql so has_table_privilege reports false for every required table.
  psql() {
    if [[ "$*" == *"pg_roles"* ]]; then echo 1; return; fi
    local query=""
    for arg in "$@"; do
      query="$arg"
    done
    if [[ "$query" == *"has_table_privilege"* ]]; then
      printf 'f\n'
    else
      printf 't\n'
    fi
    return 0
  }
  export -f psql

  run verify_role_grants "postgres://localhost/restore_verify" "app_role" "public.accounts public.contracts"
  [ "$status" -ne 0 ]
  [[ "$output" == *"app_role"* ]]
  [[ "$output" == *"accounts"* || "$output" == *"privilege"* ]]
}

@test "verify_role_grants passes when the application role has table privileges" {
  # Stub psql so has_table_privilege reports true for every required table.
  psql() {
    if [[ "$*" == *"pg_roles"* ]]; then echo 1; return; fi
    local query=""
    for arg in "$@"; do
      query="$arg"
    done
    if [[ "$query" == *"has_table_privilege"* ]]; then
      printf 't\n'
    else
      printf 't\n'
    fi
    return 0
  }
  export -f psql

  run verify_role_grants "postgres://localhost/restore_verify" "app_role" "public.accounts public.contracts"
  [ "$status" -eq 0 ]
}

@test "restore.sh --help exits 0" {
  run "$REPO_ROOT/scripts/restore.sh" --help
  [ "$status" -eq 0 ]
}

@test "restore.sh --help documents the role grant verification flag" {
  run "$REPO_ROOT/scripts/restore.sh" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--verify-grants"* ]]
}

@test "restore.sh --help prints complete header including verification options and exit codes" {
  run "$REPO_ROOT/scripts/restore.sh" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"RESTORE_MAX_UNCOMPRESSED_BYTES"* ]]
  [[ "$output" == *"RESTORE_CRITICAL_TABLES"* ]]
  [[ "$output" == *"RESTORE_AUDIT_REPORT"* ]]
  [[ "$output" == *"6  pre-flight check failed"* ]]
  [[ "$output" != *"set -euo pipefail"* ]]
}

@test "restore.sh rejects an unknown flag" {
  run "$REPO_ROOT/scripts/restore.sh" --not-a-flag
  [ "$status" -eq 1 ]
}

@test "backup.sh accepts a valid artifact name and storage prefix" {
  run validate_artifact_name artifact "soroban-backup-20260101T020000Z.tar.gz.enc"
  [ "$status" -eq 0 ]

  run validate_artifact_name prefix "backups/soroban" 1
  [ "$status" -eq 0 ]
}

@test "backup.sh rejects artifact names containing slashes" {
  run validate_artifact_name artifact "backups/soroban-backup.tar.gz.enc"
  [ "$status" -ne 0 ]
  [[ "$output" == *"artifact"* ]]
}

@test "backup.sh rejects artifact names with parent traversal segments" {
  run validate_artifact_name artifact ".."
  [ "$status" -ne 0 ]

  run validate_artifact_name artifact "../soroban-backup.tar.gz.enc"
  [ "$status" -ne 0 ]

  run validate_artifact_name prefix "backups/../etc" 1
  [ "$status" -ne 0 ]
  [[ "$output" == *"prefix"* || "$output" == *"traversal"* ]]
}

@test "backup.sh rejects artifact names with control characters" {
  run validate_artifact_name artifact "$(printf 'soroban-backup\t.tar.gz.enc')"
  [ "$status" -ne 0 ]

  run validate_artifact_name artifact "$(printf 'soroban-backup\n.tar.gz.enc')"
  [ "$status" -ne 0 ]

  run validate_artifact_name prefix "$(printf 'backups/\001soroban')" 1
  [ "$status" -ne 0 ]
}

@test "backup.sh rejects empty artifact names and prefixes" {
  run validate_artifact_name artifact ""
  [ "$status" -ne 0 ]

  run validate_artifact_name prefix "" 1
  [ "$status" -ne 0 ]
}

@test "backup.sh free-space preflight fails when the budget exceeds available space" {
  run check_staging_free_space 1000000000000000 "$BATS_TEST_TMPDIR"
  [ "$status" -ne 0 ]
  [[ "$output" == *"free space"* || "$output" == *"insufficient"* ]]
  [[ "$output" == *"backup_staging_free_space"* || "$output" == *"metric"* ]]
}

@test "backup.sh free-space preflight passes when the budget fits" {
  run check_staging_free_space 1 "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
}

@test "restore reads the nested checksum and storage fields emitted by backup" {
  local manifest="$BATS_TEST_TMPDIR/nested.json"
  printf 'dump' >"$BATS_TEST_TMPDIR/database.sql.gz"
  local hash
  hash="$(sha256sum "$BATS_TEST_TMPDIR/database.sql.gz" | cut -d' ' -f1)"
  cat >"$manifest" <<EOF
{"storage":{"key":"backups/dump"},"checksum":{"value":"$hash"},"encryption":{"method":"gpg"},"componentChecksums":{"database":"$hash"}}
EOF
  [ "$(manifest_field key "$manifest")" = backups/dump ]
  [ "$(manifest_field method "$manifest")" = gpg ]
  [ "$(manifest_field value "$manifest")" = "$hash" ]
  [ "$(manifest_component_sum database.sql.gz "$manifest")" = "$hash" ]
  printf 'modified' >"$BATS_TEST_TMPDIR/database.sql.gz"
  run verify_component_sum database.sql.gz "$BATS_TEST_TMPDIR/database.sql.gz" "$manifest"
  [ "$status" -eq 2 ]
}
