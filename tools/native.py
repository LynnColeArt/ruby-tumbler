#!/usr/bin/env python3
"""Build and verify the bounded native compiler experiment in Docker."""

import argparse
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
IMAGE = "tumbler-native-dev:local"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("image", "compile", "verify", "benchmark"))
    parser.add_argument("--source", default="examples/arithmetic.rb", help="source within project")
    parser.add_argument("--output", default="build/native", help="output directory within project")
    parser.add_argument("--jit", choices=("off", "yjit", "zjit"), default="off", help="benchmark runtime JIT")
    args = parser.parse_args()
    if args.jit != "off" and args.action != "benchmark":
        parser.error("--jit applies only to benchmark")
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
    else:
        flags = [] if args.jit == "off" else [f"--{args.jit}"]
        report = "benchmarks/results/native.json" if args.jit == "off" else f"benchmarks/results/native-{args.jit}.json"
        command = ["ruby", *flags, "benchmarks/native.rb", output, report]
    image_id = subprocess.check_output(
        ["docker", "image", "inspect", "--format", "{{.Id}}", IMAGE], text=True).strip()
    subprocess.run([
        "docker", "run", "--rm", "--network", "none", "--read-only",
        "--tmpfs", "/tmp:rw,nosuid,size=128m", "--memory", "1g", "--pids-limit", "128",
        "--user", f"{os.getuid()}:{os.getgid()}",
        "--env", f"TUMBLER_BUILD_IMAGE={image_id}",
        "--mount", f"type=bind,source={ROOT},target=/tumbler",
        IMAGE, *command,
    ], check=True)


if __name__ == "__main__":
    try:
        main()
    except FileNotFoundError:
        print("native: Docker is required", file=sys.stderr)
        sys.exit(2)
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
