#!/usr/bin/env python3
"""Run the local checks in correction-recall Addendum 4.

Usage: fm-local-validation.py <checkout> <base-ref> <manifest.json> <result.json>

The manifest names ``nodes`` and ``symbols`` (lists of literal identifiers),
``changes`` (every changed path mapped to a list of code, docs, visible,
tooling, or phone-fixture),
``docs_pr_script`` (a repository-relative executable), ``visible_changes``
with change, rendered, reference, ticket, comparison, compared_at and review_at,
``tooling_changes`` with path and smoke (an argv list), and ``phone_fixtures``
with path, saved_state and origin="real-player-save". The latter three lists
may be empty only when that kind of change is absent. Paths must stay within
the checkout. The script discovers tests under tests/*.test.sh,
selects tests referencing changed paths/basenames or named nodes/symbols, runs
them through the repository's fm-test-run.sh when present (else Bash), then
runs the docs/PR script and every tooling smoke command in the checkout.
It writes one JSON result with observed counts only after all checks pass.
Image comparison is a human judgment recorded before review; this command
checks that the two image artifacts and the comparison record exist.
"""

import datetime as dt
import json
import os
from pathlib import Path
import subprocess
import sys


class Invalid(Exception):
    pass


def relative_file(root, value):
    if not isinstance(value, str) or not value or value.startswith("/") or "\\" in value:
        raise Invalid(f"unsafe relative path: {value!r}")
    path = root / value
    if ".." in Path(value).parts or not path.is_file() or root not in path.resolve().parents:
        raise Invalid(f"missing or unsafe file: {value!r}")
    return path


def strings(value, name):
    if not isinstance(value, list) or any(not isinstance(item, str) or not item for item in value):
        raise Invalid(f"{name} must be a list of nonempty strings")
    return value


