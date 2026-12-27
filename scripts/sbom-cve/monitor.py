# SPDX-License-Identifier: MIT
"""
Host-side CVE monitor for an archived image release (stdlib only).

Runs a separately installed, version-pinned sbom-cve-check against the archived
image SBOM and sealed advisory-database snapshots. No BitBake or kas involved.

  archive    seal a release's artifacts + package map into the evidence dir
  refresh    fetch advisory sources and seal a two-repository snapshot
  calibrate  rescan the archived SBOM with the release's snapshot; the report
             must be byte-identical to the archived release report
  monitor    rescan with a (fresh) snapshot, diff against the release, write
             the scoped worklist (userland) and the kernel counts

Required environment:
  CVE_EVIDENCE_DIR   evidence directory (outside the repo and build/)
  SBOM_CVE_CHECK     path to the pinned scanner executable   (calibrate/monitor/archive)
  NVD_CLONE, CVELIST_CLONE
                     operator-owned full clones of nvd-json-data-feeds and
                     cvelistV5; only fetched into, never scanned  (refresh)

Why snapshots are shaped as they are: sbom-cve-check 1.3.1 resets a DB
checkout to origin/main when local main is behind it, even with
--disable-auto-updates (fixed upstream in 1.3.4). Snapshots are shallow,
self-contained repos whose local main and origin/main both sit at the snapshot
commit and whose remote URL cannot be fetched, so nothing can move them. Every
scan is followed by a check of the repository state and of the repro TOML
git_refs.
"""

import csv
import datetime
import hashlib
import json
import os
import re
import shutil
import subprocess
import tomllib
from collections import Counter, defaultdict
from pathlib import Path

NVD_NAME, CVELIST_NAME = "nvd-fkie", "cvelist"
NVD_URL = "https://github.com/fkie-cad/nvd-json-data-feeds.git"
CVELIST_URL = "https://github.com/CVEProject/cvelistV5.git"
DEAD_REMOTE = "file:///nonexistent/sealed-snapshot"
CACHE_INDEX = ".sbom-cve-check-cache-index.json"
SCAN_ARGS = ["--disable-auto-updates", "--export-process-native", "target",
             "--export-type", "yocto-cve-check-manifest"]


class Fail(Exception):
    pass


# ------------------------------------------------------------------ helpers

def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def evidence():
    v = os.environ.get("CVE_EVIDENCE_DIR")
    if not v:
        raise Fail("CVE_EVIDENCE_DIR is not set")
    p = Path(v)
    p.mkdir(parents=True, exist_ok=True)
    return p.resolve()


def scanner():
    v = os.environ.get("SBOM_CVE_CHECK")
    if not v or not os.access(v, os.X_OK):
        raise Fail("SBOM_CVE_CHECK must point to the scanner executable")
    return v


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def git(repo, *args, check=True):
    r = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    if check and r.returncode:
        raise Fail(f"git {' '.join(args)} in {repo}: {r.stderr.strip()}")
    return r.stdout.strip()


def load(path):
    with open(path) as f:
        return json.load(f)


def dump(path, obj):
    with open(path, "w") as f:
        json.dump(obj, f, indent=2, sort_keys=True)
        f.write("\n")


def log(msg):
    print(f"cve-monitor: {msg}", flush=True)


def scanner_info(exe):
    ver = subprocess.run([exe, "--version"], capture_output=True, text=True).stdout.strip()
    py = Path(exe).with_name("python")
    freeze = ""
    if py.exists():
        freeze = subprocess.run([str(py), "-m", "pip", "freeze"],
                                capture_output=True, text=True).stdout
    return {"version_string": ver, "pip_freeze": sorted(freeze.split())}


# ------------------------------------------------------------ report parsing

def rows(path):
    """(package, CVE) -> row. Duplicate keys are an error, not an overwrite."""
    out = {}
    for pk in load(path)["package"]:
        for i in pk.get("issue", []):
            k = (pk["name"], i["id"])
            if k in out:
                raise Fail(f"duplicate row {k} in {path}")
            out[k] = {"status": i["status"], "detail": i.get("detail", ""),
                      "version": pk.get("version", ""),
                      "score": i.get("scorev3", ""), "link": i.get("link", "")}
    return out


