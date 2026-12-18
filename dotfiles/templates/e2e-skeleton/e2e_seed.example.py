#!/usr/bin/env python3
"""Seed an isolated database for the e2e suite (skeleton — fleet template
dotfiles/templates/e2e-skeleton).

Usage: <seed-command> <db-path>   (the harness appends the db path)

CONVENTIONS (from the source pattern — keep all of them):

1. TEST FIXTURE content only, never owner content. Every row this script
   creates is fixture data with obviously-fake values; the real seed banks /
   production data stay untouched.
2. STABLE identifiers. Fixtures carry fixed slugs/ids (e.g. "item-alpha")
   so the e2e flows and the responsive audit reference them literally —
   never discover entity ids by scraping list pages.
3. Deterministic. Pin every knob that could vary run-to-run (ordering,
   random values, time windows, feature chances) so failures are
   reproducible.
4. Hermetic. Do NOT seal real credentials/tokens into the fixture — a run
   must never be able to reach an external service. Blank/absent auth is
   the expected state; degrade honestly.
5. Enough, not everything: one row per behavior the flows exercise (each
   variant, each edge the UI must prove), plus the settings the flows
   depend on. Every row should earn its place — see the source pattern's
   per-row comments for the "what does this prove" style.
6. Read-only over everything except the given db path.

Fill in the app's real data-layer calls below; the shape of each step is
the pattern, the content is the app's.
"""

from __future__ import annotations

import asyncio
import sys


async def seed(path: str) -> None:
    # from app.config import Settings          # settings/paths module
    # from app.db import Database              # data layer
    # settings = Settings()
    # db = Database(path)
    # await db.connect()

    # -- fixtures: one per behavior the flows exercise ---------------------
    # await db.add_item("primary", Item(None, "alpha fixture", slug="item-alpha"))
    # await db.add_item("primary", Item(None, "beta fixture", slug="item-beta"))
    # -- a scratch entity the destructive flows consume (nothing references
    #    it, no in-flight state — the guards must allow its deletion) -----
    # await db.create_scope("e2e-scratch", ...)

    # -- determinism knobs -------------------------------------------------
    # await db.set_setting("random_chance", "0")
    # await db.set_setting("short_window_seconds", "2")

    # -- balances/points the flows assert on --------------------------------
    # await db.set_points(..., 5)

    # await db.close()
    raise NotImplementedError("fill in the app's data-layer calls (see docstring)")


if __name__ == "__main__":
    asyncio.run(seed(sys.argv[1]))