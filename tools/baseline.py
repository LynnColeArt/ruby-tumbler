#!/usr/bin/env python3
"""Measure CRuby workloads; no third-party Python dependencies."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
CASES = ("serialization", "array_pipeline", "generated_accessor")


def positive(text):
    value = int(text)
    if value <= 0:
        raise argparse.ArgumentTypeError("must be positive")
    return value


def nonnegative(text):
    value = int(text)
    if value < 0:
        raise argparse.ArgumentTypeError("must be nonnegative")
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    runtime = parser.add_mutually_exclusive_group()
    runtime.add_argument("--ruby", default="ruby", help="local Ruby executable")
    runtime.add_argument("--docker-image", help="Ruby image, preferably pinned by digest")
    parser.add_argument("--case", choices=CASES)
    parser.add_argument("--iterations", type=positive, default=20000)
    parser.add_argument("--warmup", type=nonnegative, default=1000)
    parser.add_argument("--repeats", type=positive, default=3)
    parser.add_argument("--timeout", type=positive, default=120, help="seconds per process")
    parser.add_argument("--output", type=Path, default=ROOT / "benchmarks/results/baseline.json")
    args = parser.parse_args()

    if args.docker_image:
        prefix = [
            "docker", "run", "--rm", "--network", "none", "--read-only",
            "--memory", "512m", "--pids-limit", "128",
            "--mount", f"type=bind,source={ROOT},target=/tumbler,readonly",
            args.docker_image, "ruby", "/tumbler/benchmarks/workloads/baseline.rb",
        ]
        environment = {
            "kind": "docker", "image": args.docker_image,
            "memory_limit_bytes": 512 * 1024 * 1024,
            "pids_limit": 128, "network": "none", "root_read_only": True,
        }
    else:
        prefix = [args.ruby, str(ROOT / "benchmarks/workloads/baseline.rb")]
        environment = {
            "kind": "host", "ruby_executable": args.ruby,
            "rubyopt": os.environ.get("RUBYOPT"),
        }

    samples = []
    for case in (args.case,) if args.case else CASES:
        expected_checksum = None
        expected_runtime = None
        for repeat in range(args.repeats):
            command = prefix + [case, str(args.iterations), str(args.warmup)]
            try:
                result = subprocess.run(command, capture_output=True, text=True,
                                        timeout=args.timeout, check=True)
                sample = json.loads(result.stdout)
            except FileNotFoundError as error:
                raise RuntimeError(f"Runtime executable missing: {error.filename}. "
                                   "Install Ruby or use --docker-image.") from error
            except subprocess.TimeoutExpired as error:
                raise RuntimeError(f"{case} exceeded {args.timeout} seconds") from error
            except subprocess.CalledProcessError as error:
                raise RuntimeError(f"{case} failed: {error.stderr.strip()}") from error
            except json.JSONDecodeError as error:
                raise RuntimeError(f"{case} did not return a JSON measurement") from error

            if (not isinstance(sample, dict) or sample.get("schema_version") != 1
                    or sample.get("case") != case
                    or sample.get("iterations") != args.iterations
                    or sample.get("warmup") != args.warmup
                    or not isinstance(sample.get("checksum"), int)
                    or not isinstance(sample.get("runtime"), dict)
                    or not isinstance(sample.get("metrics"), dict)
                    or not sample["metrics"]
                    or any(value is not None and (not isinstance(value, (int, float)) or value < 0)
                           for value in sample["metrics"].values())):
                raise RuntimeError(f"{case} returned an invalid measurement")
            if repeat == 0:
                expected_checksum = sample["checksum"]
                expected_runtime = sample["runtime"]
            elif sample["checksum"] != expected_checksum or sample["runtime"] != expected_runtime:
                raise RuntimeError(f"{case} changed output or runtime across repetitions")
            sample["repeat"] = repeat + 1
            samples.append(sample)
            print(f"{case} {repeat + 1}/{args.repeats}: "
                  f"{sample['metrics']['wall_ns'] / 1_000_000:.2f} ms", file=sys.stderr)

    medians = {}
    for case in (args.case,) if args.case else CASES:
        group = [sample for sample in samples if sample["case"] == case]
        medians[case] = {
            key: statistics.median(values) if values else None
            for key in group[0]["metrics"]
            for values in [[sample["metrics"][key] for sample in group
                            if sample["metrics"][key] is not None]]
        }
    report = {
        "schema_version": 1,
        "recorded_at": datetime.now(timezone.utc).isoformat(),
        "host": {"system": platform.system(), "release": platform.release(),
                 "machine": platform.machine(), "python": platform.python_version()},
        "environment": environment,
        "configuration": {"iterations": args.iterations, "warmup": args.warmup,
                          "repeats": args.repeats, "timeout_seconds": args.timeout},
        "samples": samples, "medians": medians,
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"Saved {args.output.resolve()}")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError) as error:
        print(f"baseline: {error}", file=sys.stderr)
        sys.exit(2)
