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
RACK_IMAGE = "tumbler-rack-dev:local"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("image", "rack-image", "compile", "verify", "calls-verify", "views-verify", "typed-verify", "view-retention", "calls-build", "rack-calls-verify", "rack-verify", "benchmark", "strings", "rendering", "materialization", "bytesize", "request", "request-fusion", "views", "view-kernels", "view-layout", "typed", "typed-kernels", "literal-guards", "materialization-check"))
    parser.add_argument("--source", default="examples/arithmetic.rb", help="source within project")
    parser.add_argument("--output", default="build/native", help="output directory within project")
    parser.add_argument("--jit", choices=("off", "yjit", "zjit"), default="off", help="benchmark runtime JIT")
    args = parser.parse_args()
    if args.jit != "off" and args.action not in ("benchmark", "strings", "rendering", "materialization", "bytesize", "request", "request-fusion", "views", "view-kernels", "view-layout", "typed", "typed-kernels", "literal-guards"):
        parser.error("--jit applies only to benchmarks")
    if args.action in ("image", "rack-image"):
        filename, image = ("Dockerfile.native", IMAGE) if args.action == "image" else ("Dockerfile.rack", RACK_IMAGE)
        subprocess.run(["docker", "build", "-f", filename, "-t", image, "."],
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
    elif args.action == 'typed-verify':
        command = ['ruby', 'tests/typed/verify.rb', output]
    elif args.action == 'views-verify':
        command = ['ruby', 'tests/views/verify.rb', output]
    elif args.action == 'calls-verify':
        command = ['ruby', 'tests/calls/verify.rb', output]
    elif args.action == 'calls-build':
        command = ['ruby', 'experiments/build_request_calls.rb', output]
    elif args.action in ("rack-verify", "rack-calls-verify"):
        command = ["ruby", "tests/rack/verify.rb", output, *(["graph"] if args.action == "rack-calls-verify" else [])]
    elif args.action == "materialization-check":
        command = ["ruby", "experiments/materialization_semantics.rb", output]
    else:
        flags = [] if args.jit == "off" else [f"--{args.jit}"]
        report = "benchmarks/results/native.json" if args.jit == "off" else f"benchmarks/results/native-{args.jit}.json"
        command = ["ruby", *flags, "benchmarks/native.rb", output, report]
    image = RACK_IMAGE if args.action in ("rack-verify", "rack-calls-verify", "request", "request-fusion") else IMAGE
    image_id = subprocess.check_output(
        ["docker", "image", "inspect", "--format", "{{.Id}}", image], text=True).strip()
    container = [
        "docker", "run", "--rm", "--network", "none", "--read-only",
        "--tmpfs", "/tmp:rw,nosuid,size=128m", "--memory", "1g", "--pids-limit", "128",
        "--user", f"{os.getuid()}:{os.getgid()}",
        "--env", f"TUMBLER_BUILD_IMAGE={image_id}",
        "--mount", f"type=bind,source={ROOT},target=/tumbler",
        image,
    ]
    if args.action == 'view-retention':
        samples = []
        implementations = ('ruby', 'materialized', 'native')
        for source_mode in ('mutable', 'frozen'):
            for repeat in range(3):
                for implementation in implementations[repeat:] + implementations[:repeat]:
                    result = subprocess.run([*container, 'ruby', 'experiments/view_retention.rb', output, implementation, source_mode],
                                            capture_output=True, text=True, check=True)
                    sample = json.loads(result.stdout)
                    sample['repeat'] = repeat + 1
                    samples.append(sample)
        report = {'schema_version': 1, 'image': image_id, 'samples': samples}
        path = ROOT / 'benchmarks/results/view-retention.json'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(report, indent=2) + '\n')
        print(json.dumps(report, indent=2))
        return
    if args.action not in ("strings", "rendering", "materialization", "bytesize", "request", "request-fusion", "views", "view-kernels", "view-layout", "typed", "typed-kernels", "literal-guards"):
        subprocess.run([*container, *command], check=True)
        return
    flags = [] if args.jit == "off" else [f"--{args.jit}"]
    if args.action in ('typed', 'typed-kernels'):
        for mode in ('native', 'noinline', 'generic'):
            options = ['--env', f'TUMBLER_DISABLE_TYPED_CALLS={int(mode == "generic")}',
                       '--env', f'TUMBLER_TYPED_NOINLINE={int(mode == "noinline")}']
            subprocess.run([*container[:-1], *options, container[-1], 'ruby', 'compiler/tumbler.rb',
                            'experiments/typed_calls.rb', f'{output}/{mode}'], check=True)
    if args.action == 'view-layout':
        subprocess.run([*container, 'ruby', 'experiments/view_layout.rb', output], check=True)
    if args.action in ('views', 'view-kernels'):
        for mode in ('native', 'scalar', 'materialized', 'generic'):
            variables = {'TUMBLER_DISABLE_BYTE_VIEWS': int(mode == 'generic'),
                         'TUMBLER_DISABLE_VIEW_VECTORIZE': int(mode == 'scalar'),
                         'TUMBLER_MATERIALIZE_BYTE_VIEWS': int(mode == 'materialized')}
            options = [argument for key, value in variables.items() for argument in ('--env', f'{key}={value}')]
            subprocess.run([*container[:-1], *options, container[-1], 'ruby', 'compiler/tumbler.rb',
                            'experiments/byte_views.rb', f'{output}/{mode}'], check=True)
    if args.action == 'request-fusion':
        for mode in ('fused', 'generic'):
            subprocess.run([*container[:-1], '--env', f'TUMBLER_DISABLE_CALL_FUSION={int(mode == "generic")}',
                            container[-1], 'ruby', 'experiments/build_request_calls.rb', f'{output}/{mode}'], check=True)
    if args.action == "literal-guards":
        for mode in ("cached", "dynamic"):
            subprocess.run([*container[:-1], "--env", f"TUMBLER_DISABLE_LITERAL_CACHE={int(mode == 'dynamic')}",
                            container[-1], "ruby", "compiler/tumbler.rb", "experiments/request_kernels.rb",
                            f"{output}/{mode}"], check=True)
    samples = []
    scenarios = {
        "strings": ("small", "medium"),
        "rendering": ("small", "medium", "interpolate_small", "interpolate_medium"),
        "materialization": ("small", "medium", "flat_small", "flat_medium"),
        "bytesize": ("small", "medium", "large", "flat_small", "flat_medium", "flat_large",
                     "materialize_small", "materialize_medium", "materialize_large"),
        "request": ("get_small", "get_medium", "head_small", "head_medium", "mixed_medium"),
        "request-fusion": ("get_small", "get_medium", "head_small", "head_medium", "mixed_medium"),
        "views": ("length_small", "length_backing", "sum_small", "sum_medium", "sum_large", "repeated_medium", "escape_backing", "escape_large"),
        "view-kernels": ("kernel_large", "kernel_repeated"),
        "view-layout": ("kernel_large", "kernel_repeated"),
        "typed": ("chain", "branch", "fold_small", "fold_medium"),
        "typed-kernels": ("kernel_medium",),
        "literal-guards": ("length", "cost"),
    }[args.action]
    implementations = (("noinline", "native", "flat_native") if args.action == "typed-kernels" else
                       ("ruby", "generic", "noinline", "native", "flat_ruby", "flat_native") if args.action == "typed" else
                       ("native", "aligned") if args.action == "view-layout" else
                       ("ruby", "generic", "scalar", "materialized", "native", "manual") if args.action == 'views' else
                       ("scalar", "materialized", "native", "manual") if args.action == 'view-kernels' else
                       ("ruby", "native", "manual", "ruby_graph", "native_generic_graph", "native_graph") if args.action == 'request-fusion' else
                       ("ruby", "native", "manual") if args.action == "request" else
                       ("cached", "dynamic") if args.action == "literal-guards" else ("ruby", "native"))
    for scenario in scenarios:
        repeats = 6 if args.action == 'typed-kernels' else 4 if args.action == 'view-layout' else len(implementations) if args.action in ('request-fusion', 'views', 'view-kernels', 'typed') else 3
        for repeat in range(repeats):
            if args.action in ('request', 'request-fusion', 'views', 'view-kernels', 'view-layout', 'typed', 'typed-kernels'):
                position = repeat % len(implementations)
                order = implementations[position:] + implementations[:position]
            else:
                order = implementations if repeat % 2 == 0 else tuple(reversed(implementations))
            for implementation in order:
                result = subprocess.run([*container, "ruby", *flags, f"benchmarks/{'views' if args.action in ('view-kernels', 'view-layout') else 'typed' if args.action == 'typed-kernels' else args.action}.rb",
                                         output, implementation, scenario],
                                        capture_output=True, text=True, check=True, timeout=120)
                sample = json.loads(result.stdout)
                sample["repeat"] = repeat + 1
                samples.append(sample)
                print(f"{scenario}/{implementation} {repeat + 1}/{repeats}: "
                      f"{sample['metrics']['wall_ns'] / 1e6:.2f} ms", file=sys.stderr)
    medians = {}
    for scenario in scenarios:
        for implementation in implementations:
            group = [sample for sample in samples if sample["scenario"] == scenario
                     and sample["implementation"] == implementation]
            medians[f"{scenario}/{implementation}"] = {
                key: statistics.median(sample["metrics"][key] for sample in group)
                for key in group[0]["metrics"]}
    report_path = ROOT / f"benchmarks/results/{args.action}-{args.jit}.json"
    report_path.parent.mkdir(parents=True, exist_ok=True)
    report_path.write_text(json.dumps({
        "schema_version": 1,
        "configuration": {"fresh_process_per_sample": True,
                          "order": "rotating" if args.action in ('request', 'request-fusion', 'views', 'view-kernels', 'view-layout', 'typed', 'typed-kernels') else "alternating",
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
