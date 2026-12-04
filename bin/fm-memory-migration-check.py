#!/usr/bin/env python3
"""Read-only coverage check; never migrates or edits memory.

Usage: fm-memory-migration-check.py SOURCE.json MAP.json
SOURCE is {"source_count": N, "entries": [{"id": "..."}, ...]}.
MAP is a list of {"source_id": "...", "destination": "..."} or
{"source_id": "...", "retired_because": "..."} records.
Every source id must occur exactly once on each side; empty destinations,
unexplained retirement, unknown ids, duplicate ids and false counts fail.
Use synthetic fixtures until a separately authorized migration is designed.
"""

import json
from pathlib import Path
import sys


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate(source, mapping):
    entries = source["entries"]
    require(isinstance(entries, list), "entries must be a list")
    require(type(source["source_count"]) is int, "source_count must be an integer")
    require(source["source_count"] == len(entries), "source count mismatch")
    ids = [entry["id"] for entry in entries]
    require(all(isinstance(key, str) and key.strip() for key in ids), "empty source id")
    require(len(set(ids)) == len(ids), "duplicate source id")
    require(isinstance(mapping, list), "map must be a list")
    mapped = []
    for record in mapping:
        mapped.append(record["source_id"])
        routes = [record[key] for key in ("destination", "retired_because") if key in record]
        require(len(routes) == 1, "one destination or retirement reason required")
        require(isinstance(routes[0], str) and routes[0].strip(), "empty destination or retirement reason")
    require(len(set(mapped)) == len(mapped), "duplicate mapping")
    require(set(mapped) == set(ids), "source entry without destination or unknown mapping")
    print(f"source_count={source['source_count']} observed_source_entries={len(ids)} observed_mapped_entries={len(mapped)}")


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] in ("-h", "--help"):
        print(__doc__)
        sys.exit(0)
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    try:
        validate(*(json.loads(Path(arg).read_text()) for arg in sys.argv[1:]))
    except (AssertionError, KeyError, TypeError, ValueError, OSError) as exc:
        sys.exit(f"memory-migration-check: {exc}")
