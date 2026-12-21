"""Local fixture tests for the rendered Prometheus configuration.

Covers:
  * #340 - synthetic drill scrape is genuinely opt-in
  * #341 - environment labels on locally scraped backend metrics
  * #342 - no ineffective Kubernetes metadata lookup on the static backend job
"""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path
from typing import Any, Dict, List

import pytest
import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
MONITORING_DIR = REPO_ROOT / "monitoring"
PROMETHEUS_CONFIG = MONITORING_DIR / "prometheus.yml"
COMPOSE_FILE = REPO_ROOT / "docker-compose.yml"

DEFAULT_ENVIRONMENT = "development"


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _render_config(env: Dict[str, str] | None = None) -> Dict[str, Any]:
    """Render monitoring/prometheus.yml the same way compose does.

    The compose file mounts the template and substitutes ``${VAR}`` style
    placeholders.  We emulate that here so the tests exercise the *rendered*
    configuration rather than the raw template.
    """
    raw = PROMETHEUS_CONFIG.read_text(encoding="utf-8")

    merged = {
        "PROMETHEUS_ENVIRONMENT": DEFAULT_ENVIRONMENT,
        "PROMETHEUS_DRILL_ENABLED": "false",
        "PROMETHEUS_RELEASE": "",
    }
    if env:
        merged.update(env)

    def _sub(match: re.Match[str]) -> str:
        name = match.group(1)
        default = match.group(2)
        value = merged.get(name)
        if value is None or value == "":
            return default if default is not None else ""
        return value

    rendered = re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}", _sub, raw)
    return yaml.safe_load(rendered)


def _jobs(config: Dict[str, Any]) -> Dict[str, Dict[str, Any]]:
    return {job["job_name"]: job for job in config.get("scrape_configs", [])}


def _drill_jobs(config: Dict[str, Any]) -> List[Dict[str, Any]]:
    return [
        job
        for job in config.get("scrape_configs", [])
        if "drill" in job.get("job_name", "").lower()
    ]


def _static_targets(job: Dict[str, Any]) -> List[str]:
    targets: List[str] = []
    for static_config in job.get("static_configs", []) or []:
        targets.extend(static_config.get("targets", []) or [])
    return targets


def _static_labels(job: Dict[str, Any]) -> Dict[str, str]:
    labels: Dict[str, str] = {}
    for static_config in job.get("static_configs", []) or []:
        labels.update(static_config.get("labels", {}) or {})
    return labels


def _relabel_captures(job: Dict[str, Any]) -> List[str]:
    """Return the list of regex capture groups used by relabel configs."""
    captures: List[str] = []
    for rule in job.get("relabel_configs", []) or []:
        regex = rule.get("regex")
        if regex:
            captures.append(regex)
    return captures


def _backend_job(config: Dict[str, Any]) -> Dict[str, Any]:
    jobs = _jobs(config)
    for name, job in jobs.items():
        if "backend" in name.lower():
            return job
    pytest.fail(f"No backend job found in scrape_configs: {list(jobs)}")


# ---------------------------------------------------------------------------
# #340 - synthetic drill scrape is opt-in
# ---------------------------------------------------------------------------


def test_no_drill_target_by_default() -> None:
    config = _render_config()
    for job in _drill_jobs(config):
        targets = _static_targets(job)
        assert not targets, (
            f"Drill job {job['job_name']!r} must not have scrape targets by "
            f"default, found {targets!r}"
        )


def test_drill_job_absent_or_inert_by_default() -> None:
    config = _render_config()
    drill_jobs = _drill_jobs(config)
    if not drill_jobs:
        return  # absent entirely is acceptable

    for job in drill_jobs:
        assert not _static_targets(job), (
            f"Drill job {job['job_name']!r} should be inert by default"
        )
        labels = _static_labels(job)
        assert labels.get("drill") != "true", (
            "Drill label must not be statically set to 'true' by default"
        )


def test_drill_job_activated_points_at_real_metric_source() -> None:
    config = _render_config({"PROMETHEUS_DRILL_ENABLED": "true"})
    drill_jobs = _drill_jobs(config)
    assert drill_jobs, "Expected a drill job when PROMETHEUS_DRILL_ENABLED=true"

    for job in drill_jobs:
        targets = _static_targets(job)
        assert targets, (
            f"Activated drill job {job['job_name']!r} must have a scrape target"
        )
        for target in targets:
            assert "drill-exporter" not in target, (
                "Drill target must not reference the undefined "
                f"'drill-exporter' host: {target!r}"
            )
            assert target.strip(), "Drill target must not be empty"

        labels = _static_labels(job)
        assert labels.get("drill") == "true", (
            f"Activated drill job {job['job_name']!r} must carry drill=true, "
            f"got {labels!r}"
        )


