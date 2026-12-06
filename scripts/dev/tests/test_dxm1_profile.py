# /// script
# requires-python = ">=3.12"
# dependencies = ["pytest"]
# ///
"""Offline profiling integrity and reference reproduction; no target access."""

import importlib.util
import json
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parents[1] / "dxm1-profile-summary.py"
SPEC = importlib.util.spec_from_file_location("dxm1_summary", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
summary = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(summary)


def process_stat(ticks: int) -> str:
    fields = ["0"] * 20
    fields[0], fields[11], fields[12], fields[19] = "S", str(ticks), "0", "123"
    return "42 (dxrtd) " + " ".join(fields)


def command(model: str = "/data/model.dxnn", cpu: str = "3") -> str:
    return shlex.join(
        [
            "perf",
            "stat",
            "--no-big-num",
            "-e",
            "task-clock,cycles,instructions,context-switches,page-faults",
            "taskset",
            "-c",
            cpu,
            "timeout",
            "45",
            "dxrun",
            "-m",
            model,
            "--single",
            "--npu",
            "1",
            "--devices",
            "0",
            "--loops",
            "2",
            "--warmup-runs",
            "1",
            "--verbose",
        ]
    )


@pytest.fixture
def capture(tmp_path: Path) -> Path:
    def put(name: str, text: str) -> None:
        (tmp_path / name).write_text(text)

    put(
        "settings.tsv",
        "schema_version\t1\nrequests\t2\nwarmup\t1\ntask_clock_unit\tns\nworkers\t1\n"
        "model\t/data/model.dxnn\nrun_cpu\t3\nload_cpus\t0-2\nrun_timeout_s\t45\n",
    )
    put(
        "identity.txt",
        "MACHINE=raspberrypi5\nEDGE_BUILD_ID=fixture\n"
        + "a" * 64
        + "  /data/model.dxnn\n",
    )
    put("capture-script.sha256", "b" * 64 + "  /tmp/dxm1-profile-capture.sh\n")
    for label in ("idle", "contention"):
        put(f"{label}.command", command() + "\n")
        put(
            f"{label}.log",
            "loops: 2\nPerforming 1 warmup run(s)...\n"
            + "- NPU Processing Time : 5.620 ms\n- Latency : 8.0 ms\n"
            + "- NPU Processing Time : 5.622 ms\n- Latency : 10.0 ms\n",
        )
        put(
            f"{label}.stat",
            "1000000 task-clock\n200 cycles\n100 instructions\n2 seconds time elapsed\n",
        )
        for phase, ticks, runtime, irq in (
            ("before", 1, 1000000, 10),
            ("after", 2, 2000000, 13),
        ):
            put(f"{label}.{phase}.daemon-stat", process_stat(ticks))
            put(f"{label}.{phase}.daemon-schedstat", f"42 {runtime} {runtime} 10\n")
            put(f"{label}.{phase}.environment", "throttled=0x0\n")
            put(
                f"{label}.{phase}.interrupts",
                f" CPU0 CPU1\n1: {irq} 0 chip edge dx-dma_0\n",
            )
        put(f"{label}.exit", "0\n")
    for name in ("capture.exit", "load.exit"):
        put(name, "0\n")
    put(
        "events.tsv",
        "1\tload_started\t10\n2\tcontention_started\t2\n3\tcontention_finished\t0\n4\tload_stop_requested\t10\n5\tload_exited\t0\n",
    )
    for phase in ("before", "after"):
        put(f"load-workers.{phase}", "11 stress-ng-stream\n12 stress-ng-vm\n")
    return tmp_path


def test_complete_and_distinct_labels(capture: Path):
    result = summary.report(capture)
    assert result["status"] == "complete"
    assert result["issues"] == []
    assert result["phases"]["idle"]["latency"]["median_ms"] == 9.0
    assert result["phases"]["idle"]["latency"]["p95_ms"] == 10.0
    assert result["phases"]["idle"]["client_cpu_ms_per_request"] == 0.5
    text = summary.markdown(result)
    assert "Request latency/NPU distributions" in text
    assert "Whole-batch time averaged over measured requests" in text
    assert "not request percentiles" in text


@pytest.mark.parametrize(
    "name",
    [
        "capture.exit",
        "load.exit",
        "idle.exit",
        "contention.exit",
        "contention.after.daemon-schedstat",
        "settings.tsv",
        "identity.txt",
        "capture-script.sha256",
        "idle.command",
        "contention.command",
    ],
)
def test_missing_record_is_visible(capture: Path, name: str):
    (capture / name).unlink()
    result = summary.report(capture)
    assert result["status"] == "incomplete"
    assert result["issues"]
    assert "INCOMPLETE:" in summary.markdown(result)


def test_incomplete_timing_not_silently_normalized(capture: Path):
    (capture / "contention.log").write_text(
        "loops: 2\nPerforming 1 warmup run(s)...\n- Latency : 8.0 ms\n"
    )
    result = summary.report(capture)
    assert result["phases"]["contention"] is None
    assert any("expected 2" in issue for issue in result["issues"])


@pytest.mark.parametrize("record", ["", "not-a-hash\n", "a" * 64, "a" * 32 + "  x\n"])
def test_invalid_producer_identity(capture: Path, record: str):
    (capture / "capture-script.sha256").write_text(record)
    result = summary.report(capture)
    assert result["status"] == "incomplete"
    assert any("producer" in issue for issue in result["issues"])
    assert result["phases"]["idle"] is not None


def test_duplicate_producer_identity(capture: Path):
    path = capture / "capture-script.sha256"
    path.write_text(path.read_text() * 2)
    assert summary.report(capture)["status"] == "incomplete"


@pytest.mark.parametrize(
    ("key", "value"),
    [
        ("model", "/data/different-model.dxnn"),
        ("run_cpu", "4"),
        ("run_timeout_s", "46"),
        ("mode", "async"),
        ("npu_binding", "2"),
        ("device", "1"),
    ],
)
def test_settings_must_match_identity_and_commands(capture: Path, key: str, value: str):
    path = capture / "settings.tsv"
    settings = summary.settings_file(path)
    settings[key] = value
    path.write_text("".join(f"{k}\t{v}\n" for k, v in settings.items()))
    result = summary.report(capture)
    assert result["status"] == "incomplete"
    assert result["issues"]


def test_cpu_overlap_even_when_both_commands_agree(capture: Path):
    path = capture / "settings.tsv"
    path.write_text(path.read_text().replace("run_cpu\t3\n", "run_cpu\t0\n"))
    for label in ("idle", "contention"):
        (capture / f"{label}.command").write_text(command(cpu="0"))
    result = summary.report(capture)
    assert result["status"] == "incomplete"
    assert any("overlap" in issue for issue in result["issues"])


@pytest.mark.parametrize("label", ["idle", "contention"])
@pytest.mark.parametrize(
    ("old", "new"),
    [
        ("-c 3", "-c 4"),
        ("/data/model.dxnn", "/data/other.dxnn"),
        ("--loops 2", "--loops 3"),
        ("--warmup-runs 1", "--warmup-runs 0"),
        ("--devices 0", "--devices 1"),
        ("--single", "--async"),
    ],
)
def test_each_command_must_match_settings(
    capture: Path, label: str, old: str, new: str
):
    path = capture / f"{label}.command"
    path.write_text(path.read_text().replace(old, new))
    result = summary.report(capture)
    assert result["status"] == "incomplete"
    assert any(f"{label}.command" in issue for issue in result["issues"])


def test_commands_are_parsed_without_execution(capture: Path):
    marker = capture / "must-not-exist"
    (capture / "idle.command").write_text(command() + f"; touch {marker}\n")
    assert summary.report(capture)["status"] == "incomplete"
    assert not marker.exists()


def test_quoted_model_path_and_producer_in_report(capture: Path):
    model = "/data/model with '$x;'.dxnn"
    for name in ("settings.tsv", "identity.txt"):
        path = capture / name
        path.write_text(path.read_text().replace("/data/model.dxnn", model))
    for label in ("idle", "contention"):
        (capture / f"{label}.command").write_text(command(model=model))
    result = summary.report(capture)
    assert result["status"] == "complete"
    assert result["producer"]["sha256"] == "b" * 64
    assert "b" * 64 in summary.markdown(result)


@pytest.mark.parametrize("output_option", [False, True])
def test_capture_shell_quoting_and_perf_output_option(
    capture: Path, output_option: bool
):
    model = "/data/model with '$x;'.dxnn"
    for name in ("settings.tsv", "identity.txt"):
        path = capture / name
        path.write_text(path.read_text().replace("/data/model.dxnn", model))
    for label in ("idle", "contention"):
        argv = shlex.split(command(model=model))
        if output_option:
            argv[3:3] = ["-o", f"{label}.stat"]
        record = subprocess.run(
            ["bash", "-c", 'printf "%q " "$@"', "record", *argv],
            capture_output=True,
            text=True,
            check=True,
        )
        (capture / f"{label}.command").write_text(record.stdout)
    assert summary.report(capture)["status"] == "complete"


def test_real_measure_records_the_executed_command(capture: Path):
    script = SCRIPT.with_name("dxm1-profile-capture.sh").read_text()
    function = re.search(r"^measure\(\) \{\n.*?^\}", script, re.M | re.S)
    assert function is not None
    (capture / "timings.fixture").write_text((capture / "idle.log").read_text())
    shell = r"""
set -euo pipefail
model=/data/model.dxnn run_cpu=3 run_timeout=45 requests=2 warmup=1
event() { :; }
snapshot() { :; }
perf() {
    printf '%s\0' perf "$@" > "$label.executed-argv"
    cat timings.fixture
}
"""
    subprocess.run(
        ["bash", "-c", shell + function[0] + "\nmeasure idle\nmeasure contention\n"],
        cwd=capture,
        check=True,
        capture_output=True,
        text=True,
    )
    for label in ("idle", "contention"):
        executed = (capture / f"{label}.executed-argv").read_text().split("\0")[:-1]
        assert shlex.split((capture / f"{label}.command").read_text()) == executed
    result = summary.report(capture)
    assert result["status"] == "complete", result["issues"]


@pytest.mark.parametrize("value", ["", "2-0", "0-", "0,,2"])
def test_invalid_load_cpu_setting(capture: Path, value: str):
    path = capture / "settings.tsv"
    path.write_text(
        path.read_text().replace("load_cpus\t0-2\n", f"load_cpus\t{value}\n")
    )
    assert summary.report(capture)["status"] == "incomplete"


def test_incomplete_provenance_cli_retains_metrics(capture: Path):
    (capture / "idle.command").unlink()
    proc = subprocess.run(
        [sys.executable, str(SCRIPT), str(capture), "--json"],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 2
    result = json.loads(proc.stdout)
    assert result["status"] == "incomplete"
    assert result["phases"]["idle"]["latency"]["median_ms"] == 9.0
    assert "Traceback" not in proc.stderr


def test_early_load_exit_even_when_exit_zero(capture: Path):
    (capture / "events.tsv").write_text(
        "1\tload_started\t10\n2\tcontention_started\t2\n3\tload_exited\t0\n4\tcontention_finished\t0\n5\tload_stop_requested\t10\n"
    )
    result = summary.report(capture)
    assert result["status"] == "incomplete"
    assert any("early stressor exit" in issue for issue in result["issues"])


def test_worker_exit_or_replacement(capture: Path):
    (capture / "load-workers.after").write_text(
        "11 stress-ng-stream\n13 stress-ng-vm\n"
    )
    assert any("worker exited" in issue for issue in summary.report(capture)["issues"])


def test_daemon_identity_change(capture: Path):
    path = capture / "contention.after.daemon-stat"
    path.write_text(path.read_text().replace("42 (", "43 ("))
    assert any(
        "daemon identity changed" in issue
        for issue in summary.report(capture)["issues"]
    )


def test_thread_membership_change(capture: Path):
    (capture / "contention.after.daemon-schedstat").write_text(
        "43 2000000 2000000 10\n"
    )
    assert any(
        "membership changed" in issue for issue in summary.report(capture)["issues"]
    )


def test_load_exits_before_measurement(capture: Path):
    (capture / "events.tsv").write_text("1\tload_started\t10\n2\tload_exited\t0\n")
    result = summary.report(capture)
    assert any("early stressor exit" in issue for issue in result["issues"])


def test_daemon_restart_between_phases(capture: Path):
    for phase in ("before", "after"):
        path = capture / f"contention.{phase}.daemon-stat"
        path.write_text(path.read_text().replace("42 (", "43 ("))
    assert any(
        "between idle and contention" in issue
        for issue in summary.report(capture)["issues"]
    )


def test_capture_rejects_overlapping_cpu_placement(tmp_path: Path):
    script = SCRIPT.with_name("dxm1-profile-capture.sh")
    proc = subprocess.run(
        [
            "bash",
            str(script),
            "--model",
            "/unused",
            "--output",
            str(tmp_path / "unused"),
            "--run-cpu",
            "1",
            "--load-cpus",
            "0-2",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 2
    assert "overlaps" in proc.stderr
    assert not (tmp_path / "unused").exists()


def test_reset_counter(capture: Path):
    (capture / "contention.after.daemon-schedstat").write_text("42 0 0 0\n")
    assert any("backwards" in issue for issue in summary.report(capture)["issues"])


@pytest.mark.parametrize(
    "value", ["<not supported> task-clock", "1 task-clock\n2 task-clock"]
)
def test_missing_or_ambiguous_clock(capture: Path, value: str):
    (capture / "contention.stat").write_text(value)
    assert summary.report(capture)["status"] == "incomplete"


def test_explicit_clock_units(capture: Path):
    path = capture / "idle.stat"
    path.write_text(
        path.read_text().replace("1000000 task-clock", "1.000 msec task-clock")
    )
    assert summary.report(capture)["phases"]["idle"]["client_cpu_ms_per_request"] == 0.5


def test_throttle_field_not_substring(capture: Path):
    (capture / "contention.after.environment").write_text("throttled=0x00008\n")
    assert summary.report(capture)["status"] == "incomplete"


def test_cli_incomplete_json_and_nonzero_exit(capture: Path):
    (capture / "load.exit").write_text("7\n")
    proc = subprocess.run(
        [sys.executable, str(SCRIPT), str(capture), "--json"],
        text=True,
        capture_output=True,
        check=False,
    )
    assert proc.returncode == 2
    assert json.loads(proc.stdout)["status"] == "incomplete"
    assert "Traceback" not in proc.stderr


def test_legacy_is_not_labeled_complete(capture: Path):
    result = summary.report(capture, capture / "settings.tsv")
    assert result["status"] == "legacy-unverified"
    assert any("coverage unverified" in note for note in result["notes"])


def test_saved_reference_matches_whole_prior_summary():
    reference = os.environ.get("DXM1_PROFILE_REFERENCE")
    if not reference:
        pytest.skip(
            "optional external saved reference; raw captures stay outside source control"
        )
    root = Path(reference)
    result = summary.report(root / "pair", root / "legacy-settings.tsv")
    old = json.loads((root / "reported-summary.json").read_text())
    assert result["issues"] == []
    assert result["phases"] == old
