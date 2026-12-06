# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Offline DX-M1 profiling summary; capture integrity is not board acceptance."""

import argparse
import json
import math
import re
import shlex
import statistics
import sys
from pathlib import Path
from typing import Any


def timings(text: str, expected: int) -> dict[str, list[float]]:
    result: dict[str, list[float]] = {"Latency": [], "NPU Processing Time": []}
    for line in text.splitlines():
        label = re.match(r"\s*-\s*(Latency|NPU Processing Time)\s*:", line)
        if not label:
            continue
        value = re.match(r"\s*([0-9]+(?:\.[0-9]+)?)\s+ms(?:\s|$)", line[label.end() :])
        if not value or float(value[1]) <= 0:
            raise ValueError(f"invalid timing: {line}")
        result[label[1]].append(float(value[1]))
    if any(len(values) != expected for values in result.values()):
        raise ValueError(
            f"expected {expected} of each timing, got {[(k, len(v)) for k, v in result.items()]}"
        )
    return result


def distribution(values: list[float]) -> dict[str, float]:
    ordered = sorted(values)
    return {
        "median_ms": statistics.median(values),
        "p95_ms": ordered[math.ceil(0.95 * len(values)) - 1],
        "mean_ms": statistics.mean(values),
        "min_ms": ordered[0],
        "max_ms": ordered[-1],
    }


def daemon_threads(text: str) -> dict[int, tuple[int, int, int]]:
    result: dict[int, tuple[int, int, int]] = {}
    for line in text.splitlines():
        fields = [int(value) for value in line.split()]
        if (
            len(fields) != 4
            or fields[0] in result
            or any(value < 0 for value in fields)
        ):
            raise ValueError(f"invalid or duplicate thread snapshot: {line}")
        result[fields[0]] = (fields[1], fields[2], fields[3])
    if not result:
        raise ValueError("empty daemon snapshot")
    return result


def daemon_delta(before: str, after: str) -> dict[str, int]:
    a, b = daemon_threads(before), daemon_threads(after)
    if a.keys() != b.keys():
        raise ValueError("daemon thread membership changed; CPU interval is incomplete")
    delta = [sum(b[tid][i] - a[tid][i] for tid in a) for i in range(3)]
    if any(b[tid][i] < a[tid][i] for tid in a for i in range(3)):
        raise ValueError("daemon counters went backwards")
    return dict(
        zip(("runtime_ns", "runqueue_wait_ns", "timeslices"), delta, strict=True)
    )


def process_stat(text: str) -> tuple[str, str, int]:
    pid = text.split()[0]
    fields = text.rsplit(") ", 1)[1].split()
    return pid, fields[19], int(fields[11]) + int(fields[12])


def perf_number(text: str, event: str) -> float:
    found = re.findall(
        rf"^\s*([0-9]+(?:\.[0-9]+)?)\s+{re.escape(event)}(?:\s|$)", text, re.M
    )
    if len(found) != 1:
        raise ValueError(f"missing or ambiguous perf value for {event}")
    return float(found[0])


def dma_count(text: str) -> int:
    lines = text.splitlines()
    cpus = len(lines[0].split())
    found = [
        sum(map(int, line.split()[1 : cpus + 1]))
        for line in lines[1:]
        if line.split()[-1:] == ["dx-dma_0"]
    ]
    if len(found) != 1:
        raise ValueError("missing or ambiguous dx-dma_0 interrupt")
    return found[0]