def test_drill_opt_in_documented() -> None:
    """The opt-in switch and reset steps must be documented in the template."""
    raw = PROMETHEUS_CONFIG.read_text(encoding="utf-8")
    assert "PROMETHEUS_DRILL_ENABLED" in raw, (
        "prometheus.yml must document the PROMETHEUS_DRILL_ENABLED opt-in switch"
    )
    lowered = raw.lower()
    assert "reset" in lowered or "disable" in lowered, (
        "prometheus.yml must document how to reset/disable the drill job"
    )


# ---------------------------------------------------------------------------
# #341 - environment labels on locally scraped backend metrics
# ---------------------------------------------------------------------------


def test_no_shell_style_syntax_in_rendered_config() -> None:
    raw = PROMETHEUS_CONFIG.read_text(encoding="utf-8")
    assert "$PROMETHEUS_ENVIRONMENT" not in raw, (
        "prometheus.yml must not embed shell-style $PROMETHEUS_ENVIRONMENT "
        "syntax; use ${PROMETHEUS_ENVIRONMENT} so compose renders it"
    )


@pytest.mark.parametrize(
    "environment",
    [DEFAULT_ENVIRONMENT, "staging-eu-west"],
)
def test_environment_label_resolved(environment: str) -> None:
    config = _render_config({"PROMETHEUS_ENVIRONMENT": environment})

    external = config.get("global", {}).get("external_labels", {}) or {}
    assert external.get("environment") == environment, (
        "global.external_labels.environment must receive the resolved "
        f"PROMETHEUS_ENVIRONMENT value {environment!r}, got {external!r}"
    )

    backend = _backend_job(config)
    labels = _static_labels(backend)
    assert labels.get("environment") == environment, (
        "Backend static target must carry the resolved environment label "
        f"{environment!r}, got {labels!r}"
    )


def test_environment_does_not_change_relabel_captures() -> None:
    default_config = _render_config({"PROMETHEUS_ENVIRONMENT": DEFAULT_ENVIRONMENT})
    custom_config = _render_config({"PROMETHEUS_ENVIRONMENT": "custom-env"})

    default_captures = _relabel_captures(_backend_job(default_config))
    custom_captures = _relabel_captures(_backend_job(custom_config))

    assert default_captures == custom_captures, (
        "Relabel captures must not change when PROMETHEUS_ENVIRONMENT changes"
    )


# ---------------------------------------------------------------------------
# #342 - no ineffective Kubernetes metadata lookup on static backend job
# ---------------------------------------------------------------------------


def test_backend_job_has_no_kubernetes_meta_lookup() -> None:
    config = _render_config()
    backend = _backend_job(config)

    serialized = yaml.safe_dump(backend)
    assert "__meta_kubernetes_pod_label_version" not in serialized, (
        "Static backend job must not reference "
        "__meta_kubernetes_pod_label_version (static discovery never "
        "populates it)"
    )


def test_backend_job_carries_configured_revision() -> None:
    config = _render_config({"PROMETHEUS_RELEASE": "v1.2.3"})
    backend = _backend_job(config)

    labels = _static_labels(backend)
    revision = labels.get("version") or labels.get("release")
    assert revision == "v1.2.3", (
        "Backend static target must carry the configured release revision "
        f"'v1.2.3', got labels {labels!r}"
    )


def test_backend_job_revision_optional() -> None:
    """When no release label is configured the job must still render."""
    config = _render_config({"PROMETHEUS_RELEASE": ""})
    backend = _backend_job(config)
    labels = _static_labels(backend)
    # Either the label is absent or empty, but the job must still be valid.
    assert labels.get("version", "") in ("", None)
    assert _static_targets(backend), "Backend job must still have targets"


# ---------------------------------------------------------------------------
# Sanity: compose wiring
# ---------------------------------------------------------------------------


def test_compose_passes_environment_variable() -> None:
    if not COMPOSE_FILE.exists():
        pytest.skip("docker-compose.yml not present")

    compose_text = COMPOSE_FILE.read_text(encoding="utf-8")
    assert "PROMETHEUS_ENVIRONMENT" in compose_text, (
        "docker-compose.yml must pass PROMETHEUS_ENVIRONMENT to Prometheus"
    )