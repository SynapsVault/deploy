"""Verify routing and inhibition on the rendered config without sending alerts."""
import re
import subprocess
import sys
import yaml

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