def summarize(
    root: Path, label: str, requests: int, warmup: int, unit: str
) -> dict[str, Any]:
    def read(name: str) -> str:
        return (root / f"{label}.{name}").read_text()

    log = read("log")
    if re.findall(r"^loops: (\d+)$", log, re.M) != [str(requests)]:
        raise ValueError("request setting differs from DXRT output")
    if warmup and re.findall(r"Performing (\d+) warmup run", log) != [str(warmup)]:
        raise ValueError("warmup setting differs from DXRT output")
    values = timings(log, requests)
    before = process_stat(read("before.daemon-stat"))
    after = process_stat(read("after.daemon-stat"))
    if before[:2] != after[:2]:
        raise ValueError("daemon identity changed")
    daemon = daemon_delta(
        read("before.daemon-schedstat"), read("after.daemon-schedstat")
    )
    perf = read("stat")
    clock = re.findall(
        r"^\s*([0-9.]+)\s+(?:(msec|seconds|nsec)\s+)?task-clock\b", perf, re.M
    )
    if len(clock) != 1:
        raise ValueError("missing or ambiguous task-clock")
    scale = {"ns": 1.0, "nsec": 1.0, "ms": 1e6, "msec": 1e6, "s": 1e9, "seconds": 1e9}
    cpu_ns = float(clock[0][0]) * scale[clock[0][1] or unit]
    irqs = dma_count(read("after.interrupts")) - dma_count(read("before.interrupts"))
    if irqs < requests + warmup:
        raise ValueError("fewer DMA completions than measured requests plus warmups")
    environments = [read(f"{phase}.environment") for phase in ("before", "after")]
    if any(
        re.findall(r"^throttled=(0x[0-9a-fA-F]+)$", env, re.M) != ["0x0"]
        for env in environments
    ):
        raise ValueError(
            "nonzero throttle flags or missing environment; pair is confounded"
        )
    return {
        "requests": requests,
        "latency": distribution(values["Latency"]),
        "npu": distribution(values["NPU Processing Time"]),
        "elapsed_s": perf_number(perf, "seconds time elapsed"),
        "client_cpu_ms_per_request": cpu_ns / 1e6 / requests,
        "client_cycles_per_request": perf_number(perf, "cycles") / requests,
        "client_instructions_per_request": perf_number(perf, "instructions") / requests,
        "daemon_cpu_ms_per_request": daemon["runtime_ns"] / 1e6 / requests,
        "daemon_runqueue_wait_ms_per_request": daemon["runqueue_wait_ns"]
        / 1e6
        / requests,
        "daemon_ticks_delta": after[2] - before[2],
        "daemon_thread_count": len(daemon_threads(read("before.daemon-schedstat"))),
        "dma_completions": irqs,
        "environment_before_after": environments,
    }


