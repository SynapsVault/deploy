"""Pin the monitoring disk limits and verify the operator documentation."""
from pathlib import Path
import sys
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
