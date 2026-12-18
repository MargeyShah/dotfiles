#!/usr/bin/env python3
"""Derive a resource allowlist from the ground-truth data tree (skeleton —
fleet template: dotfiles/templates/deploy-from-dev-box; the "scope
derivation from ground truth" convention).

The app's runtime scope (an allowlist of resources it may touch) must match
what ACTUALLY exists. Derive it from the ground-truth export tree —
read-only — and emit a versioned artifact the app's config consumes.

Tree shape (two levels, parent/child dirs):
  <tree>/<parent-dir>/<child-dir>/<window>.json
Each window JSON carries parent + child id/name objects. A child dir may
hold window files of MORE than one child — count the DISTINCT
(parentId, childId) pairs across ALL window files of ALL child dirs that
have >=1 window file; non-data files (manifests) carry no ids and never add
a pair.

Output artifact shape:
  { "version": "1", "source": ..., "items": [
      {parentId, parentName, childId, childName}, ... ] }

FAIL LOUDLY: a corrupt window file, or a child id appearing under two
parents, means the derivation is malformed — never guess, never continue.
READ-ONLY over the tree (no writes there).

Usage: python3 derive-allowlist.py [--tree DIR] [--out FILE]

Adapt: the tree layout, the JSON field names (the constants below), and the
output key names to the app's data shape. The CONVENTIONS (distinct pairs,
skip non-data files, loud failure, versioned provenance, read-only) stay.
"""
import argparse
import json
import os
import sys

# --- adapt these to the app's data shape ----------------------------------
PARENT_KEY = "parent"    # JSON object key holding the parent resource
CHILD_KEY = "child"      # JSON object key holding the child resource
PARENT_ID = "id"         # id field inside the parent object
CHILD_ID = "id"          # id field inside the child object
PARENT_NAME = "name"     # display-name field (falls back to the dir slug)
CHILD_NAME = "name"
SKIP_FILES = {".media-manifest.json"}  # non-data files carrying no ids
# ---------------------------------------------------------------------------


def derive(tree_root):
    # childId -> (parentId, parentName, childName)
    pairs = {}
    child_dirs = 0
    for parent in sorted(os.listdir(tree_root)):
        pdir = os.path.join(tree_root, parent)
        if not os.path.isdir(pdir):
            continue
        for child in sorted(os.listdir(pdir)):
            cdir = os.path.join(pdir, child)
            if not os.path.isdir(cdir):
                continue
            windows = [f for f in os.listdir(cdir) if f.endswith(".json")]
            if not windows:
                continue
            child_dirs += 1
            for wf in windows:
                if wf in SKIP_FILES:
                    continue
                try:
                    with open(os.path.join(cdir, wf), encoding="utf-8") as f:
                        w = json.load(f)
                except Exception as e:  # a corrupt window is a loud failure
                    sys.exit(f"FATAL: {parent}/{child}/{wf}: {e}")
                p = w.get(PARENT_KEY) or {}
                c = w.get(CHILD_KEY) or {}
                pid, cid = str(p.get(PARENT_ID, "") or ""), str(c.get(CHILD_ID, "") or "")
                if not pid.isdigit() or not cid.isdigit():
                    continue  # no ids (manifest shapes) — never add a pair
                pname = str(p.get(PARENT_NAME, "") or "") or parent
                cname = str(c.get(CHILD_NAME, "") or "") or child
                if cid in pairs and pairs[cid][0] != pid:
                    sys.exit(
                        f"FATAL: childId {cid} under two parents "
                        f"({pairs[cid][0]} vs {pid}) — the derivation is malformed"
                    )
                pairs.setdefault(cid, (pid, pname, cname))
    return pairs, child_dirs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tree", required=True, help="ground-truth data tree root")
    ap.add_argument("--out", default="allowlist.json")
    args = ap.parse_args()

    pairs, child_dirs = derive(args.tree)
    items = [
        {
            "parentId": pid,
            "parentName": pname,
            "childId": cid,
            "childName": cname,
        }
        for cid, (pid, pname, cname) in sorted(
            pairs.items(), key=lambda kv: (kv[1][0], kv[0])
        )
    ]
    artifact = {
        "version": "1",
        "source": (
            "ground-truth tree derivation — distinct (parentId, childId) "
            "pairs across all window JSONs of the data tree (read-only)"
        ),
        "items": items,
    }
    with open(args.out, "w", encoding="utf-8") as f:
        json.dump(artifact, f, ensure_ascii=False, indent=1)
        f.write("\n")
    parents = len({pid for pid, _, _ in pairs.values()})
    print(f"child dirs with >=1 window: {child_dirs}")
    print(f"distinct children: {len(items)} across {parents} parents")
    print(f"wrote {args.out}")


if __name__ == "__main__":
    main()