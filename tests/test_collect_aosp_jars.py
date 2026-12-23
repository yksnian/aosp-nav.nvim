#!/usr/bin/env python3
"""Standalone tests for scripts/collect_aosp_jars.py (stdlib unittest only)."""

import fcntl
import hashlib
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "collect_aosp_jars.py"
spec = importlib.util.spec_from_file_location("collect_aosp_jars", str(SCRIPT))
collect = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(collect)


def make_jar(path: Path, content: bytes = b"jar") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content)


class CollectCandidatesTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="aosp-nav-py-test-")
        self.base = Path(self.tmp) / "out" / "soong" / ".intermediates"
        self.base.mkdir(parents=True)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_own_fallback_buckets_and_filters(self):
        base = self.base
        own = base / "frameworks/base/framework/android_common/javac/framework.jar"
        own_kotlin = base / "frameworks/base/framework/android_common/kotlinc/framework.jar"
        own_apex = base / "frameworks/base/framework/android_common_apex31/javac/framework.jar"
        fallback = base / "frameworks/base/other/android_common/combined/other.jar"
        fallback_turbine = base / "frameworks/base/other/android_common/turbine/other.jar"
        host = base / "frameworks/base/other/linux_glibc_common/javac/other.jar"
        stub = base / "frameworks/base/other-stub/android_common/javac/other.jar"
        r_jar = base / "frameworks/base/other/android_common/javac/R.jar"
        jarjar = base / "external/foo/android_common/repackaged-jarjar/foo.jar"
        dev = base / "development/tools/x/android_common/javac/x.jar"
        pre_ok = base / "external/bar-pre-jarjar/android_common/javac/bar-pre-jarjar.jar"
        pre_dup = base / "external/baz-pre-jarjar/android_common/javac/baz-pre-jarjar.jar"
        baz = base / "external/baz/android_common/javac/baz.jar"
        for p in (
            own,
            own_kotlin,
            own_apex,
            fallback,
            fallback_turbine,
            host,
            stub,
            r_jar,
            jarjar,
            dev,
            pre_ok,
            pre_dup,
            baz,
        ):
            make_jar(p)

        selected, skipped, missing = collect.collect_candidates(str(base))
        dests = set(selected.values())
        self.assertEqual(missing, 0)
        self.assertGreater(skipped, 0)
        self.assertIn("soong/.intermediates/" + str(own.relative_to(base)), dests)
        self.assertIn("soong/.intermediates/" + str(own_kotlin.relative_to(base)), dests)
        self.assertNotIn("soong/.intermediates/" + str(own_apex.relative_to(base)), dests)
        self.assertIn("soong/.intermediates/" + str(fallback.relative_to(base)), dests)
        self.assertNotIn("soong/.intermediates/" + str(fallback_turbine.relative_to(base)), dests)
        for excluded in (host, stub, r_jar, jarjar, dev, pre_dup):
            self.assertNotIn("soong/.intermediates/" + str(excluded.relative_to(base)), dests)
        self.assertIn("soong/.intermediates/" + str(pre_ok.relative_to(base)), dests)
        self.assertIn("soong/.intermediates/" + str(baz.relative_to(base)), dests)
        self.assertEqual(len(dests), 5)


class CollectMainTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="aosp-nav-py-main-")
        self.aosp = Path(self.tmp) / "aosp"
        self.base = self.aosp / "out" / "soong" / ".intermediates"
        self.base.mkdir(parents=True)
        self.dest = Path(self.tmp) / "backup"
        self.j1 = self.base / "frameworks/base/framework/android_common/javac/framework.jar"
        self.j2 = self.base / "libcore/core-oj/android_common/combined/core-oj.jar"
        make_jar(self.j1, b"framework-content")
        make_jar(self.j2, b"core-content")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def run_script(self, *args):
        return subprocess.run(
            [sys.executable, str(SCRIPT), *map(str, args)],
            capture_output=True,
            text=True,
        )

    def expected_digest(self):
        rows = sorted(
            [
                ("soong/.intermediates/frameworks/base/framework/android_common/javac/framework.jar", 17),
                ("soong/.intermediates/libcore/core-oj/android_common/combined/core-oj.jar", 12),
            ]
        )
        payload = "".join(f"{rel}\t{size}\n" for rel, size in rows).encode("utf-8")
        return hashlib.sha256(payload).hexdigest()

    def test_manifest_layout_digest_and_no_residue(self):
        proc = self.run_script(self.aosp, self.dest)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        manifest = json.loads((self.dest / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["version"], 1)
        self.assertEqual(manifest["count"], 2)
        self.assertEqual(manifest["digest"], self.expected_digest())
        self.assertEqual(manifest["source_root"], str(self.aosp))
        self.assertIsNone(manifest["source_stamp"])
        self.assertRegex(manifest["generated_at"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
        rel1 = "soong/.intermediates/frameworks/base/framework/android_common/javac/framework.jar"
        self.assertEqual((self.dest / rel1).read_bytes(), b"framework-content")
        self.assertEqual(proc.stdout.strip().splitlines()[-1].startswith("  size"), True)
        leftovers = [p.name for p in Path(self.tmp).iterdir() if p.name.startswith(".aosp-nav-")]
        self.assertEqual(leftovers, [".aosp-nav-collect.lock"], "no stage/prev residue")

    def test_lock_conflict_exits_3(self):
        lock_path = Path(self.tmp) / ".aosp-nav-collect.lock"
        fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o666)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            proc = self.run_script(self.aosp, self.dest)
            self.assertEqual(proc.returncode, 3)
            self.assertIn("another jar collection is in progress", proc.stderr)
            self.assertFalse(self.dest.exists())
        finally:
            os.close(fd)

    def test_failure_preserves_previous_destination(self):
        self.assertEqual(self.run_script(self.aosp, self.dest).returncode, 0)
        old_manifest = (self.dest / "manifest.json").read_text(encoding="utf-8")
        bad = Path(self.tmp) / "unbuilt"
        bad.mkdir()
        proc = self.run_script(bad, self.dest)
        self.assertEqual(proc.returncode, 1)
        self.assertEqual((self.dest / "manifest.json").read_text(encoding="utf-8"), old_manifest)
        leftovers = [p.name for p in Path(self.tmp).iterdir() if p.name.startswith(".aosp-nav-prev")]
        self.assertEqual(leftovers, [])

    def test_source_stamp_from_build_ninja(self):
        ninja = self.aosp / "out" / "soong" / "build.ninja"
        ninja.write_text("# build\n", encoding="utf-8")
        os.utime(ninja, (1700000000, 1700000000))
        self.assertEqual(self.run_script(self.aosp, self.dest).returncode, 0)
        manifest = json.loads((self.dest / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["source_stamp"], 1700000000)

    def test_usage_error(self):
        proc = self.run_script()
        self.assertEqual(proc.returncode, 2)
        self.assertIn("usage:", proc.stderr)


if __name__ == "__main__":
    unittest.main()
