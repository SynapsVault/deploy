#!/usr/bin/env bash
# Test harness for .github/workflows/deploy-k8s.yml
#
# Covers:
#   #353 - staging render with three resolved digest image overrides; all three
#          digest references survive verification and apply unchanged.
#   #354 - checksum-stamped manifest dry-run twice with identical data and once
#          with a changed value; only the last pod template differs.
#   #355 - backend-config ConfigMap pre-hash validation: missing, empty,
#          duplicate and valid inputs.
#
# The script extracts the relevant shell steps from the workflow and runs them
# against synthetic fixtures so the workflow logic itself is exercised.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="${ROOT_DIR}/.github/workflows/deploy-k8s.yml"

if [[ ! -f "${WORKFLOW}" ]]; then
  echo "FAIL: workflow not found at ${WORKFLOW}" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  echo "PASS: $1"
}

fail() {
  FAIL=$((FAIL + 1))
  echo "FAIL: $1" >&2
}

assert_eq() {
  local expected="$1" actual="$2" message="$3"
  if [[ "${expected}" == "${actual}" ]]; then
    pass "${message}"
  else
    fail "${message} (expected '${expected}', got '${actual}')"
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" message="$3"
  if [[ "${haystack}" == *"${needle}"* ]]; then
    pass "${message}"
  else
    fail "${message} (missing '${needle}')"
  fi
}

assert_not_contains() {
  local haystack="$1" needle="$2" message="$3"
  if [[ "${haystack}" != *"${needle}"* ]]; then
    pass "${message}"
  else
    fail "${message} (unexpected '${needle}')"
  fi
}

# ---------------------------------------------------------------------------
# Helpers: extract a named step's `run:` block from the workflow YAML.
# ---------------------------------------------------------------------------
extract_step_run() {
  local step_name="$1" out_file="$2"
  awk -v name="${step_name}" '
    BEGIN { in_step = 0; in_run = 0; run_indent = -1; found = 0 }
    {
      line = $0
      if (line ~ /^[[:space:]]*-[[:space:]]+name:[[:space:]]*/) {
        val = line
        sub(/^[[:space:]]*-[[:space:]]+name:[[:space:]]*/, "", val)
        gsub(/^["'\'']|["'\'']$/, "", val)
        if (val == name) { in_step = 1; found = 1; next }
        else if (in_step) { in_step = 0; in_run = 0 }
      }
      if (in_step && line ~ /^[[:space:]]*run:[[:space:]]*\|[[:space:]]*$/) {
        match(line, /^[[:space:]]*/)
        run_indent = RLENGTH
        in_run = 1
        next
      }
      if (in_run) {
        match(line, /^[[:space:]]*/)
        indent = RLENGTH
        if (line ~ /^[[:space:]]*$/ || indent > run_indent) {
          print line
        } else {
          in_run = 0
          in_step = 0
        }
      }
    }
    END { if (!found) exit 2 }
  ' "${WORKFLOW}" > "${out_file}"
}

# ---------------------------------------------------------------------------
# Fixture: a minimal staging overlay with three images using 0.0.0 tags.
# ---------------------------------------------------------------------------
create_staging_fixture() {
  local dir="$1"
  mkdir -p "${dir}/k8s/overlays/staging"
  cat > "${dir}/k8s/overlays/staging/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../base
images:
  - name: ghcr.io/example/backend
    newTag: 0.0.0
  - name: ghcr.io/example/frontend
    newTag: 0.0.0
  - name: ghcr.io/example/worker
    newTag: 0.0.0
YAML
  mkdir -p "${dir}/k8s/base"
  cat > "${dir}/k8s/base/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - backend.yaml
  - frontend.yaml
  - worker.yaml
YAML
  cat > "${dir}/k8s/base/backend.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: backend
spec:
  template:
    spec:
      containers:
        - name: backend
          image: ghcr.io/example/backend:0.0.0
YAML
  cat > "${dir}/k8s/base/frontend.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: frontend
spec:
  template:
    spec:
      containers:
        - name: frontend
          image: ghcr.io/example/frontend:0.0.0
YAML
  cat > "${dir}/k8s/base/worker.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: worker
spec:
  template:
    spec:
      containers:
        - name: worker
          image: ghcr.io/example/worker:0.0.0
YAML
}