def delta(a, b):
    """Full two-direction delta of two row maps (a = reference)."""
    ka, kb = set(a), set(b)
    return {
        "reference_only": sorted(map(list, ka - kb)),
        "run_only": sorted(map(list, kb - ka)),
        "status_changed": sorted([list(k), a[k]["status"], b[k]["status"]]
                                 for k in ka & kb if a[k]["status"] != b[k]["status"]),
        "detail_changed": sorted(list(k) for k in ka & kb
                                 if a[k]["status"] == b[k]["status"]
                                 and a[k]["detail"] != b[k]["detail"]),
        "version_changed": sorted([list(k), a[k]["version"], b[k]["version"]]
                                  for k in ka & kb if a[k]["version"] != b[k]["version"]),
    }


# ------------------------------------------------------------- DB snapshots

def make_snapshot(src, sha, dest, url):
    """Shallow self-contained repo at sha; local main == origin/main == sha."""
    if dest.exists():
        raise Fail(f"snapshot {dest} already exists")
    dest.mkdir(parents=True)
    git(dest, "init", "-q", "-b", "main")
    git(dest, "fetch", "-q", "--depth", "1", "--no-tags", str(src), sha)
    git(dest, "checkout", "-q", "-B", "main", sha)
    git(dest, "remote", "add", "origin", DEAD_REMOTE)
    git(dest, "update-ref", "refs/remotes/origin/main", sha)
    git(dest, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
    git(dest, "config", "branch.main.remote", "origin")
    git(dest, "config", "branch.main.merge", "refs/heads/main")
    with open(dest / ".git" / "info" / "exclude", "a") as f:
        f.write(CACHE_INDEX + "\n")
    return {"path": dest.name, "git_url": url, "commit": sha,
            "tree": git(dest, "rev-parse", "HEAD^{tree}"),
            "commit_date": git(dest, "log", "-1", "--format=%cI", sha)}


def verify_snapshot(dest, entry):
    """Raise unless the checkout is exactly the sealed snapshot."""
    sha = entry["commit"]
    problems = []
    if git(dest, "rev-parse", "HEAD") != sha:
        problems.append("HEAD moved")
    if git(dest, "rev-parse", "HEAD^{tree}") != entry["tree"]:
        problems.append("tree differs")
    if git(dest, "symbolic-ref", "-q", "--short", "HEAD", check=False) != "main":
        problems.append("not on branch main")
    if git(dest, "rev-parse", "main") != sha:
        problems.append("main moved")
    refs = git(dest, "for-each-ref", "--format=%(refname) %(objectname)").splitlines()
    want = {f"refs/heads/main {sha}", f"refs/remotes/origin/main {sha}",
            f"refs/remotes/origin/HEAD {sha}"}
    if set(refs) != want:
        problems.append(f"unexpected refs {sorted(set(refs) ^ want)}")
    if git(dest, "status", "--porcelain"):
        problems.append("working tree not clean")
    if problems:
        raise Fail(f"snapshot {dest} not intact: {'; '.join(problems)}")


def snapshot_paths(feeds_dir, rec):
    return {NVD_NAME: feeds_dir / "databases" / rec["nvd"]["path"],
            CVELIST_NAME: feeds_dir / "databases" / rec["cvelist"]["path"]}


def check_repro(repro, rec):
    t = tomllib.loads(Path(repro).read_text())
    want = {NVD_NAME: rec["nvd"]["commit"], CVELIST_NAME: rec["cvelist"]["commit"]}
    got = {d.get("name"): d.get("git_ref") for d in t.get("databases", {}).values()}
    if got != want:
        raise Fail(f"repro TOML git_refs {got} differ from snapshot {want}")


# --------------------------------------------------------------- scanning

def scan(exe, sbom, feeds_dir, rec, outdir):
    outdir.mkdir(parents=True, exist_ok=True)
    verify_snapshot(snapshot_paths(feeds_dir, rec)[NVD_NAME], rec["nvd"])
    verify_snapshot(snapshot_paths(feeds_dir, rec)[CVELIST_NAME], rec["cvelist"])
    report, repro, logf = outdir / "report.yocto.json", outdir / "repro.toml", outdir / "scan.log"
    cmd = [exe, "--sbom-path", str(sbom), *SCAN_ARGS,
           "--export-path", str(report), "--gen-repro-config", str(repro)]
    env = dict(os.environ, SBOM_CVE_CHECK_DATABASES_DIR=str(feeds_dir / "databases"))
    t0 = datetime.datetime.now()
    with open(logf, "w") as lf:
        lf.write("$ " + " ".join(cmd) + "\n")
        lf.flush()
        r = subprocess.run(cmd, env=env, stdout=lf, stderr=subprocess.STDOUT)
    if r.returncode:
        raise Fail(f"scanner exited {r.returncode}; see {logf}")
    verify_snapshot(snapshot_paths(feeds_dir, rec)[NVD_NAME], rec["nvd"])
    verify_snapshot(snapshot_paths(feeds_dir, rec)[CVELIST_NAME], rec["cvelist"])
    check_repro(repro, rec)
    rows(report)  # valid JSON, no duplicate keys
    return {"command": cmd, "seconds": round((datetime.datetime.now() - t0).total_seconds()),
            "report_sha256": sha256(report), "repro_sha256": sha256(repro)}


# ------------------------------------------------------------------ refresh

def cmd_refresh(a):
    ev = evidence()
    nvd, cl = os.environ.get("NVD_CLONE"), os.environ.get("CVELIST_CLONE")
    if not (nvd and cl):
        raise Fail("NVD_CLONE and CVELIST_CLONE must be set")
    fdir = ev / "feeds" / a.feeds
    srcs = {"nvd": (Path(nvd), a.nvd_ref, NVD_URL, NVD_NAME),
            "cvelist": (Path(cl), a.cvelist_ref, CVELIST_URL, CVELIST_NAME)}
    refs = {}
    for k, (src, ref, url, name) in srcs.items():
        if not ref:
            if not a.no_fetch:
                log(f"fetching {src}")
                git(src, "fetch", "--no-tags", "origin", "main")
            ref = git(src, "rev-parse", "refs/remotes/origin/main")
        refs[k] = git(src, "rev-parse", "--verify", f"{ref}^{{commit}}")
    if (fdir / "record.json").exists():
        old = load(fdir / "record.json")
        if (old["nvd"]["commit"], old["cvelist"]["commit"]) == (refs["nvd"], refs["cvelist"]):
            log(f"feeds {a.feeds} already sealed at the same commits: no-op")
            return
        raise Fail(f"feeds {a.feeds} exists with different commits")
    if fdir.exists():
        raise Fail(f"{fdir} exists without a record (failed earlier?); remove it explicitly")
    rec = {"id": a.feeds, "created": now()}
    for k, (src, _, url, name) in srcs.items():
        log(f"snapshot {name} @ {refs[k][:12]}")
        rec[k] = make_snapshot(src, refs[k], fdir / "databases" / name, url)
    dump(fdir / "record.json", rec)
    log(f"sealed feeds {a.feeds}: nvd {refs['nvd'][:12]} ({rec['nvd']['commit_date']}), "
        f"cvelist {refs['cvelist'][:12]} ({rec['cvelist']['commit_date']})")


# ------------------------------------------------------------------ archive

PKG_RE = re.compile(r"http://spdx\.org/spdxdocs/(.+)-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}"
                    r"-[0-9a-f]{4}-[0-9a-f]{12}/")
KERNEL_PKG = re.compile(r"^kernel-(\d|image|base)|^kernel$")


def package_map(spdx, manifest):
    """Installed binary package -> recipe, from the archived SPDX and manifest."""
    g = load(spdx)["@graph"]
    inst = {}
    for x in g:
        if x.get("type") == "software_Package" and x.get("software_primaryPurpose") == "install":
            m = PKG_RE.match(x["spdxId"])
            if not m:
                raise Fail(f"cannot derive recipe from {x['spdxId']}")
            inst.setdefault(x["name"], set()).add((m.group(1), x.get("software_packageVersion", "")))
    man = {}
    for line in Path(manifest).read_text().splitlines():
        parts = line.split()
        if len(parts) == 3:
            man[parts[0]] = (parts[1], parts[2])
    pkgs, unmapped = {}, []
    for name, (arch, ver) in sorted(man.items()):
        recs = inst.get(name)
        if not recs or len(recs) != 1:
            unmapped.append(name)
            continue
        recipe, _ = next(iter(recs))
        pkgs[name] = {"recipe": recipe, "version": ver, "arch": arch}
    kernel = sorted({v["recipe"] for n, v in pkgs.items() if KERNEL_PKG.match(n)})
    return {"packages": pkgs, "unmapped_manifest_packages": unmapped,
            "all_spdx_recipes": sorted({r for v in inst.values() for r, _ in v}),
            "kernel_recipes": kernel}


def cmd_archive(a):
    ev = evidence()
    exe = scanner()
    rdir = ev / "releases" / a.release
    base = f"{a.image}-{a.machine}.rootfs-{a.stamp}"
    d = Path(a.image_dir)
    srcs = {"spdx": d / f"{base}.spdx.json",
            "report": d / f"{base}.sbom-cve-check.yocto.json",
            "manifest": d / f"{base}.manifest",
            "enriched_spdx": d / f"{base}.sbom-cve-check.spdx.json",
            "testdata": d / f"{base}.testdata.json"}
    for k, p in srcs.items():
        if not p.is_file():
            raise Fail(f"missing {k}: {p}")
    frec = load(ev / "feeds" / a.feeds / "record.json")
    meta = dict(kv.split("=", 1) for kv in a.meta)
    arts = {k: {"file": p.resolve().name, "sha256": sha256(p.resolve()),
                "size": p.resolve().stat().st_size} for k, p in srcs.items()}
    if (rdir / "record.json").exists():
        old = load(rdir / "record.json")
        if all(old["artifacts"].get(k, {}).get("sha256") == v["sha256"] for k, v in arts.items()):
            log(f"release {a.release} already archived with identical content: no-op")
            return
        raise Fail(f"release {a.release} exists with different content")
    if rdir.exists():
        raise Fail(f"{rdir} exists without a record; remove it explicitly")
    (rdir / "artifacts").mkdir(parents=True)
    for k, p in srcs.items():
        shutil.copyfile(p.resolve(), rdir / "artifacts" / arts[k]["file"])
        (rdir / "artifacts" / arts[k]["file"]).chmod(0o444)
    pm = package_map(rdir / "artifacts" / arts["spdx"]["file"],
                     rdir / "artifacts" / arts["manifest"]["file"])
    dump(rdir / "artifacts" / "package-map.json", pm)
    (rdir / "artifacts" / "package-map.json").chmod(0o444)
    arts["package_map"] = {"file": "package-map.json",
                           "sha256": sha256(rdir / "artifacts" / "package-map.json")}
    rec = {"id": a.release, "archived": now(), "image": a.image, "machine": a.machine,
           "build_stamp": a.stamp, "build": meta, "artifacts": arts,
           "feeds": {"id": a.feeds, "nvd": frec["nvd"]["commit"],
                     "cvelist": frec["cvelist"]["commit"]},
           "scanner": {"path_basename": Path(exe).name, **scanner_info(exe)},
           "scan_args": SCAN_ARGS}
    if a.provenance_note:
        rec["provenance_note"] = a.provenance_note
    dump(rdir / "record.json", rec)
    log(f"archived {a.release}: {len(pm['packages'])} installed packages mapped, "
        f"{len(pm['unmapped_manifest_packages'])} unmapped, kernel recipes {pm['kernel_recipes']}")


# --------------------------------------------------------------- calibrate

def release(ev, rid):
    rdir = ev / "releases" / rid
    rec = load(rdir / "record.json")
    return rdir, rec


def cmd_calibrate(a):
    ev, exe = evidence(), scanner()
    rdir, rec = release(ev, a.release)
    if scanner_info(exe)["version_string"] != rec["scanner"]["version_string"]:
        raise Fail("scanner version differs from the release record")
    fdir = ev / "feeds" / rec["feeds"]["id"]
    frec = load(fdir / "record.json")
    out = rdir / "calibration"
    if out.exists():
        shutil.move(str(out), str(out) + ".prev-" + now().replace(":", ""))
    sbom = rdir / "artifacts" / rec["artifacts"]["spdx"]["file"]
    ref = rdir / "artifacts" / rec["artifacts"]["report"]["file"]
    info = scan(exe, sbom, fdir, frec, out)
    same = (out / "report.yocto.json").read_bytes() == ref.read_bytes()
    res = {"release": a.release, "when": now(), "pass": same,
           "reference_sha256": sha256(ref), "run_sha256": info["report_sha256"],
           "feeds": rec["feeds"], "scan": info}
    if not same:
        res["delta"] = delta(rows(ref), rows(out / "report.yocto.json"))
    dump(out / "result.json", res)
    log(f"calibration {'PASS: byte-identical' if same else 'FAIL'} "
        f"({info['seconds']} s, {len(rows(ref))} rows)")
    if not same:
        raise Fail("calibration failed; delta in " + str(out / "result.json"))


# ----------------------------------------------------------------- monitor

def completed_runs(mdir, exclude):
    runs = [p for p in mdir.glob("*/COMPLETE") if p.parent.name != exclude]
    return sorted(runs, key=lambda p: p.read_text())


def cmd_monitor(a):
    ev, exe = evidence(), scanner()
    rdir, rec = release(ev, a.release)
    cal = rdir / "calibration" / "result.json"
    if not cal.exists() or not load(cal)["pass"]:
        raise Fail("release has no passing calibration")
    fdir = ev / "feeds" / a.feeds
    frec = load(fdir / "record.json")
    out = ev / "monitor" / a.release / a.run
    inputs = {"release": a.release, "feeds": a.feeds, "nvd": frec["nvd"]["commit"],
              "cvelist": frec["cvelist"]["commit"]}
    if (out / "COMPLETE").exists():
        if load(out / "run.json")["inputs"] == inputs:
            log(f"run {a.run} already complete with the same inputs: no-op")
            return
        raise Fail(f"run {a.run} exists with different inputs; use a new RUN id")
    if out.exists():
        shutil.move(str(out), str(out) + ".failed-" + now().replace(":", ""))
    if scanner_info(exe)["version_string"] != rec["scanner"]["version_string"]:
        raise Fail("scanner version differs from the release record")
    sbom = rdir / "artifacts" / rec["artifacts"]["spdx"]["file"]
    info = scan(exe, sbom, fdir, frec, out)
    a_rows = rows(rdir / "artifacts" / rec["artifacts"]["report"]["file"])
    b_rows = rows(out / "report.yocto.json")
    pm = load(rdir / "artifacts" / "package-map.json")
    work = worklist(a_rows, b_rows, pm)
    prev = completed_runs(ev / "monitor" / a.release, a.run)
    prev_delta = None
    if prev:
        prev_rows = rows(prev[-1].parent / "report.yocto.json")
        prev_delta = {"previous_run": prev[-1].parent.name, **delta(prev_rows, b_rows)}
    write_outputs(out, work, delta(a_rows, b_rows), prev_delta)
    dump(out / "run.json", {"inputs": inputs, "scan": info, "finished": now(),
                            "ledger": work["ledger"], "feeds_dates": {
                                "nvd": frec["nvd"]["commit_date"],
                                "cvelist": frec["cvelist"]["commit_date"]}})
    (out / "COMPLETE").write_text(now() + "\n")
    L = work["ledger"]
    log(f"monitor {a.run} complete: userland worklist {L['userland_new_unpatched_installed']} rows "
        f"/ {L['userland_new_unpatched_installed_recipes']} recipes; kernel new unpatched "
        f"{L['kernel_new_unpatched']} (open {L['kernel_open_unpatched']}); output {out}")


def worklist(a, b, pm):
    pkgs = pm["packages"]
    installed = defaultdict(list)
    for n, v in pkgs.items():
        installed[v["recipe"]].append(n)
    known = set(pm["all_spdx_recipes"])
    kernel = set(pm["kernel_recipes"])
    release_cves = {c for (_, c) in a}
    led = Counter()
    items, carry, review = [], [], []
    for k in sorted(b):
        recipe, cve = k
        r, o = b[k], a.get(k)
        led["run_rows"] += 1
        if r["status"] != "Unpatched":
            continue
        led["run_unpatched"] += 1
        new = o is None or o["status"] != "Unpatched"
        if recipe in kernel:
            led["kernel_open_unpatched"] += 1
            led["kernel_new_unpatched"] += new
            continue
        led["userland_unpatched"] += 1
        row = {"recipe": recipe, "cve": cve, "release_status": o["status"] if o else "absent",
               "run_status": r["status"], "version": r["version"], "cvss3": r["score"],
               "cve_new_to_report": cve not in release_cves,
               "installed_packages": " ".join(sorted(installed.get(recipe, []))),
               "detail": r["detail"], "link": r["link"]}
        if recipe not in installed:
            bucket = "no_installed_package" if recipe in known else "unmapped"
            led[f"userland_{bucket}"] += 1
            if new:
                led[f"userland_new_{bucket}"] += 1
                review.append({**row, "bucket": bucket})
            continue
        if new:
            led["userland_new_unpatched_installed"] += 1
            items.append(row)
        else:
            led["userland_carry_forward_installed"] += 1
            carry.append(row)
    led["userland_new_unpatched_installed_recipes"] = len({i["recipe"] for i in items})
    led["release_rows"] = len(a)
    led["release_unpatched"] = sum(v["status"] == "Unpatched" for v in a.values())
    led["rows_added_vs_release"] = len(set(b) - set(a))
    led["rows_removed_vs_release"] = len(set(a) - set(b))
    items.sort(key=lambda r: (-float(r["cvss3"] or 0), r["recipe"], r["cve"]))
    return {"worklist": items, "carry_forward": carry, "review": review, "ledger": dict(led),
            "kernel_recipes": sorted(kernel)}


def write_outputs(out, work, d_rel, d_prev):
    cols = ["recipe", "cve", "release_status", "run_status", "cvss3", "version",
            "cve_new_to_report", "installed_packages", "link", "detail"]
    for name, data in (("worklist", work["worklist"]), ("carry-forward", work["carry_forward"]),
                       ("review-not-installed-or-unmapped", work["review"])):
        with open(out / f"{name}.csv", "w", newline="") as f:
            w = csv.DictWriter(f, cols + (["bucket"] if name.startswith("review") else []),
                               extrasaction="ignore")
            w.writeheader()
            w.writerows(data)
    dump(out / "worklist.json", {k: work[k] for k in ("ledger", "kernel_recipes", "worklist")})
    dump(out / "delta-vs-release.json", d_rel)
    if d_prev:
        dump(out / "delta-vs-previous-run.json", d_prev)
    L = work["ledger"]
    by_recipe = Counter(i["recipe"] for i in work["worklist"])
    lines = ["# CVE monitor summary", "",
             "Count ledger (rows are recipe/CVE pairs from the scanner's Yocto report):", ""]
    lines += [f"- {k}: {v}" for k, v in sorted(L.items())]
    lines += ["", "Userland worklist = Unpatched now, not Unpatched in the release report,",
              "recipe has an installed binary package in the archived image, recipe is not",
              "the kernel. Kernel rows are counted only. EPSS is not applied (unknown).", "",
              "## Worklist by recipe (rows)", ""]
    lines += [f"- {r}: {n}" for r, n in by_recipe.most_common()]
    (out / "summary.md").write_text("\n".join(lines) + "\n")


# --------------------------------------------------------------------- main

def register(sp):
    s = sp.add_parser("archive", help="archive release artifacts and a package map")
    s.add_argument("--release", required=True)
    s.add_argument("--image-dir", required=True)
    s.add_argument("--image", required=True)
    s.add_argument("--machine", required=True)
    s.add_argument("--stamp", required=True)
    s.add_argument("--feeds", required=True, help="sealed snapshot the release was scanned with")
    s.add_argument("--meta", action="append", default=[], metavar="KEY=VALUE")
    s.add_argument("--provenance-note", help="how the feeds snapshot was established, "
                   "e.g. reconstructed by calibration rather than recorded at scan time")
    s.set_defaults(fn=cmd_archive)
    s = sp.add_parser("refresh", help="fetch and seal advisory snapshots")
    s.add_argument("--feeds", required=True)
    s.add_argument("--nvd-ref")
    s.add_argument("--cvelist-ref")
    s.add_argument("--no-fetch", action="store_true")
    s.set_defaults(fn=cmd_refresh)
    s = sp.add_parser("calibrate", help="verify an archived scan is reproducible")
    s.add_argument("--release", required=True)
    s.set_defaults(fn=cmd_calibrate)
    s = sp.add_parser("monitor", help="compare a new scan with an archived release")
    s.add_argument("--release", required=True)
    s.add_argument("--feeds", required=True)
    s.add_argument("--run", required=True)
    s.set_defaults(fn=cmd_monitor)
