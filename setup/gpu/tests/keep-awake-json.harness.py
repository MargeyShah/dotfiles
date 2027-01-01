#!/usr/bin/env python3
"""Focused tests for the keep-awake documented live-metrics classifier."""
import json
import subprocess
import sys

PARSER = sys.argv[1]
CASES = [
    ("basalt", {"live": {"state": "generating"}}, "busy"),
    ("basalt", {"live": {"state": "idle"}}, "idle"),
    ("basalt", {"queue_limits": {"waiting": 2}}, "busy"),
    ("basalt", {"queue_limits": {"waiting": 0}, "history": [{"state": "generating"}]}, "idle"),
    ("strata", {"live": {"state": "generating", "running": 1}}, "busy"),
    ("strata", {"live": {"state": "idle", "queued": 1}}, "busy"),
    ("strata", {"live": {"state": "idle", "queued": 0, "running": 0, "waiting": 0, "admitting": 0, "slots": [{"state": "generating"}]}}, "idle"),
    ("strata", {"loaded": True, "queue": {"waiting": 2}}, "unknown"),
    ("strata", {"live": {"state": "idle", "queued": 0, "running": 0, "waiting": 0, "admitting": 0, "outside_slots": 0}}, "idle"),
    ("strata", {"live": {"state": "idle", "queued": 0, "running": 0, "waiting": 0, "admitting": 0, "outside_slots": 1}}, "busy"),
    ("strata", {"live": {"state": "admitting"}}, "busy"),
    ("strata", {"live": {"state": "weird"}}, "unknown"),
]
for engine, data, expected in CASES:
    proc = subprocess.run([sys.executable, PARSER, engine], input=json.dumps(data), text=True, capture_output=True)
    assert proc.stdout.strip() == expected, (engine, data, proc.stdout, proc.returncode)
    assert (proc.returncode == 0) == (expected == "busy"), (engine, data, proc.returncode)
assert subprocess.run([sys.executable, PARSER], input="{}", text=True).returncode != 0
assert subprocess.run([sys.executable, PARSER, "strata"], input="{bad", text=True).returncode != 0
print(f"JSON live metrics harness: {len(CASES) + 2} passed")