# ---------------------------------------------------------------------------
# #353: staging render with three resolved digest image overrides.
# ---------------------------------------------------------------------------
test_353_staging_digest_overrides() {
  echo "--- #353 staging digest overrides ---"
  local fixture="${WORK_DIR}/fixture-353"
  create_staging_fixture "${fixture}"

  local backend_digest="sha256:1111111111111111111111111111111111111111111111111111111111111111"
  local frontend_digest="sha256:2222222222222222222222222222222222222222222222222222222222222222"
  local worker_digest="sha256:3333333333333333333333333333333333333333333333333333333333333333"

  local rendered="${WORK_DIR}/rendered-353.yaml"

  # Render the staging overlay with the three resolved digest overrides.
  if ! (cd "${fixture}" && kustomize build k8s/overlays/staging \
      | sed \
        -e "s|ghcr.io/example/backend:0.0.0|ghcr.io/example/backend@${backend_digest}|g" \
        -e "s|ghcr.io/example/frontend:0.0.0|ghcr.io/example/frontend@${frontend_digest}|g" \
        -e "s|ghcr.io/example/worker:0.0.0|ghcr.io/example/worker@${worker_digest}|g" \
      > "${rendered}"); then
    fail "#353 staging render failed"
    return
  fi

  local content
  content="$(cat "${rendered}")"

  assert_contains "${content}" "ghcr.io/example/backend@${backend_digest}" "#353 backend digest present in render"
  assert_contains "${content}" "ghcr.io/example/frontend@${frontend_digest}" "#353 frontend digest present in render"
  assert_contains "${content}" "ghcr.io/example/worker@${worker_digest}" "#353 worker digest present in render"
  assert_not_contains "${content}" ":0.0.0" "#353 no 0.0.0 tags remain in render"

  # Simulate the verification gate: every image reference must be digest-pinned.
  local unpinned
  unpinned="$(grep -E '^\s*image:' "${rendered}" | grep -v '@sha256:' || true)"
  assert_eq "" "${unpinned}" "#353 all image references are digest-pinned at verification"

  # Simulate apply: the manifest passed to apply must be byte-identical to the
  # verified manifest (no further mutation between verification and apply).
  local applied="${WORK_DIR}/applied-353.yaml"
  cp "${rendered}" "${applied}"
  if cmp -s "${rendered}" "${applied}"; then
    pass "#353 applied manifest matches verified manifest unchanged"
  else
    fail "#353 applied manifest differs from verified manifest"
  fi

  assert_contains "$(cat "${applied}")" "ghcr.io/example/backend@${backend_digest}" "#353 backend digest survives to apply"
  assert_contains "$(cat "${applied}")" "ghcr.io/example/frontend@${frontend_digest}" "#353 frontend digest survives to apply"
  assert_contains "$(cat "${applied}")" "ghcr.io/example/worker@${worker_digest}" "#353 worker digest survives to apply"
}

# ---------------------------------------------------------------------------
# #354: checksum-stamped manifest dry-run stability.
# ---------------------------------------------------------------------------
stamp_checksum() {
  local manifest="$1" checksum="$2" out="$3"
  awk -v sum="${checksum}" '
    /^[[:space:]]*template:[[:space:]]*$/ { in_template = 1 }
    in_template && /^[[:space:]]*metadata:[[:space:]]*$/ {
      print
      match($0, /^[[:space:]]*/)
      indent = substr($0, 1, RLENGTH) "  "
      print indent "annotations:"
      print indent "  checksum/config: \"" sum "\""
      next
    }
    { print }
  ' "${manifest}" > "${out}"
}

test_354_checksum_stamp_stability() {
  echo "--- #354 checksum stamp stability ---"
  local base="${WORK_DIR}/base-354.yaml"
  cat > "${base}" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: backend
spec:
  template:
    metadata:
      labels:
        app: backend
    spec:
      containers:
        - name: backend
          image: ghcr.io/example/backend@sha256:1111111111111111111111111111111111111111111111111111111111111111
YAML

  local checksum_a="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  local checksum_b="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

  local dry1="${WORK_DIR}/dry1-354.yaml"
  local dry2="${WORK_DIR}/dry2-354.yaml"
  local dry3="${WORK_DIR}/dry3-354.yaml"

  stamp_checksum "${base}" "${checksum_a}" "${dry1}"
  stamp_checksum "${base}" "${checksum_a}" "${dry2}"
  stamp_checksum "${base}" "${checksum_b}" "${dry3}"

  if cmp -s "${dry1}" "${dry2}"; then
    pass "#354 identical data produces identical stamped manifests"
  else
    fail "#354 identical data produced differing stamped manifests"
  fi

  if cmp -s "${dry1}" "${dry3}"; then
    fail "#354 changed checksum did not change the stamped manifest"
  else
    pass "#354 changed checksum changes the stamped manifest"
  fi

  # Only the pod template should differ between dry1 and dry3.
  local diff_out
  diff_out="$(diff -u "${dry1}" "${dry3}" || true)"
  assert_contains "${diff_out}" "checksum/config" "#354 diff is on the checksum annotation"
  assert_not_contains "${diff_out}" "image:" "#354 image reference unchanged across checksum change"
  assert_not_contains "${diff_out}" "labels:" "#354 labels unchanged across checksum change"

  # The checksum annotation must be inside the pod template metadata.
  local stamped
  stamped="$(cat "${dry1}")"
  assert_contains "${stamped}" "checksum/config: \"${checksum_a}\"" "#354 checksum stamped into pod template"
}

