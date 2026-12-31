#!/usr/bin/env python3
"""Tests for the GPU pad result alerts. Pure logic: no pad, no evdev, no network.

Run: python3 -m unittest -v tools/proxmox/gpu-pad/test_gpu_pad_daemon.py
"""
import importlib.util
import os
import stat
import sys
import tempfile
import threading
import types
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))

# evdev is Linux-only and only imported inside main(); stub it anyway so an
# accidental top-level import would still load here.
sys.modules.setdefault("evdev", types.ModuleType("evdev"))
sys.modules.setdefault("evdev.ecodes", types.ModuleType("evdev.ecodes"))

_spec = importlib.util.spec_from_file_location("gpu_pad_daemon", os.path.join(HERE, "gpu_pad_daemon.py"))
daemon = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(daemon)
from gpu_pad.runner import run_command  # noqa: E402  (daemon put HERE on sys.path)


class DescribeResultTests(unittest.TestCase):
    def msg(self, result):
        return daemon.describe_result("GPU to Windows", result)

    def test_exit_zero_is_finished(self):
        self.assertEqual(self.msg(("done", 0, "ok")), ("GPU pad", "Finished: GPU to Windows"))

    def test_exit_three_is_refused_with_last_line(self):
        tail = "checking lock\nrental active on VM 201; not switching\n\n"
        self.assertEqual(self.msg(("done", 3, tail)),
                         ("GPU pad", "Refused: GPU to Windows - rental active on VM 201; not switching"))

    def test_exit_three_without_output(self):
        self.assertEqual(self.msg(("done", 3, "")), ("GPU pad", "Refused: GPU to Windows"))
        self.assertEqual(self.msg(("done", 3, "  \n \n")), ("GPU pad", "Refused: GPU to Windows"))

    def test_other_nonzero_is_failed_with_exit_code(self):
        self.assertEqual(self.msg(("done", 1, "boom")), ("GPU pad", "FAILED: GPU to Windows (exit 1)"))
        self.assertEqual(self.msg(("done", 2, "")), ("GPU pad", "FAILED: GPU to Windows (exit 2)"))

    def test_negative_returncode_signal(self):
        self.assertEqual(self.msg(("done", -9, "")), ("GPU pad", "FAILED: GPU to Windows (exit -9)"))

    def test_never_says_done_in_parens(self):
        for code in (1, 2, 3, 4, 127):
            self.assertNotIn("(done)", self.msg(("done", code, "x"))[1])

    def test_dry_busy_timeout_unchanged(self):
        self.assertEqual(self.msg(("dry", ["/x"])), ("GPU pad (dry run)", "Would run: GPU to Windows"))
        self.assertEqual(self.msg(("busy",)),
                         ("GPU pad", "Busy: another handoff is running, GPU to Windows not started"))
        self.assertEqual(self.msg(("timeout",)), ("GPU pad", "FAILED: GPU to Windows (timeout)"))

    def test_runner_refusal_keeps_failed_with_reason(self):
        self.assertEqual(self.msg(("refused", "program not allowed")),
                         ("GPU pad", "FAILED: GPU to Windows (refused: program not allowed)"))

    def test_last_line(self):
        self.assertEqual(daemon.last_line("a\nb\n\n  "), "b")
        self.assertEqual(daemon.last_line(None), "")


class EndToEndTests(unittest.TestCase):
    """Real subprocess through run_command, then the alert the daemon would send."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.lock = os.path.join(self.tmp.name, "lock")

    def tearDown(self):
        self.tmp.cleanup()

    def script(self, body):
        path = os.path.join(self.tmp.name, "gpu-to-test")
        with open(path, "w") as handle:
            handle.write("#!/bin/sh\n" + body + "\n")
        os.chmod(path, stat.S_IRWXU)
        return path

    def run_and_describe(self, body):
        path = self.script(body)
        result = run_command([path], {path}, self.lock, timeout=10)
        return result, daemon.describe_result("GPU to Test", result)

    def test_script_exit_3(self):
        result, alert = self.run_and_describe('echo "starting"; echo "lock held by gpu-to-salad" >&2; exit 3')
        self.assertEqual(result[:2], ("done", 3))
        self.assertEqual(alert[1], "Refused: GPU to Test - lock held by gpu-to-salad")

    def test_script_exit_0(self):
        self.assertEqual(self.run_and_describe("echo ok")[1][1], "Finished: GPU to Test")

    def test_script_exit_5(self):
        self.assertEqual(self.run_and_describe("exit 5")[1][1], "FAILED: GPU to Test (exit 5)")

    def test_run_in_background_sends_start_then_result(self):
        path = self.script('echo "VM 202 will not stop"; exit 3')
        sent = []
        done = threading.Event()

        def fake_notify(title, message):
            sent.append((title, message))
            if len(sent) == 2:
                done.set()

        command = types.SimpleNamespace(name="GPU to Test", argv=[path])
        settings = {"lock_path": self.lock, "run_timeout": 10}
        with mock.patch.object(daemon, "notify", fake_notify):
            daemon.run_in_background(command, {path}, settings, dry_run=False)
            self.assertTrue(done.wait(10))
        self.assertEqual(sent, [("GPU pad", "Starting: GPU to Test"),
                                ("GPU pad", "Refused: GPU to Test - VM 202 will not stop")])


if __name__ == "__main__":
    unittest.main()
