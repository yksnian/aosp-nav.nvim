#!/usr/bin/env python3
"""collect_aosp_jars.py - collect Soong jar artifacts for cross-project fallback.

The destination mirrors the Soong intermediates layout WITHOUT the leading
"out/" component:
    <fallback_dir>/soong/.intermediates/<module>/<variant>/<tag>/<jar>
That layout is consumed directly by lua/aosp-nav/java/fallback_jars.lua via
core/scanner.lua scan_base().

Filtering rules (aligned with lua/aosp-nav/defaults.lua and core/scanner.lua):
  variant : android_common preferred, android_common_apexNN fallback;
            host/product variants excluded
  buckets : javac/kotlinc = own-source artifacts, always kept (mixed
            Java/Kotlin modules keep both); combined/turbine* = fallback
            bucket, one per module only when the module has no own artifact
  norm    : <name>.impl stripped to <name> for dedup
  exclude : */repackaged-jarjar/*, */jarjar/*, development/, module names
            with stubs/-stub/-headers, R/lint/dex/srcjars/kapt/jrt-fs jars
  pre-jarjar: a <base>-pre-jarjar artifact is kept only when <base> has none

Usage:
    collect_aosp_jars.py <aosp_root> <fallback_dir>

The destination is replaced atomically: jars are written into a staging
directory, manifest.json is written there last, and only then is the live
destination swapped. A failure leaves the previous destination untouched.
A non-blocking fcntl.flock prevents two editors from collecting concurrently.
"""

import fcntl
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
from datetime import datetime, timezone

SOONG_EXCLUDE_JARS = re.compile(
    r"(R\.jar$|stubs\.jar$|lint\.jar$|dex\.jar$|srcjars[0-9]+\.jar$|kapt-.*\.jar$|jrt-fs\.jar$)"
)
SOONG_OWN_TAGS = frozenset({"javac", "kotlinc"})
SOONG_TAG_PRIORITY = {"combined": 1, "turbine-combined": 2, "turbine": 3}
APEX_VARIANT_PREFIX = "android_common_apex"


def log(msg: str) -> None:
    """Progress goes to stderr so stdout stays a clean five-line summary."""
    print(msg, file=sys.stderr, flush=True)


def fb_rank(tag: str) -> int:
    return SOONG_TAG_PRIORITY.get(tag, len(SOONG_TAG_PRIORITY) + 1)


def iter_jars(base: str):
    """Yield absolute .jar file paths below base, in byte-sorted rel order."""
    found = []
    base_bytes = os.fsencode(base)
    stack = [base_bytes]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    p = entry.path
                    if entry.is_dir(follow_symlinks=False):
                        stack.append(p)
                    elif entry.name.endswith(b".jar") and entry.is_file(follow_symlinks=False):
                        found.append(p)
        except OSError:
            continue
    found.sort()
    base_slash = base_bytes + b"/"
    for p in found:
        if p.startswith(base_slash):
            yield os.fsdecode(p), os.fsdecode(p[len(base_slash) :])


def human_size(n: int) -> str:
    val = float(n)
    for unit in ("B", "K", "M", "G"):
        if val < 1024 or unit == "G":
            return f"{val:.0f}{unit}" if unit != "B" else f"{val:.0f}B"
        val /= 1024
    return f"{val:.0f}G"


def collect_candidates(soong_dir: str):
    """Apply the Soong variant/bucket rules; return (selected, skipped, missing)."""
    own_rank = {}  # (module, tag) -> (rank, abs, dest_rel)
    own_mods = set()
    fb_rank_map = {}  # module -> (rank, abs, dest_rel)
    pre_jarjar = {}  # module -> (base_module, abs, dest_rel)
    skipped = 0
    missing = 0

    for abs_path, rel in iter_jars(soong_dir):
        if "/repackaged-jarjar/" in abs_path or "/jarjar/" in abs_path:
            continue
        if rel.startswith("development/"):
            continue
        if SOONG_EXCLUDE_JARS.search(abs_path.rsplit("/", 1)[-1]):
            skipped += 1
            continue

        parts = rel.split("/")
        n = len(parts)
        j = n - 2
        vr = None
        while j >= 0:
            comp = parts[j]
            if comp == "android_common":
                vr = 0
                break
            if comp.startswith(APEX_VARIANT_PREFIX):
                vr = 1
                break
            j -= 1
        if vr is None or j < 2:
            skipped += 1
            continue

        mod = parts[j - 1]
        if mod.endswith(".impl"):
            mod = mod[: -len(".impl")]
        if "stubs" in mod or mod.endswith("-stub") or "-headers" in mod:
            skipped += 1
            continue

        typ = parts[j + 1] if j < n - 2 else ""
        if not os.path.isfile(abs_path):
            missing += 1
            continue

        dest_rel = "soong/.intermediates/" + rel
        if mod.endswith("-pre-jarjar"):
            pre_jarjar[mod] = (mod[: -len("-pre-jarjar")], abs_path, dest_rel)
            continue

        if typ in SOONG_OWN_TAGS:
            key = (mod, typ)
            rank = vr * 100
            prev = own_rank.get(key)
            if prev is None or rank < prev[0]:
                own_rank[key] = (rank, abs_path, dest_rel)
                own_mods.add(mod)
        else:
            rank = vr * 100 + fb_rank(typ)
            prev = fb_rank_map.get(mod)
            if prev is None or rank < prev[0]:
                fb_rank_map[mod] = (rank, abs_path, dest_rel)

    selected = {}
    for (mod, _tag), (_rank, abs_path, dest_rel) in own_rank.items():
        selected[abs_path] = dest_rel
    for mod, (_rank, abs_path, dest_rel) in fb_rank_map.items():
        if mod not in own_mods:
            selected[abs_path] = dest_rel
    for mod, (base_mod, abs_path, dest_rel) in pre_jarjar.items():
        if (
            (base_mod, "javac") not in own_rank
            and (base_mod, "kotlinc") not in own_rank
            and base_mod not in fb_rank_map
        ):
            selected[abs_path] = dest_rel
    return selected, skipped, missing


