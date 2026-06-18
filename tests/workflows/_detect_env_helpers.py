#!/usr/bin/env python3
"""Helper for test_reusable_detect_environment.sh.

Reads reusable-detect-environment.yml, prints key=value lines that the
bash test asserts against. Avoids the bash -c / python -c quoting hell.
"""

import os
import sys
import yaml

workflow_path = os.environ["WORKFLOW"]
with open(workflow_path) as f:
    w = yaml.safe_load(f)

mode = sys.argv[1] if len(sys.argv) > 1 else "defaults"

inputs = w[True]["workflow_call"]["inputs"]
outputs = w[True]["workflow_call"]["outputs"]

if mode == "defaults":
    for k in [
        "branch-pattern",
        "gcp_region",
        "phase",
        "machine_type",
        "disk_size",
        "max_connections",
        "create_vpc",
    ]:
        val = inputs.get(k, {}).get("default", "<missing>")
        print(f"{k}={val}")
elif mode == "counts":
    print(f"input_count={len(inputs)}")
    print(f"output_count={len(outputs)}")
elif mode == "create_vpc_type":
    print(f"type={inputs['create_vpc']['type']}")
elif mode == "output_keys":
    for k in sorted(outputs.keys()):
        print(k)
elif mode == "input_keys":
    for k in sorted(inputs.keys()):
        print(k)
else:
    sys.exit(f"unknown mode: {mode}")
