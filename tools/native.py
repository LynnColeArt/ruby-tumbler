#!/usr/bin/env python3
"""Build and verify the bounded native compiler experiment in Docker."""

import argparse
import os
import json
import statistics
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
IMAGE = "tumbler-native-dev:local"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("image", "compile", "verify", "benchmark", "strings", "rendering", "materialization", "bytesize", "materialization-check"))
    parser.add_argument("--source", default="examples/arithmetic.rb", help="source within project")
    parser.add_argument("--output", default="build/native", help="output directory within project")
    parser.add_argument("--jit", choices=("off", "yjit", "zjit"), default="off", help="benchmark runtime JIT")
    args = parser.parse_args()
    if args.jit != "off" and args.action not in ("benchmark", "strings", "rendering", "materialization", "bytesize"):
        parser.error("--jit applies only to benchmarks")
    if args.action == "image":
        subprocess.run(["docker", "build", "-f", "Dockerfile.native", "-t", IMAGE, "."],
                       cwd=ROOT, check=True)
        return
    paths = []
    for raw in (args.source, args.output):
        path = (ROOT / raw).resolve()
        if not path.is_relative_to(ROOT):
            parser.error("source and output paths must be within the project")
        paths.append(str(path.relative_to(ROOT)))
    source, output = paths
    if args.action == "compile":
        command = ["ruby", "compiler/tumbler.rb", source, output]
    elif args.action == "verify":
        command = ["ruby", "tests/native/verify.rb"]
    elif args.action == "materialization-check":
        command = ["ruby", "experiments/materialization_semantics.rb", output]
    else:
        flags = [] if args.jit == "off" else [f"--{args.jit}"]
        report = "benchmarks/results/native.json" if args.jit == "off" else f"benchmarks/results/native-{args.jit}.json"
        command = ["ruby", *flags, "benchmarks/native.rb", output, report]
    image_id = subprocess.check_output(
        ["docker", "image", "inspect", "--format", "{{.Id}}", IMAGE], text=True).strip()
    container = [
        "docker", "run", "--rm", "--network", "none", "--read-only",
        "--tmpfs", "/tmp:rw,nosuid,size=128m", "--memory", "1g", "--pids-limit", "128",
        "--user", f"{os.getuid()}:{os.getgid()}",
        "--env", f"TUMBLER_BUILD_IMAGE={image_id}",
        "--mount", f"type=bind,source={ROOT},target=/tumbler",
        IMAGE,
    ]
    if args.action not in ("strings", "rendering", "materialization", "bytesize"):
        subprocess.run([*container, *command], check=True)
        return
    flags = [] if args.jit == "off" else [f"--{args.jit}"]
    samples = []
    scenarios = {
        "strings": ("small", "medium"),
        "rendering": ("small", "medium", "interpolate_small", "interpolate_medium"),
        "materialization": ("small", "medium", "flat_small", "flat_medium"),
        "bytesize": ("small", "medium", "large", "flat_small", "flat_medium", "flat_large",
                     "materialize_small", "materialize_medium", "materialize_large"),
    }[args.action]
    for scenario in scenarios:
        for repeat in range(3):
            for implementation in (("ruby", "native") if repeat % 2 == 0 else ("native", "ruby")):
                result = subprocess.run([*container, "ruby", *flags, f"benchmarks/{args.action}.rb",
                                         output, implementation, scenario],
                                        capture_output=True, text=True, check=True, timeout=120)
                sample = json.loads(result.stdout)
                sample["repeat"] = repeat + 1
                samples.append(sample)
                print(f"{scenario}/{implementation} {repeat + 1}/3: "
                      f"{sample['metrics']['wall_ns'] / 1e6:.2f} ms", file=sys.stderr)
    medians = {}
    for scenario in scenarios:
        for implementation in ("ruby", "native"):
            group = [sample for sample in samples if sample["scenario"] == scenario
                     and sample["implementation"] == implementation]
            medians[f"{scenario}/{implementation}"] = {
                key: statistics.median(sample["metrics"][key] for sample in group)
                for key in group[0]["metrics"]}
    report_path = ROOT / f"benchmarks/results/{args.action}-{args.jit}.json"
    report_path.parent.mkdir(parents=True, exist_ok=True)
    report_path.write_text(json.dumps({
        "schema_version": 1,
        "configuration": {"fresh_process_per_sample": True, "order": "alternating",
                          "jit": args.jit, "container_memory_limit_bytes": 1024**3,
                          "pids_limit": 128, "network": "none", "image": image_id},
        "samples": samples, "medians": medians,
    }, indent=2) + "\n")
    print(json.dumps(medians, indent=2))
    print(f"Saved {report_path}")


if __name__ == "__main__":
    try:
        main()
    except FileNotFoundError:
        print("native: Docker is required", file=sys.stderr)
        sys.exit(2)
    except subprocess.CalledProcessError as error:
        if error.stderr:
            print(error.stderr, file=sys.stderr, end="")
        sys.exit(error.returncode)
    except subprocess.TimeoutExpired as error:
        print(f"native: benchmark exceeded {error.timeout} seconds", file=sys.stderr)
        sys.exit(2)