def run(argv, cwd):
    proc = subprocess.run(argv, cwd=cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if proc.returncode:
        raise Invalid(f"check failed ({proc.returncode}): {' '.join(argv)}\n{proc.stdout[-2000:]}")
    return proc.stdout


def timestamp(value):
    if not isinstance(value, str):
        raise Invalid("comparison timestamps must be ISO 8601 strings")
    try:
        stamp = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as exc:
        raise Invalid("invalid comparison timestamp") from exc
    if stamp.tzinfo is None:
        raise Invalid("comparison timestamps need time zones")
    return stamp


def require_clean_tracked(root):
    for diff_args in (["git", "diff", "--quiet", "HEAD", "--"],
                      ["git", "diff", "--cached", "--quiet", "--"]):
        if subprocess.run(diff_args, cwd=root, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
            raise Invalid("tracked checkout changes prevent an exact-head validation result")


def main():
    if len(sys.argv) != 5 or sys.argv[1] in {"-h", "--help"}:
        print(__doc__.strip())
        return 0 if len(sys.argv) == 2 else 2
    root = Path(sys.argv[1]).resolve()
    if not root.is_dir():
        raise Invalid("checkout does not exist")
    require_clean_tracked(root)
    base, manifest_path, output_path = sys.argv[2:]
    manifest = json.loads(Path(manifest_path).read_text())
    if not isinstance(manifest, dict):
        raise Invalid("manifest must be an object")
    changed_bytes = subprocess.run(
        ["git", "diff", "--name-only", "-z", "--no-renames", f"{base}...HEAD", "--"],
        cwd=root, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if changed_bytes.returncode:
        raise Invalid(f"cannot diff base {base}: {changed_bytes.stderr.decode(errors='replace').strip()}")
    changed = sorted({part.decode("utf-8", "surrogateescape") for part in changed_bytes.stdout.split(b"\0") if part})
    if not changed:
        raise Invalid("no changed paths against base")
    changes = manifest.get("changes")
    allowed = {"code", "docs", "visible", "tooling", "phone-fixture"}
    if not isinstance(changes, dict) or set(changes) != set(changed):
        raise Invalid("changes must classify every changed path exactly once")
    for path, kinds in changes.items():
        if not isinstance(kinds, list) or not kinds or any(kind not in allowed for kind in kinds):
            raise Invalid(f"invalid change classes for {path}")
    nodes = strings(manifest.get("nodes", []), "nodes")
    symbols = strings(manifest.get("symbols", []), "symbols")
    needles = set(nodes + symbols)
    for path in changed:
        needles.add(path)
        needles.add(Path(path).name)
    selected = []
    for test in sorted((root / "tests").glob("*.test.sh")):
        data = test.read_text(errors="replace")
        rel = test.relative_to(root).as_posix()
        if rel in changed or any(needle in data for needle in needles):
            selected.append(rel)
    if not selected and not all(path.endswith((".md", ".rst", ".txt")) for path in changed):
        raise Invalid("no tests selected for changed code, nodes or symbols")
    docs_script = manifest.get("docs_pr_script")
    docs_path = relative_file(root, docs_script)
    if not os.access(docs_path, os.X_OK):
        raise Invalid("docs/PR script is not executable")

    visuals = manifest.get("visible_changes", [])
    tooling = manifest.get("tooling_changes", [])
    phone = manifest.get("phone_fixtures", [])
    for name, group in (("visible_changes", visuals), ("tooling_changes", tooling), ("phone_fixtures", phone)):
        if not isinstance(group, list) or any(not isinstance(item, dict) for item in group):
            raise Invalid(f"{name} must be a list of objects")
    for item in visuals:
        if item.get("change") not in changed or not item.get("ticket"):
            raise Invalid("visible comparison must name a changed path and ticket")
        for key in ("rendered", "reference"):
            path = relative_file(root, item.get(key))
            if path.suffix.lower() not in {".png", ".jpg", ".jpeg", ".webp"} or path.stat().st_size == 0:
                raise Invalid(f"{key} must be a nonempty image")
        if item.get("comparison") not in {"matches", "accepted-difference"}:
            raise Invalid("visible comparison needs a recorded verdict")
        if timestamp(item.get("compared_at")) >= timestamp(item.get("review_at")):
            raise Invalid("rendered frame must be compared before review")
    for item in tooling:
        if item.get("path") not in changed:
            raise Invalid("tooling smoke must name a changed path")
        command = strings(item.get("smoke"), "tooling smoke")
        relative_file(root, command[0])
    for item in phone:
        if item.get("path") not in changed or item.get("origin") != "real-player-save":
            raise Invalid("phone fixture must name a changed path and real-player-save origin")
        relative_file(root, item.get("saved_state"))
    for kind, entries in (("visible", visuals), ("tooling", tooling), ("phone-fixture", phone)):
        expected = {path for path, kinds in changes.items() if kind in kinds}
        field = "change" if kind == "visible" else "path"
        observed = [item.get(field) for item in entries]
        if expected != set(observed) or len(observed) != len(set(observed)):
            raise Invalid(f"{kind} evidence must cover each classified path exactly once")
    # Tooling is smoked first so downstream tests cannot rely on an untested path.
    for item in tooling:
        command = item["smoke"]
        executable = relative_file(root, command[0])
        run([str(executable), *command[1:]], root)
    if selected:
        runner = root / "bin/fm-test-run.sh"
        if runner.is_file() and os.access(runner, os.X_OK):
            run([str(runner), *selected], root)
        else:
            for path in selected:
                run(["bash", path], root)
    run([str(docs_path)], root)
    require_clean_tracked(root)
    head = run(["git", "rev-parse", "HEAD"], root).strip()
    result = {"base": base, "head": head, "changed_paths": changed, "selected_tests": selected,
              "counts": {"changed_paths": len(changed), "selected_tests": len(selected),
                         "visible_comparisons": len(visuals), "tooling_smokes": len(tooling),
                         "phone_saved_states": len(phone), "docs_pr_checks": 1}}
    Path(output_path).write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
    print(json.dumps(result["counts"], sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (Invalid, OSError, ValueError) as exc:
        sys.exit(f"fm-local-validation: {exc}")
