#!/usr/bin/env python3
"""Merge per-host OpenCode model overrides over the fleet-owned slim config."""
import argparse
import json
import os
import sys
import tempfile


def atomic_json_write(path, doc):
    directory = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".slim-local-merge-", suffix=".tmp", dir=directory)
    try:
        with os.fdopen(fd, "w") as fh:
            json.dump(doc, fh, indent=2)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise


def main():
    cfg = os.path.expanduser("~/.config/opencode")
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default=os.path.join(cfg, "oh-my-opencode-slim.json.fleet"))
    ap.add_argument("--dest", default=os.path.join(cfg, "oh-my-opencode-slim.json"))
    ap.add_argument("--local", default=os.path.join(cfg, "oh-my-opencode-slim.local.json"))
    ap.add_argument("--reset", action="store_true")
    args = ap.parse_args()
    with open(args.base) as fh:
        doc = json.load(fh)
    if not isinstance(doc.get("agents"), dict):
        raise ValueError("fleet base must contain an agents object")
    # The Ansible base carries the complete validated allow-list for each
    # agent, so local overrides can switch among models configured in any
    # fleet profile without admitting unknown providers/models.
    allow_path = os.path.join(cfg, "oh-my-opencode-slim.models.json")
    try:
        with open(allow_path) as fh:
            raw_allowed = json.load(fh)
    except FileNotFoundError:
        raw_allowed = doc.get("_fleet_model_allowlist", {})
    if not isinstance(raw_allowed, dict):
        raise ValueError("fleet base model allow-list must be an object")
    allowed = {
        agent: set(models if isinstance(models, list) else [])
        for agent, models in raw_allowed.items()
    }
    if not allowed:
        allowed = {
            agent: {entry.get("model")}
            for agent, entry in doc["agents"].items()
            if isinstance(entry, dict) and isinstance(entry.get("model"), str)
        }
    # Internal Ansible metadata must not leak into the OpenCode config.
    doc.pop("_fleet_model_allowlist", None)
    doc.pop("_fleet", None)
    doc.pop("_metadata", None)
    for agent, entry in doc["agents"].items():
        if isinstance(entry, dict):
            entry.pop("_fleet_model_allowlist", None)
            entry.pop("_fleet", None)
            entry.pop("_metadata", None)
    if not args.reset and os.path.exists(args.local):
        with open(args.local) as fh:
            local = json.load(fh)
        local_agents = local.get("agents", {})
        if not isinstance(local_agents, dict):
            raise ValueError("local overrides must contain an agents object")
        for agent, model in local_agents.items():
            if agent not in doc["agents"]:
                print(f"slim-local-merge: unknown agent in local file: {agent}", file=sys.stderr)
                return 1
            if not isinstance(model, str) or model.count("/") != 1 or not all(model.split("/", 1)):
                print(f"slim-local-merge: {agent}: model must be 'provider/model', got {model!r}", file=sys.stderr)
                return 1
            if model not in allowed.get(agent, set()):
                print(f"slim-local-merge: {agent}: unsupported provider/model {model!r}", file=sys.stderr)
                return 1
            doc["agents"][agent]["model"] = model
    atomic_json_write(args.dest, doc)
    if args.reset and os.path.exists(args.local):
        os.remove(args.local)
    return 0


if __name__ == "__main__":
    sys.exit(main())
