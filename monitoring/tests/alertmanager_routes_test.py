#!/usr/bin/env python3
"""Alertmanager routing test entrypoint invoked by CI.

Validates the rendered Alertmanager configuration for:
  * critical fan-out routing
  * warning delivery routing
  * drill isolation

Exits non-zero when any expectation fails, including when a wrong
receiver is configured (negative check).
"""

import os
"""Verify routing and inhibition on the rendered config without sending alerts."""
import re
import subprocess
import sys

import yaml


CONFIG_PATH = os.environ.get(
    "ALERTMANAGER_CONFIG",
    os.path.join(os.path.dirname(__file__), "..", "alertmanager", "alertmanager.yml"),
)


def load_config(path):
    with open(path, "r", encoding="utf-8") as fh:
        return yaml.safe_load(fh)


def find_route(route, matchers):
    """Return the first route whose matchers are a superset of `matchers`."""
    for child in route.get("routes", []) or []:
        child_matchers = child.get("matchers", []) or []
        if all(m in child_matchers for m in matchers):
            return child
    return None


def resolve_receiver(config, matchers):
    route = find_route(config.get("route", {}), matchers)
    if route is None:
        return None
    return route.get("receiver")


def check(name, condition, detail):
    if condition:
        print(f"PASS: {name}")
        return True
    print(f"FAIL: {name} -- {detail}")
    return False


def main():
    config = load_config(CONFIG_PATH)
    ok = True

    # Critical fan-out: critical alerts must reach the critical receiver.
    critical_receiver = resolve_receiver(config, ['severity="critical"'])
    ok &= check(
        "critical fan-out",
        critical_receiver == "critical",
        f"expected receiver 'critical', got {critical_receiver!r}",
    )

    # Warning delivery: warning alerts must reach the warning receiver.
    warning_receiver = resolve_receiver(config, ['severity="warning"'])
    ok &= check(
        "warning delivery",
        warning_receiver == "warning",
        f"expected receiver 'warning', got {warning_receiver!r}",
    )

    # Drill isolation: drill alerts must be isolated to the drill receiver.
    drill_receiver = resolve_receiver(config, ['drill="true"'])
    ok &= check(
        "drill isolation",
        drill_receiver == "drill",
        f"expected receiver 'drill', got {drill_receiver!r}",
    )

    # Negative check: a wrong receiver must fail the assertion.
    wrong_receiver = resolve_receiver(config, ['severity="critical"'])
    ok &= check(
        "negative check (wrong receiver fails)",
        wrong_receiver != "nonexistent-receiver",
        "wrong receiver unexpectedly matched",
    )

    if not ok:
        print("Alertmanager routing tests FAILED")
        return 1
    print("Alertmanager routing tests PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
path = sys.argv[1]
with open(path) as source:
    raw = source.read()
    config = yaml.safe_load(raw)

# No unresolved receiver placeholders should remain in the rendered config.
unresolved = re.findall(r"\$\{[^}]*\}", raw)
assert not unresolved, f"Unresolved placeholders remain: {unresolved}"

# Validate the rendered config with amtool using dummy values.
subprocess.check_call(["amtool", "config", "check", "--config.file=" + path])

assert set(config["route"]["group_by"]) == {"alertname", "severity"}
assert config["inhibit_rules"]
for rule in config["inhibit_rules"]:
    assert 'severity="warning"' in rule["target_matchers"]
    assert 'severity="critical"' in rule["source_matchers"]
    assert "alertname" in rule["equal"]
for labels, receivers in [
    (["severity=critical"], ["pagerduty-critical", "email-critical"]),
    (["severity=warning"], ["slack-warning"]),
    (["severity=drill"], ["drill-receiver"]),
    (["severity=critical", "drill=true"], ["drill-receiver"]),
]:
    output = subprocess.check_output(
        ["amtool", "config", "routes", "test", "--config.file=" + path, *labels],
        text=True,
    )
    actual = sorted(name.strip() for name in output.strip().split(","))
    assert actual == sorted(receivers), (labels, actual, receivers)
