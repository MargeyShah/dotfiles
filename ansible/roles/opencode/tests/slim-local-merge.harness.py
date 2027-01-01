#!/usr/bin/env python3
"""Focused W4 template and local merge tests."""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
TEMPLATE = ROOT / "ansible/roles/opencode/templates/oh-my-opencode-slim.json.j2"
HELPER = ROOT / "ansible/roles/opencode/files/slim-local-merge.py"
sys.path.extend([
    "/usr/lib/python3/dist-packages",
    "/home/margey/.cache/uv/archive-v0/teFTbUElS4CsWZDsmDf45/lib/python3.12/site-packages",
])
from jinja2 import Environment, FileSystemLoader, StrictUndefined
sys.path.insert(0, str(ROOT / "ansible/roles/opencode/filter_plugins"))
from fleet_model_guard import fleet_validate_model_sets


def context(profile, providers, local_providers, gpu_profiles):
    return {
        "opencode_active_profile": "test",
        "opencode_profiles": {"test": profile},
        "opencode_agent_models": {},
        "opencode_agent_model": "element-win-strata/muse-glimmer-512k",
        "opencode_provider_hosts": providers,
        "opencode_local_providers": local_providers,
        "fleet_gpu_profiles": gpu_profiles,
        "fleet_gpu_profile_default": {"models": {}},
    }


def main():
    env = Environment(loader=FileSystemLoader(str(TEMPLATE.parent)), undefined=StrictUndefined)
    env.filters["fleet_validate_model_sets"] = fleet_validate_model_sets
    template = env.get_template(TEMPLATE.name)
    models = {
        "element-windows": {"models": {"muse-glimmer-512k": {"family": "muse-glimmer-512k", "prune_allowlist": ["muse-glimmer-512k"]}}},
        "cashew": {"models": {"qwen4-35b-a3b": {"family": "qwen4-35b-a3b", "prune_allowlist": ["qwen4-35b-a3b"]}}},
    }
    providers = {"element-win-strata": "element-windows", "cashew-strata": "cashew", "local": "cashew"}
    scalar_render = template.render(**context({}, providers, [], models))
    assert json.loads(scalar_render)["agents"]["fixer"]["model"] == "element-win-strata/muse-glimmer-512k"
    assert json.loads(template.render(**context({"fixer": "cashew-strata/qwen4-35b-a3b"}, providers, [], models)))["agents"]["fixer"]["model"] == "cashew-strata/qwen4-35b-a3b"
    for profile, local_providers, gpu in [
        ({"fixer": "element-win-strata/muse-glimmer-512k-new"}, [], models),
        ({"fixer": "local/qwen4-35b-a3b-new"}, ["local"], {**models, "cashew": {"models": {}}}),
        ({"fixer": ["bad"]}, [], models),
        ({"fixer": "unknown-provider/anything"}, [], models),
        ({"fixer": "cashew-strata/"}, [], models),
    ]:
        try:
            template.render(**context(profile, providers, local_providers, gpu))
        except Exception:
            pass
        else:
            raise AssertionError(f"invalid profile accepted: {profile!r}")
    assert '"model": "element-win-strata/muse-glimmer-512k"' in template.render(**context({"fixer": "element-win-strata/muse-glimmer-512k"}, providers, [], models))
    assert '"model": "local/qwen4-35b-a3b-new"' in template.render(**context({"fixer": "local/qwen4-35b-a3b-new"}, providers, ["local"], models))
    # Family expansion must not bypass an explicit model key whose local family is null.
    no_family = {**models, "cashew": {"models": {"vision": {"family": None, "prune_allowlist": ["vision"]}}}}
    for candidate in ("local/vision", "local/vision-new"):
        try:
            template.render(**context({"fixer": candidate}, providers, ["local"], no_family))
        except Exception:
            pass
        else:
            raise AssertionError(f"local model without a family was accepted: {candidate}")
    bad = context({}, providers, [], models)
    bad["opencode_active_profile"] = "missing"
    try:
        template.render(**bad)
    except Exception:
        pass
    else:
        raise AssertionError("unknown profile accepted")
    with tempfile.TemporaryDirectory() as td:
        base, dest, local = (Path(td) / n for n in ("base.json", "dest.json", "local.json"))
        base.write_text(json.dumps({"agents": {"fixer": {"model": "remote/exact", "variant": "high"}}}))
        local.write_text(json.dumps({"agents": {"fixer": "remote/exact"}}))
        cmd = [sys.executable, str(HELPER), "--base", str(base), "--dest", str(dest), "--local", str(local)]
        subprocess.run(cmd, check=True)
        assert json.loads(dest.read_text())["agents"]["fixer"] == {"model": "remote/exact", "variant": "high"}
        subprocess.run(cmd, check=True)
        assert json.loads(dest.read_text())["agents"]["fixer"]["model"] == "remote/exact"
        local.write_text(json.dumps({"agents": {"missing": "remote/exact"}}))
        assert subprocess.run(cmd).returncode != 0
        local.write_text(json.dumps({"agents": {"fixer": 42}}))
        assert subprocess.run(cmd).returncode != 0
        local.write_text(json.dumps({"agents": {"fixer": "unknown/model"}}))
        assert subprocess.run(cmd).returncode != 0
        local.write_text(json.dumps({"agents": {"fixer": "remote/unsupported"}}))
        assert subprocess.run(cmd).returncode != 0
        local.write_text(json.dumps({"agents": {"fixer": "remote/exact"}}))
        subprocess.run(cmd + ["--reset"], check=True)
        assert not local.exists()
        assert json.loads(dest.read_text())["agents"]["fixer"]["model"] == "remote/exact"
    print("slim-local-merge harness: PASS")


if __name__ == "__main__":
    main()
