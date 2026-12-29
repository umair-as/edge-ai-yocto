# Build system

`make` composes a kas stack and runs one command in it. `make help` lists the
targets, the capability flags and the settings; this page explains how the
pieces fit.

## Composition

```
kas/base.yml : kas/machines/<BOARD>.yml : kas/local.yml : <flag fragments> : kas/boot/<LAYOUT>.yml
```

- `kas/base.yml` holds the distro, the pinned layer set and the base
  `local.conf`. The machine fragment includes the board's BSP and accelerator.
- A capability flag `FLAG=1` adds one fragment; the flag table at the top of
  the Makefile maps each flag to its file, and `make help` prints each
  fragment's first comment line. Adding a flag is one table entry plus its
  fragment.
- `kas/local.yml` (gitignored, template `kas/local.yml.example`) follows the
  machine when it exists. It carries host settings — cache paths, parallelism,
  credentials — and never selects the board.

`make -s stack BOARD=<board>` prints this composition without invoking kas.
Pass the same capability flags and layout as the intended build.

### Why different build trees contain the same overrides

Each `build/<BOARD>/conf/local.conf` includes the shared host settings.
An assignment such as `RM_WORK_EXCLUDE:append:raspberrypi5 = " linux-edge-mainline"`
can appear in every tree. BitBake applies it only when the machine override
is active. An unqualified `+=` applies to every tree that includes the overlay.
Edit the kas input because kas regenerates the configuration.

Wrynose's `rm_work.bbclass` adds each recipe inheriting `kernel` to its own
exclusion list during task preprocessing. Check the recipe's
`temp/log.do_rm_work` for the actual skip decision. Use machine overrides
for additional work trees you need to keep on just one board.

Only the Pi machine includes `kas/tpm.yml`. Check `conf/bblayers.conf` for
enabled layers and the deployed rootfs manifest for installed packages.
A layer can also change an existing recipe through a matching append.

Layer clones live in `.kas/` (`KAS_WORK_DIR`). In a linked Git checkout,
Make and `scripts/env.sh` pin this path to that checkout even if the caller
has inherited a different layer directory. `KAS_REPO_REF_DIR` points at a
host-local git-alternates cache scoped per release line
(`/mnt/yocto-nvme/layers-wrynose`); kas copies objects from it instead of
fetching. The default applies only where that directory exists; without it kas
makes full clones. Pins are enforced either way. See ADR-0002.

## Build directories

Each board builds in `build/<BOARD>/`. All boards share `DL_DIR` and
`SSTATE_DIR`: sstate keys on task signatures, not paths, so separate trees
cost no cache. A tree's `TMPDIR` cannot move (`sanity.bbclass` refuses a
relocated `TMPDIR`).

The Makefile sets `KAS_BUILD_DIR` with `override`: a value inherited from the
shell (`scripts/env.sh`, or a shell that last built another board) never
selects the tree.

## Build settings

`EDGE_PROFILE`, `BUNDLE_IMAGE_NAME` and `EDGE_BUNDLE_SBOM_CVE` are read at
bitbake startup, before any conf file is parsed, so they have to arrive in
the environment. `kas/base.yml` lists them under `env:`; kas forwards each
one to bitbake and adds it to `BB_ENV_PASSTHROUGH_ADDITIONS`. A `null` entry
is forwarded only when set, so the conf default (`?=`) applies otherwise.

Each make target sets the values it needs on its kas command. The Makefile
`unexport`s the three names, so a value exported in the calling shell does
not reach the build: `make prod` builds the prod tier whatever the shell
holds. Raw `kas shell` invocations (after `. scripts/env.sh`) do pass a value
from the shell, because kas reads its `env:` keys from the caller.

## On-disk layout

`LAYOUT=esd` (default; MBR, eSD/SD boot) or `LAYOUT=emmc` (GPT user area grown
by systemd-repart). Any layout other than `esd` is the fragment
`kas/boot/<layout>.yml`, which sets `EDGE_BOOT_TARGET`.

The layout a build target last selected (written before bitbake runs) is
stamped in
`build/<BOARD>/edge-layout`. Build targets reuse it when `LAYOUT` is not
given, so `make dev LAYOUT=emmc` followed by `make bundle` produces an eMMC
bundle. A build target given a `LAYOUT` different from the stamp refuses to
run; `LAYOUT_CHANGE=1` switches the tree. `make parse` ignores the stamp and
uses `LAYOUT` or `esd`, so parse checks do not depend on the tree. `make
info` prints the layout in effect. `EDGE_PROFILE=` applies to `make parse`,
`make shell` and `make layers`.

## Bundles

`make bundle` builds `edge-bundle`, which depends on the image's
`do_image_complete`; a separate `make dev` first is not needed.
`IMAGE=dev|prod` selects the image and its tier together. `SBOM_CVE=1` adds
the image SBOM and CVE report to a dev bundle; prod bundles always carry it.

Bundle targets need the RAUC signing chain under `keys/dev/rauc/`
(`scripts/rauc-init-certs.sh`). Image builds need its recipient key when
bundle encryption is on (`EDGE_ENABLE_RAUC_BUNDLE_ENCRYPTION`, default `1` on dev and `0` on prod);
make prints a note when the key is missing and no composed kas file turns
encryption off.

## Maintenance targets

- `make clean-lock` removes `bitbake.lock` only when no server holds it.
  Removing a held lock leaves the server's flock on the unlinked inode, and
  the next bitbake starts a second server on the same `TMPDIR`.
- `make purge CONFIRM=1` removes `.kas/` and `build/`, i.e. every board's
  `TMPDIR`. It does not use `kas purge`, which on kas 4.8.2 also removes
  `KAS_REPO_REF_DIR`. Downloads, sstate and `kas/local.yml` are untouched.
- `make lock` writes `kas/base.lock.yml`, freezing floating branches to SHAs.
- `make cve ARGS='<subcommand> …'` runs host analysis and release monitoring.
  Use `make cve` for help and see [CVE triage](../../security/cve-triage.md).
- `make dtb-diff OLD=… NEW=…` compares two DTBs or UKIs node by node (status,
  `reg`, `compatible`) and fails when a node becomes enabled that `ACCEPT=`
  does not list. It is a review aid for kernel and layer bumps, not a full
  device-tree equivalence check.
- To tell whether a change leaves the kernel alone, `bitbake -S none virtual/kernel`
  writes one `<stamp>.<task>.sigdata.<hash>` file per task; two runs compare by
  task name over the files each run wrote (an old and a new `sigdata` file for
  one task can sit side by side), and `bitbake-diffsigs` on two exact files
  names the change (`-t` compares the two newest files, which can belong to
  unrelated runs). The
  signature run is not free of side effects: OE removes the deploy outputs of
  tasks whose signature changed at runqueue start, although no task runs.
  Every kernel recipe checksums each directory on its `FILESEXTRAPATHS`, so a
  new file in the shared `recipes-kernel/linux/files/` changes all kernels.
- `scripts/dev/preserve-deploy.sh <board> <label>` copies a board's deploy
  directory to `build/deploy-preserved/` before a rebuild or a signature run
  replaces or removes its outputs.