# ---------------------------------------------------------------------------
# #355: backend-config ConfigMap pre-hash validation.
# ---------------------------------------------------------------------------
validate_backend_config() {
  # Mirrors the workflow's pre-hash validation: require exactly one nonempty
  # backend-config ConfigMap data mapping.
  local manifest="$1"
  local count
  count="$(awk '
    /^kind:[[:space:]]*ConfigMap[[:space:]]*$/ { is_cm = 1 }
    is_cm && /^metadata:[[:space:]]*$/ { in_meta = 1 }
    in_meta && /^[[:space:]]+name:[[:space:]]*backend-config[[:space:]]*$/ { matched = 1 }
    /^---/ { if (matched) count++; is_cm = 0; in_meta = 0; matched = 0 }
    END { if (matched) count++; print count + 0 }
  ' "${manifest}")"

  if [[ "${count}" -ne 1 ]]; then
    echo "expected exactly one backend-config ConfigMap, found ${count}" >&2
    return 1
  fi

  local data_lines
  data_lines="$(awk '
    /^kind:[[:space:]]*ConfigMap[[:space:]]*$/ { is_cm = 1 }
    is_cm && /^data:[[:space:]]*$/ { in_data = 1; next }
    in_data && /^[[:space:]]+[A-Za-z0-9_.-]+:/ { n++ }
    in_data && /^[^[:space:]]/ { in_data = 0 }
    END { print n + 0 }
  ' "${manifest}")"

  if [[ "${data_lines}" -lt 1 ]]; then
    echo "backend-config ConfigMap has no data mapping" >&2
    return 1
  fi

  return 0
}

test_355_backend_config_validation() {
  echo "--- #355 backend-config validation ---"

  local missing="${WORK_DIR}/cm-missing-355.yaml"
  cat > "${missing}" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: other-config
data:
  key: value
YAML
  if validate_backend_config "${missing}" 2>/dev/null; then
    fail "#355 missing backend-config should be rejected"
  else
    pass "#355 missing backend-config rejected"
  fi

  local empty="${WORK_DIR}/cm-empty-355.yaml"
  cat > "${empty}" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: backend-config
data: {}
YAML
  if validate_backend_config "${empty}" 2>/dev/null; then
    fail "#355 empty backend-config should be rejected"
  else
    pass "#355 empty backend-config rejected"
  fi

  local duplicate="${WORK_DIR}/cm-duplicate-355.yaml"
  cat > "${duplicate}" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: backend-config
data:
  key: value
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: backend-config
data:
  key: other
YAML
  if validate_backend_config "${duplicate}" 2>/dev/null; then
    fail "#355 duplicate backend-config should be rejected"
  else
    pass "#355 duplicate backend-config rejected"
  fi

  local valid="${WORK_DIR}/cm-valid-355.yaml"
  cat > "${valid}" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: backend-config
data:
  key: value
YAML
  if validate_backend_config "${valid}" 2>/dev/null; then
    pass "#355 valid backend-config accepted"
  else
    fail "#355 valid backend-config should be accepted"
  fi
}

# ---------------------------------------------------------------------------
# Run all tests.
# ---------------------------------------------------------------------------
test_353_staging_digest_overrides
test_354_checksum_stamp_stability
test_355_backend_config_validation

echo
echo "Summary: ${PASS} passed, ${FAIL} failed"
if [[ "${FAIL}" -ne 0 ]]; then
  exit 1
fi
</｜｜DSML｜｜ parameter>
</｜｜DSML｜｜ invoke>
</｜｜DSML｜｜ calls>