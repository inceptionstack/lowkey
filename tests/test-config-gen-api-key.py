#!/usr/bin/env python3
"""Regression test: config-gen.py api-key mode must use the real Anthropic
model IDs for the 4.6 generation (no date suffix).

Usage: python3 tests/test-config-gen-api-key.py
Exit: 0 if the generated config uses valid IDs, 1 otherwise.
"""
import json
import os
import subprocess
import sys
import tempfile

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                      "packs", "openclaw", "resources", "config-gen.py")

home = tempfile.mkdtemp()
os.makedirs(os.path.join(home, ".openclaw"))
env = dict(os.environ, HOME=home)
subprocess.run(
    [sys.executable, SCRIPT, "us-east-1", "global.anthropic.claude-sonnet-4-6",
     "3001", "tok", "api-key", "", "", "", "sk-test-key"],
    env=env, check=True, capture_output=True)

with open(os.path.join(home, ".openclaw", "openclaw.json")) as f:
    cfg = json.load(f)

defaults = cfg["agents"]["defaults"]["model"]
primary = defaults["primary"]
fallbacks = defaults["fallbacks"]

expected_primary = "anthropic/claude-sonnet-4-6"
expected_fallback = "anthropic/claude-opus-4-6"

failures = []
if primary != expected_primary:
    failures.append(f"expected primary model {expected_primary!r}, got {primary!r}")
if expected_fallback not in fallbacks:
    failures.append(f"expected fallback model {expected_fallback!r} in {fallbacks!r}")

for msg in failures:
    print(f"FAIL: {msg}")
if failures:
    sys.exit(1)
print("OK: api-key mode uses claude-sonnet-4-6 / claude-opus-4-6")
