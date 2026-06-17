#!/usr/bin/env python3
"""
test_import.py — Unit tests for the import manifest action.

Tests cover:
- Manifest parsing (JSON and YAML)
- Variable expansion (curly {var} in id, ${ENV} in variables)
- Idempotency: resources already in state are skipped
- Idempotency: missing state file is treated as empty
- Failure path: import errors are captured with the address
- Manifest validation (missing fields, wrong types)

Run with either:
    python3 test_import.py
    python3 -m pytest test_import.py -v
"""

import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from subprocess import CompletedProcess
from unittest.mock import patch

SCRIPT = Path(__file__).parent / "import.py"
SPEC = importlib.util.spec_from_file_location("import_manifest", SCRIPT)
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)


def _run_main(argv, **env_overrides):
    """Run mod.main() with patched argv, return (rc, stdout)."""
    saved_argv = sys.argv
    saved_env = {k: os.environ.get(k) for k in env_overrides}
    sys.argv = argv
    os.environ.update(env_overrides)
    buf = io.StringIO()
    try:
        with redirect_stdout(buf):
            try:
                rc = mod.main()
            except SystemExit as e:
                rc = e.code if isinstance(e.code, int) else 1
        return rc, buf.getvalue()
    finally:
        sys.argv = saved_argv
        for k, v in saved_env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


class TestLoadManifest(unittest.TestCase):
    def test_load_json_manifest(self):
        with tempfile.NamedTemporaryFile(mode="w", suffix=".json", delete=False) as f:
            json.dump({"imports": [{"resource": "a.b", "id": "c"}]}, f)
            path = Path(f.name)
        try:
            data = mod.load_manifest(path)
            self.assertEqual(data, {"imports": [{"resource": "a.b", "id": "c"}]})
        finally:
            path.unlink()

    def test_load_yaml_manifest(self):
        yaml_text = (
            "imports:\n"
            "  - resource: a.b\n"
            "    id: c\n"
            "  - resource: d.e\n"
            "    id: f\n"
        )
        with tempfile.NamedTemporaryFile(mode="w", suffix=".yml", delete=False) as f:
            f.write(yaml_text)
            path = Path(f.name)
        try:
            data = mod.load_manifest(path)
            self.assertIn("imports", data)
            self.assertEqual(len(data["imports"]), 2)
        finally:
            path.unlink()

    def test_load_missing_manifest_exits_2(self):
        with self.assertRaises(SystemExit) as cm:
            mod.load_manifest(Path("/nonexistent/path.json"))
        self.assertEqual(cm.exception.code, 2)

    def test_load_invalid_json_exits_2(self):
        with tempfile.NamedTemporaryFile(mode="w", suffix=".json", delete=False) as f:
            f.write("not json")
            path = Path(f.name)
        try:
            with self.assertRaises(SystemExit) as cm:
                mod.load_manifest(path)
            self.assertEqual(cm.exception.code, 2)
        finally:
            path.unlink()

    def test_load_missing_imports_key_exits_2(self):
        with tempfile.NamedTemporaryFile(mode="w", suffix=".json", delete=False) as f:
            json.dump({"resources": []}, f)
            path = Path(f.name)
        try:
            with self.assertRaises(SystemExit) as cm:
                mod.load_manifest(path)
            self.assertEqual(cm.exception.code, 2)
        finally:
            path.unlink()


class TestParseEntry(unittest.TestCase):
    def test_minimal(self):
        e = mod.parse_entry({"resource": "a.b", "id": "c"}, 0)
        self.assertIsNotNone(e)
        self.assertEqual(e["resource"], "a.b")
        self.assertEqual(e["id"], "c")
        self.assertEqual(e["condition"], "import_if_exists")

    def test_missing_resource(self):
        self.assertIsNone(mod.parse_entry({"id": "c"}, 0))

    def test_missing_id(self):
        self.assertIsNone(mod.parse_entry({"resource": "a.b"}, 0))

    def test_curly_expansion(self):
        os.environ["GCP_PROJECT"] = "my-proj"
        e = mod.parse_entry(
            {
                "resource": "google_compute_network.test",
                "id": "projects/{project_id}/global/networks/{name}",
                "variables": {"project_id": "${GCP_PROJECT}", "name": "my-vpc"},
            },
            0,
        )
        self.assertIsNotNone(e)
        self.assertEqual(e["id"], "projects/my-proj/global/networks/my-vpc")

    def test_env_only_expansion(self):
        os.environ["GCP_PROJECT"] = "env-proj"
        e = mod.parse_entry(
            {
                "resource": "a.b",
                "id": "projects/${GCP_PROJECT}/net",
            },
            0,
        )
        self.assertEqual(e["id"], "projects/env-proj/net")

    def test_undeclared_curly_kept_with_warning(self):
        # Capture warnings via redirect
        buf = io.StringIO()
        with redirect_stdout(buf):
            e = mod.parse_entry(
                {
                    "resource": "a.b",
                    "id": "projects/{undeclared}/x",
                    "variables": {},
                },
                0,
            )
        self.assertIsNotNone(e)
        self.assertIn("{undeclared}", e["id"])
        # Warning was emitted
        self.assertIn("undeclared", buf.getvalue())

    def test_unsupported_condition_defaults(self):
        e = mod.parse_entry(
            {
                "resource": "a.b",
                "id": "c",
                "condition": "do_something_else",
            },
            0,
        )
        self.assertEqual(e["condition"], "import_if_exists")

    def test_non_object_skipped(self):
        self.assertIsNone(mod.parse_entry("not a dict", 0))


