#!/usr/bin/env python3
"""Build Cloud Run Job overrides JSON from args and env_vars."""

import sys
import json

args = json.loads(sys.argv[1]) if len(sys.argv) > 1 else []
env_vars = json.loads(sys.argv[2]) if len(sys.argv) > 2 else {}

container = {}
if args:
    container["args"] = args
if env_vars:
    container["env"] = [{"name": k, "value": v} for k, v in env_vars.items()]

overrides = {}
if container:
    overrides["overrides"] = {"containerOverrides": container}

print(json.dumps(overrides))
