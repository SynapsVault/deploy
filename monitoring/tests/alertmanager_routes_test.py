"""Verify routing and inhibition on the rendered config without sending alerts."""
import subprocess
import sys
import yaml

path = sys.argv[1]
with open(path) as source:
    raw = source.read()
config = yaml.safe_load(raw)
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

# Fail if any drill receiver placeholder tokens were left unresolved during rendering.
unresolved = [
    token
    for token in raw.split()
    if token.startswith("ALERTMANAGER_DRILL_") or "${ALERTMANAGER_DRILL_" in token
]
assert not unresolved, f"Unresolved drill receiver placeholders: {unresolved}"

# Validate the rendered config with amtool without sending notifications.
subprocess.check_call(["amtool", "check-config", path])
