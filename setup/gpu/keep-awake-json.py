#!/usr/bin/env python3
"""Classify documented live engine queue metrics as busy, idle, or unknown.

Only documented live fields count as current work. Historical request/slot
records are ignored: live.state + live.queued/running/waiting/admitting
(plus outside_slots when the live schema provides it) for Strata, and
live.state + queue_limits.waiting for Basalt.
"""
import json
import sys

BUSY_STATES = {"loading", "reading", "generating", "running", "queued", "admitting"}
IDLE_STATES = {"idle"}
STRATA_COUNTERS = ("queued", "running", "waiting", "admitting", "outside_slots")


def classify(engine: str, data) -> str:
    if not isinstance(data, dict):
        return "unknown"

    if engine == "basalt":
        live = data.get("live")
        queue = data.get("queue_limits")
        state = live.get("state") if isinstance(live, dict) else None
        waiting = queue.get("waiting") if isinstance(queue, dict) else None
        if isinstance(state, str):
            if state.strip().lower() in BUSY_STATES:
                return "busy"
        if type(waiting) is int and waiting > 0:
            return "busy"
        if isinstance(state, str) and state.strip().lower() in IDLE_STATES:
            return "idle"
        if type(waiting) is int and waiting == 0 and (live is None or isinstance(live, dict)):
            return "idle"
        return "unknown"

    if engine == "strata":
        live = data.get("live")
        if not isinstance(live, dict):
            return "unknown"
        state = live.get("state")
        counters = {}
        for key in STRATA_COUNTERS:
            if key in live:
                value = live[key]
                if type(value) is not int or value < 0:
                    return "unknown"
                counters[key] = value
        if any(value > 0 for value in counters.values()):
            return "busy"
        if isinstance(state, str):
            normalized = state.strip().lower()
            if normalized in BUSY_STATES:
                return "busy"
            if normalized in IDLE_STATES:
                return "idle"
            return "unknown"
        if counters and all(value == 0 for value in counters.values()):
            return "idle"
        return "unknown"

    return "unknown"


def main() -> int:
    if len(sys.argv) != 2:
        print("unknown")
        return 1
    engine = sys.argv[1]
    try:
        data = json.load(sys.stdin)
    except (ValueError, TypeError):
        print("unknown")
        return 1
    result = classify(engine, data)
    print(result)
    return 0 if result == "busy" else 1


if __name__ == "__main__":
    raise SystemExit(main())