def settings_file(path: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for line in path.read_text().splitlines():
        key, value = line.split("\t", 1)
        if not key or key in result:
            raise ValueError("duplicate or empty settings key")
        result[key] = value
    return result


def provenance(
    root: Path, settings: dict[str, str], identity: dict[str, str]
) -> dict[str, str]:
    producer = re.fullmatch(
        r"([0-9a-f]{64}) [ *](.+)\n?",
        (root / "capture-script.sha256").read_text(),
    )
    if producer is None:
        raise ValueError("missing or malformed producer SHA256 identity")
    if settings["model"] != identity["model_path"]:
        raise ValueError("model setting differs from hashed model identity")
    run_cpu = int(settings["run_cpu"])
    load_cpus = settings["load_cpus"]
    if run_cpu < 0 or not re.fullmatch(r"\d+(?:-\d+)?(?:,\d+(?:-\d+)?)*", load_cpus):
        raise ValueError("invalid client/load CPU setting")
    for item in load_cpus.split(","):
        bounds = [int(value) for value in item.split("-")]
        first, last = bounds[0], bounds[-1]
        if first > last:
            raise ValueError("reversed load CPU range")
        if first <= run_cpu <= last:
            raise ValueError("client CPU overlaps contention CPUs")
    if int(settings["run_timeout_s"]) <= 0:
        raise ValueError("nonpositive client timeout")
    if (
        settings.get("mode", "single") != "single"
        or settings.get("npu_binding", "1") != "1"
        or settings.get("device", "0") != "0"
    ):
        raise ValueError("unsupported mode/NPU/device capture settings")
    expected = [
        "perf",
        "stat",
        "--no-big-num",
        "-e",
        "task-clock,cycles,instructions,context-switches,page-faults",
        "--",
        "taskset",
        "-c",
        settings["run_cpu"],
        "timeout",
        settings["run_timeout_s"],
        "dxrun",
        "-m",
        settings["model"],
        "--single",
        "--npu",
        "1",
        "--devices",
        "0",
        "--loops",
        settings["requests"],
        "--warmup-runs",
        settings["warmup"],
        "--verbose",
    ]
    for label in ("idle", "contention"):
        try:
            argv = shlex.split((root / f"{label}.command").read_text())
        except ValueError as error:
            raise ValueError(f"{label}.command: {error}") from error
        # Schema-1 records permit an omitted perf output option and separator.
        if argv[:5] == ["perf", "stat", "--no-big-num", "-o", f"{label}.stat"]:
            del argv[3:5]
        if argv[:6] == expected[:5] + ["taskset"]:
            argv.insert(5, "--")
        if argv != expected:
            raise ValueError(f"{label}.command differs from capture settings")
    return {"sha256": producer[1], "path": producer[2]}


def lifecycle(root: Path, workers: int) -> list[str]:
    issues = []
    for name in ("capture.exit", "idle.exit", "contention.exit", "load.exit"):
        try:
            status = (root / name).read_text().strip()
            if status != "0":
                issues.append(f"{name}={status}; run incomplete or unsuccessful")
        except OSError:
            issues.append(f"missing {name}; run incomplete")
    try:
        events = []
        for line in (root / "events.tsv").read_text().splitlines():
            stamp, event, _detail = line.split("\t", 2)
            events.append((float(stamp), event))
        names = [name for _, name in events]
        if "load_exited" in names and (
            "contention_finished" not in names
            or names.index("load_exited") < names.index("contention_finished")
        ):
            issues.append(
                "early stressor exit: load ended before contention measurement finished"
            )
        required = (
            "load_started",
            "contention_started",
            "contention_finished",
            "load_stop_requested",
            "load_exited",
        )
        if any(names.count(event) != 1 for event in required):
            raise ValueError("missing or duplicate load lifecycle events")
        positions = [names.index(event) for event in required]
        if positions != sorted(positions):
            issues.append(
                "early stressor exit: load did not cover the complete contention phase"
            )
        if any(events[i][0] > events[i + 1][0] for i in range(len(events) - 1)):
            issues.append("non-monotonic lifecycle timestamps")
        before = (root / "load-workers.before").read_text().splitlines()
        after = (root / "load-workers.after").read_text().splitlines()
        if len(before) != workers * 2 or sorted(before) != sorted(after):
            issues.append("stressor worker exited or was replaced during measurement")
    except (OSError, ValueError) as error:
        issues.append(f"load coverage unverified: {error}")
    return issues


def report(root: Path, legacy_settings: Path | None = None) -> dict[str, Any]:
    result: dict[str, Any] = {
        "status": "incomplete",
        "issues": [],
        "notes": [],
        "phases": {},
    }
    try:
        settings = settings_file(legacy_settings or root / "settings.tsv")
        requests, warmup = int(settings["requests"]), int(settings["warmup"])
        unit = settings["task_clock_unit"]
        if requests <= 0 or warmup < 0 or unit not in ("ns", "ms", "s"):
            raise ValueError("invalid request/warmup/task-clock unit setting")
        if not legacy_settings and settings.get("schema_version") != "1":
            raise ValueError("unsupported capture schema")
        identity = (root / "identity.txt").read_text()
        fields = dict(re.findall(r"^([A-Z_]+)=(.*)$", identity, re.M))
        model = re.findall(r"^([0-9a-f]{64})  (.+)$", identity, re.M)
        if (
            not fields.get("MACHINE")
            or not fields.get("EDGE_BUILD_ID")
            or len(model) != 1
        ):
            raise ValueError("missing board, build or model SHA256 identity")
        result["identity"] = {
            "board": fields["MACHINE"],
            "build": fields["EDGE_BUILD_ID"],
            "model_sha256": model[0][0],
            "model_path": model[0][1],
        }
        result["settings"] = settings
    except (OSError, ValueError, KeyError) as error:
        result["issues"].append(f"metadata: {error}")
        return result
    if legacy_settings:
        result["notes"].append(
            "Legacy capture: settings supplied separately; producer exit and continuous stressor coverage unverified."
        )
    else:
        try:
            result["producer"] = provenance(root, settings, result["identity"])
        except (OSError, ValueError, KeyError) as error:
            result["issues"].append(f"provenance: {error}")
        try:
            workers = int(settings["workers"])
            if workers <= 0:
                raise ValueError("nonpositive worker count")
            result["issues"].extend(lifecycle(root, workers))
        except (KeyError, ValueError) as error:
            result["issues"].append(f"load settings: {error}")
    for label in ("idle", "contention"):
        try:
            result["phases"][label] = summarize(root, label, requests, warmup, unit)
        except (OSError, ValueError, IndexError, KeyError) as error:
            result["issues"].append(f"{label}: {error}")
            result["phases"][label] = None
    if all(result["phases"].values()):
        idle_identity = process_stat((root / "idle.before.daemon-stat").read_text())[:2]
        loaded_identity = process_stat(
            (root / "contention.before.daemon-stat").read_text()
        )[:2]
        if idle_identity != loaded_identity:
            result["issues"].append("daemon restarted between idle and contention")
    if not result["issues"]:
        result["status"] = "legacy-unverified" if legacy_settings else "complete"
    result["notes"].extend(
        [
            "Latency/NPU percentiles describe measured requests; median uses the middle pair average and p95 uses nearest rank.",
            "CPU and runqueue figures are whole-batch totals divided by measured requests, including startup, warmups and teardown; they are not request percentiles.",
            "Daemon runqueue wait is summed across threads, not request-correlated delay. Client counts exclude the daemon.",
            "One idle-first pair under the recorded governor is not causal isolation or an acceptance threshold.",
        ]
    )
    return result


def markdown(data: dict[str, Any]) -> str:
    lines = [f"Capture status: {data['status']}"]
    for issue in data["issues"]:
        lines.append(f"INCOMPLETE: {issue}")
    if "producer" in data:
        lines.append(f"Capture script SHA256: {data['producer']['sha256']}")
    if "identity" in data:
        ident = data["identity"]
        lines.extend(
            [
                f"Board: {ident['board']}; build: {ident['build']}",
                f"Model SHA256: {ident['model_sha256']}",
            ]
        )
        settings = data["settings"]
        lines.extend(
            [
                f"Requests/phase: {settings['requests']}; warmups: {settings['warmup']}; client CPU: {settings.get('run_cpu', 'unrecorded')}",
                f"Load CPUs: {settings.get('load_cpus', 'unrecorded')}; stream/VM workers each: {settings.get('workers', 'unrecorded')}; total VM bytes: {settings.get('vm_bytes', 'unrecorded')}",
            ]
        )
    phases = data["phases"]
    if any(phases.get(label) for label in ("idle", "contention")):
        idle, loaded = phases.get("idle"), phases.get("contention")

        def display(
            phase: dict[str, Any] | None,
            key: str,
            nested: str | None = None,
            digits: int = 6,
        ) -> str:
            if phase is None:
                return "unavailable"
            value = phase[key][nested] if nested else phase[key]
            return f"{value:.{digits}f}"

        lines.extend(
            [
                "",
                "Request latency/NPU distributions (ms)",
                "",
                "| Metric | Idle | Contention |",
                "|---|---:|---:|",
            ]
        )
        for title, area, field in (
            ("Latency median", "latency", "median_ms"),
            ("Latency p95", "latency", "p95_ms"),
            ("NPU median", "npu", "median_ms"),
        ):
            lines.append(
                f"| {title} | {display(idle, area, field, 3)} | {display(loaded, area, field, 3)} |"
            )
        lines.extend(
            [
                "",
                "Whole-batch time averaged over measured requests (ms/request)",
                "",
                "| Metric | Idle | Contention |",
                "|---|---:|---:|",
            ]
        )
        for title, field in (
            ("Client CPU", "client_cpu_ms_per_request"),
            ("Daemon CPU", "daemon_cpu_ms_per_request"),
            ("Daemon aggregate runqueue wait", "daemon_runqueue_wait_ms_per_request"),
        ):
            lines.append(
                f"| {title} | {display(idle, field)} | {display(loaded, field)} |"
            )
    lines.extend(["", *data["notes"]])
    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path)
    parser.add_argument("--json", action="store_true", help="machine-readable summary")
    parser.add_argument(
        "--legacy-settings",
        type=Path,
        help="explicit settings sidecar for the original pre-manifest capture; coverage remains unverified",
    )
    args = parser.parse_args()
    data = report(args.capture, args.legacy_settings)
    print(
        json.dumps(data, indent=2) if args.json else markdown(data),
        end="\n" if args.json else "",
    )
    return 2 if data["issues"] else 0


if __name__ == "__main__":
    sys.exit(main())