def compute_digest(stage_dir: str) -> str:
    """SHA-256 over LC_ALL=C-sorted '<rel>\\t<size>\\n' lines of staged jars."""
    rows = []
    base_bytes = os.fsencode(stage_dir) + b"/"
    stack = [os.fsencode(os.path.join(stage_dir, "soong"))]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    if entry.is_dir(follow_symlinks=False):
                        stack.append(entry.path)
                    elif entry.name.endswith(b".jar") and entry.is_file(follow_symlinks=False):
                        rel = entry.path[len(base_bytes) :]
                        rows.append((rel, os.stat(entry.path).st_size))
        except OSError:
            continue
    rows.sort(key=lambda r: r[0])
    payload = b"".join(rel + b"\t" + str(size).encode("ascii") + b"\n" for rel, size in rows)
    return hashlib.sha256(payload).hexdigest()


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(f"usage: {argv[0]} <aosp_root> <fallback_dir>", file=sys.stderr)
        return 2
    aosp_root, fallback_dir = argv[1], argv[2]
    soong_dir = os.path.join(aosp_root, "out", "soong", ".intermediates")
    if not os.path.isdir(aosp_root):
        print(f"ERROR: AOSP root not found: {aosp_root}", file=sys.stderr)
        return 1
    if not os.path.isdir(soong_dir):
        print(f"ERROR: no soong intermediates under: {aosp_root}", file=sys.stderr)
        return 1

    parent = os.path.dirname(os.path.abspath(fallback_dir)) or "."
    os.makedirs(parent, exist_ok=True)

    lock_fd = os.open(os.path.join(parent, ".aosp-nav-collect.lock"), os.O_CREAT | os.O_RDWR, 0o666)
    try:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(
                f"ERROR: another jar collection is in progress for {fallback_dir}",
                file=sys.stderr,
            )
            return 3

        log("=== AOSP jar collect ===")
        log(f"  root : {aosp_root}")
        log(f"  dest : {fallback_dir}")
        log(f"  Scanning Soong: {soong_dir}")

        selected, skipped, missing = collect_candidates(soong_dir)
        stage_dir = tempfile.mkdtemp(prefix=".aosp-nav-stage.", dir=parent)
        prev_dir = os.path.join(parent, f".aosp-nav-prev.{os.getpid()}")
        swapped = False
        try:
            count = 0
            written_bytes = 0
            for abs_path, dest_rel in selected.items():
                target = os.path.join(stage_dir, dest_rel)
                os.makedirs(os.path.dirname(target), exist_ok=True)
                shutil.copyfile(abs_path, target)
                count += 1
                written_bytes += os.path.getsize(target)
                if count <= 50 or count % 200 == 0:
                    log(f"  [{count}] {dest_rel}")

            digest = compute_digest(stage_dir)
            ninja = os.path.join(aosp_root, "out", "soong", "build.ninja")
            source_stamp = int(os.stat(ninja).st_mtime) if os.path.isfile(ninja) else None
            manifest = {
                "version": 1,
                "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                "count": count,
                "digest": digest,
                "source_root": aosp_root,
                "source_stamp": source_stamp,
            }
            with open(os.path.join(stage_dir, "manifest.json"), "w", encoding="utf-8") as f:
                json.dump(manifest, f, indent=2)
                f.write("\n")

            # Publish only after all jars and manifest.json are complete.
            if os.path.lexists(fallback_dir):
                os.rename(fallback_dir, prev_dir)
            try:
                os.rename(stage_dir, fallback_dir)
                stage_dir = ""
                swapped = True
            except OSError:
                if os.path.isdir(prev_dir) or os.path.islink(prev_dir):
                    os.rename(prev_dir, fallback_dir)
                    prev_dir = ""
                raise

            print("  collected : %d (soong: %d)" % (count, count))
            print("  skipped   : %d" % skipped)
            print("  missing   : %d" % missing)
            print("  digest    : %s" % digest)
            print("  size      : %s" % human_size(written_bytes))
            return 0
        finally:
            if stage_dir and os.path.isdir(stage_dir):
                shutil.rmtree(stage_dir, ignore_errors=True)
            if swapped and (os.path.isdir(prev_dir) or os.path.islink(prev_dir)):
                shutil.rmtree(prev_dir, ignore_errors=True)
    finally:
        os.close(lock_fd)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
