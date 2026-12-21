#!/usr/bin/env python3
"""Validate that the retention values documented in docs/MONITORING.md match

the retention defaults configured in the Compose monitoring stack.

Usage:
    python monitoring/tests/retention_budget_test.py [path/to/MONITORING.md]

Exits non-zero with a clear mismatch message when a documented retention
value diverges from the Compose default.
"""

import re
import sys
from pathlib import Path

import yaml

services = yaml.safe_load(Path(sys.argv[1]).read_text())["services"]
docs = Path(sys.argv[2]).read_text()
for service, flag, variable, default in [
    ("prometheus", "--storage.tsdb.retention.time", "PROMETHEUS_RETENTION_TIME", "15d"),
    ("prometheus", "--storage.tsdb.retention.size", "PROMETHEUS_RETENTION_SIZE", "4GB"),
    ("alertmanager", "--data.retention", "ALERTMANAGER_DATA_RETENTION", "120h"),
]:
    expected = flag + "=${" + variable + ":-" + default + "}"
    assert expected in services[service]["command"], expected
    assert f"`{flag}` | `{default}`" in docs, flag

# The docs must distinguish sizing targets from enforced retention and link to
# the monitoring documentation from the Compose file.
assert "sizing target" in docs.lower(), "docs must distinguish sizing targets from enforced retention"
compose_text = Path(sys.argv[1]).read_text()
assert "docs/MONITORING.md" in compose_text, "docker-compose.yml must link to docs/MONITORING.md"
REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_DOC = REPO_ROOT / "docs" / "MONITORING.md"
COMPOSE_FILES = [
    REPO_ROOT / "docker-compose.yml",
    REPO_ROOT / "monitoring" / "docker-compose.yml",
]

# Compose service -> (flag/env key, documented label)
RETENTION_KEYS = {
    "prometheus": [
        ("--storage.tsdb.retention.time", "Prometheus retention"),
    ],
    "alertmanager": [
        ("--storage.retention", "Alertmanager retention"),
    ],
}


def load_compose_retention():
    """Return {label: value} for retention defaults found in Compose files."""
    found = {}
    for compose_path in COMPOSE_FILES:
        if not compose_path.exists():
            continue
        data = yaml.safe_load(compose_path.read_text()) or {}
        services = data.get("services", {}) or {}
        for service_name, keys in RETENTION_KEYS.items():
            service = services.get(service_name)
            if not service:
                continue
            command = service.get("command", [])
            if isinstance(command, str):
                command = command.split()
            for flag, label in keys:
                for i, token in enumerate(command):
                    if token == flag and i + 1 < len(command):
                        found[label] = command[i + 1]
                    elif token.startswith(flag + "="):
                        found[label] = token.split("=", 1)[1]
    return found


def load_documented_retention(doc_path):
    """Return {label: value} parsed from the monitoring doc."""
    text = doc_path.read_text()
    documented = {}
    for label in ("Prometheus retention", "Alertmanager retention"):
        # Match lines like: | Prometheus retention | 15d |
        # or: Prometheus retention: 15d
        pattern = re.compile(
            rf"{re.escape(label)}\s*[:|]\s*`?([0-9]+[smhdwy])`?",
            re.IGNORECASE,
        )
        match = pattern.search(text)
        if match:
            documented[label] = match.group(1)
    return documented


def main():
    doc_path = Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_DOC
    if not doc_path.exists():
        print(f"ERROR: monitoring doc not found: {doc_path}", file=sys.stderr)
        return 1

    compose_values = load_compose_retention()
    if not compose_values:
        print(
            "ERROR: no retention defaults found in Compose files",
            file=sys.stderr,
        )
        return 1

    documented = load_documented_retention(doc_path)
    mismatches = []
    for label, compose_value in compose_values.items():
        doc_value = documented.get(label)
        if doc_value is None:
            mismatches.append(
                f"{label}: documented value missing in {doc_path.name} "
                f"(Compose default is {compose_value})"
            )
        elif doc_value != compose_value:
            mismatches.append(
                f"{label}: documented {doc_value!r} != Compose default "
                f"{compose_value!r}"
            )

    if mismatches:
        print("Retention budget mismatch:", file=sys.stderr)
        for mismatch in mismatches:
            print(f"  - {mismatch}", file=sys.stderr)
        return 1

    print("Retention budget check passed:")
    for label, value in compose_values.items():
        print(f"  - {label}: {value}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