class TestResourceInState(unittest.TestCase):
    def test_empty_returns_false(self):
        with tempfile.TemporaryDirectory() as td:
            with patch.object(
                mod.subprocess,
                "run",
                return_value=CompletedProcess(
                    ["terraform", "state", "list"],
                    0,
                    stdout="",
                    stderr="",
                ),
            ):
                self.assertFalse(mod.resource_in_state(Path(td), "any.address"))

    def test_present(self):
        with tempfile.TemporaryDirectory() as td:
            with patch.object(
                mod.subprocess,
                "run",
                return_value=CompletedProcess(
                    ["terraform", "state", "list"],
                    0,
                    stdout="google_compute_network.test\n",
                    stderr="",
                ),
            ):
                self.assertTrue(
                    mod.resource_in_state(Path(td), "google_compute_network.test")
                )
                self.assertFalse(mod.resource_in_state(Path(td), "not.in.state"))

    def test_error_treated_as_empty(self):
        with tempfile.TemporaryDirectory() as td:
            with patch.object(
                mod.subprocess,
                "run",
                return_value=CompletedProcess(
                    ["terraform", "state", "list"],
                    1,
                    stdout="",
                    stderr="No state file",
                ),
            ):
                self.assertFalse(mod.resource_in_state(Path(td), "any.address"))


class TestDoImport(unittest.TestCase):
    def test_success(self):
        with tempfile.TemporaryDirectory() as td:
            with patch.object(
                mod.subprocess,
                "run",
                return_value=CompletedProcess(
                    ["terraform", "import", "a.b", "c"],
                    0,
                    stdout="ok",
                    stderr="",
                ),
            ):
                self.assertTrue(mod.do_import(Path(td), "a.b", "c", ""))

    def test_failure(self):
        with tempfile.TemporaryDirectory() as td:
            with patch.object(
                mod.subprocess,
                "run",
                return_value=CompletedProcess(
                    ["terraform", "import", "a.b", "c"],
                    1,
                    stdout="",
                    stderr="Error",
                ),
            ):
                self.assertFalse(mod.do_import(Path(td), "a.b", "c", ""))


class TestEndToEnd(unittest.TestCase):
    def test_idempotency_all_already_in_state(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            manifest = td_path / "manifest.json"
            manifest.write_text(
                json.dumps({"imports": [{"resource": "a.b", "id": "c"}]})
            )
            with patch.object(
                mod.subprocess,
                "run",
                return_value=CompletedProcess(
                    ["terraform", "state", "list"],
                    0,
                    stdout="a.b\n",
                    stderr="",
                ),
            ):
                rc, output = _run_main(
                    [
                        "import.py",
                        str(manifest),
                        str(td_path),
                        "",
                    ]
                )
                self.assertEqual(rc, 0)
                self.assertIn("Already present: 1", output)
                self.assertIn("Imported:        0", output)

    def test_partial_failure(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            manifest = td_path / "manifest.json"
            manifest.write_text(
                json.dumps(
                    {
                        "imports": [
                            {"resource": "a.b", "id": "c"},
                            {"resource": "d.e", "id": "f"},
                        ]
                    }
                )
            )

            def fake_run(cmd, **kwargs):
                if "state" in cmd and "list" in cmd:
                    return CompletedProcess(cmd, 0, stdout="", stderr="")
                if "import" in cmd:
                    if "a.b" in cmd:
                        return CompletedProcess(cmd, 0, stdout="ok", stderr="")
                    return CompletedProcess(cmd, 1, stdout="", stderr="Error: bad")
                return CompletedProcess(cmd, 0, stdout="", stderr="")

            with patch.object(mod.subprocess, "run", side_effect=fake_run):
                rc, output = _run_main(
                    [
                        "import.py",
                        str(manifest),
                        str(td_path),
                        "",
                    ]
                )
                self.assertEqual(rc, 1)
                self.assertIn("Imported:        1", output)
                self.assertIn("Failed:          1", output)
                self.assertIn("d.e", output)


if __name__ == "__main__":
    # Use pytest if available, otherwise fall back to unittest.
    try:
        import pytest

        sys.exit(pytest.main([__file__, "-v"]))
    except ImportError:
        unittest.main(verbosity=2)
