# SELinux on EDGE AI OS

How to read SELinux labels and denials, and how this distro wires SELinux in.
It assumes Linux experience and no SELinux experience. The images boot
**permissive** with the **MCS** reference policy: denials are logged and
nothing is blocked.

- New to SELinux: read [Concepts](#concepts), then [Reading a denial](#reading-a-denial).
- Something is denied: go to [Reading a denial](#reading-a-denial).
- Changing the policy or the build: go to [Where it is configured](#where-it-is-configured).

## Concepts

File permissions are discretionary: the owner sets them and root bypasses
them. SELinux adds mandatory access control. The kernel first applies the
usual permission check, then asks the loaded policy. Both must allow the
access, including for root.

**Labels.** Every process and object carries a label with four fields:

```
system_u : object_r : etc_t : s0
user       role       type    level
```

Policy decisions here rest almost entirely on the **type**. The type of a
process is called its domain.

**Rules.** The policy is default-deny. An access needs a matching rule:

```
allow sshd_t var_log_t:file { open read append };
#     domain object     class permissions
```

**Where labels come from.**

| Object | Source |
|---|---|
| Files | The `security.selinux` extended attribute. A/B images are labelled at build time, before the dm-verity tree is created |
| Processes | Inherited from the parent, or changed by a `type_transition` rule when a program is executed |
| Sockets, IPC, `/proc`, `/sys` | Assigned by the policy |

**Modes.**

| Mode | Policy checked | Denials logged | Denials blocked |
|---|---|---|---|
| Disabled | no | no | no |
| Permissive (this distro) | yes | yes | no |
| Enforcing | yes | yes | yes |

`setenforce 1` and `setenforce 0` switch between enforcing and permissive
until the next reboot.

**Other security modules.** SELinux runs alongside lockdown, Yama, Landlock
and the BPF LSM. `CONFIG_LSM="lockdown,yama,landlock,selinux,bpf"` sets the
order. BPF stays last: the first module that implements the
`/proc/PID/attr` hooks handles them, and the BPF module's defaults return
`-EINVAL`. Ahead of SELinux it breaks `getcon()` and `setfscreatecon()`,
and socket units lose their labels.

### Why the MCS policy

Podman and netavark label their directories with four-field contexts such as
`system_u:object_r:container_file_t:s0`. A policy without levels, such as
`refpolicy-standard`, rejects them with `EINVAL`. That is a validity check on
the label, so it fails in permissive mode too and
`--security-opt label=disable` does not avoid it. It breaks rootless
networking. `refpolicy-mcs` has the same modules plus the level field.

## Inspecting a system

```sh
getenforce                   # Permissive
sestatus                     # mode and loaded policy (mcs)
id -Z                        # label of the current shell
ls -Z /etc/passwd            # label of a file
ps -eo label,pid,comm        # labels of processes
```

The dev image also has the policy tools used below: `audit2allow`,
`semanage`, `semodule`, `sesearch` and `seinfo`. The prod image keeps only
status, policy loading and labelling tools, so analyse its denials on a dev
image or a workstation.

## Reading a denial

List denials as root:

```sh
sudo ausearch -m AVC -ts boot        # since boot
sudo ausearch -m AVC -ts recent      # last 10 minutes
```

An example:

```
type=AVC msg=audit(...): avc:  denied  { read } for  pid=1234
  comm="myapp" name="config.toml" dev="mmcblk0p4" ino=98765
  scontext=system_u:system_r:edge_app_t:s0
  tcontext=system_u:object_r:data_t:s0
  tclass=file permissive=1
```

| Field | Meaning |
|---|---|
| `{ read }` | The access that was denied |
| `scontext` | The process: domain `edge_app_t` |
| `tcontext`, `tclass` | The object: a `file` of type `data_t` |
| `permissive=1` | Logged only. The access went ahead |

Decide which of three cases it is **before** changing anything:

1. **The file has the wrong label.** Compare `ls -Z FILE` with
   `matchpathcon FILE`. Fix the label, not the policy.
2. **The policy lacks a rule for a legitimate access.** Check the existing
   rules with `sesearch --allow -s edge_app_t -t data_t`, then draft one:

   ```sh
   sudo ausearch -m AVC -ts recent | audit2allow -M edge-fix
   cat edge-fix.te            # read every rule before using it
   ```

3. **The program should not do this.** Fix the program.

`audit2allow` turns every denial it is given into a rule, including unwanted
ones. Filter the input and review the output.

### Applying a fix

`/etc/selinux` is on the read-only verity root of an A/B image. `semodule -i`
and `semanage` rewrite files there, so they cannot install a policy change on
such an image.

- **Permanent fix:** add the rule or file context to the policy built from
  source and install a new image. The build labels the root filesystem.
- **Quick experiment on `/data`:** `chcon -t TYPE FILE` changes one label.
  `restorecon -Rv DIR` puts the policy's label back.
- **Testing a module:** use an image with a writable root, such as
  [netboot](../dev/netboot/README.md):

  ```sh
  semodule -i edge-fix.pp       # install
  semodule -l | grep edge       # confirm
  semodule -r edge-fix          # remove
  ```

## Where it is configured

| Part | File | What it sets |
|---|---|---|
| Layer | `kas/base.yml` | `meta-selinux`, pinned by commit |
| Distro | [`edge-floor.inc`](../../meta-edge-distro/conf/distro/include/edge-floor.inc) | `selinux` in `DISTRO_FEATURES`, `refpolicy-mcs`, `DEFAULT_ENFORCING = "permissive"` |
| Kernel | [`security-hardening.cfg`](../../meta-edge-bsp/recipes-kernel/linux/files/cfg/security-hardening.cfg) | `CONFIG_SECURITY_SELINUX*` and `CONFIG_LSM` |
| Packages | [`packagegroup-edge-security.bb`](../../meta-edge-bsp/recipes-core/packagegroups/packagegroup-edge-security.bb) | Policy and tools per tier |
| Kernel arguments | [`edge-verity-settings.bbclass`](../../meta-edge-distro/classes/edge-verity-settings.bbclass) | `security=selinux`, inside the signed FIT or the UKI |
| Labelling | [`edge-image.bbclass`](../../meta-edge-distro/classes/edge-image.bbclass) | Runs `setfiles` on the root filesystem. A failure stops the build |

The `selinux` distro feature is what turns support on in other recipes.
`meta-selinux` ships appends for recipes such as `openssh`, `dbus`,
`util-linux` and `shadow` that enable their existing SELinux option when the
feature is set. Those recipes need no change in this repository.

`refpolicy-mcs` is named in both `edge-floor.inc` and the packagegroup. Keep
them the same, or the image contains two policies.

## Checking an image

```sh
grep -o security=selinux /proc/cmdline
cat /sys/kernel/security/lsm              # includes selinux, before bpf
sestatus                                  # enabled, mcs, permissive
systemctl is-active auditd
sudo ausearch -m AVC -ts boot
```

## Recovery

- **Something is blocked while enforcing and the system still runs:**
  `sudo setenforce 0`, collect the denials, fix the policy, rebuild.
- **An enforcing image does not boot:** let U-Boot or systemd-boot fall back
  to the other slot, or select it by hand, then install a corrected bundle.
  On a verity slot the kernel arguments come from the signed FIT, so setting
  `EXTRA_KERNEL_ARGS` or `selinux=0` in the U-Boot environment has no effect.
- **A file on the root filesystem has the wrong label:** correct the policy
  or the recipe and rebuild. Do not create `/.autorelabel`: relabelling would
  break the verity hash, and the image class removes that file.

## Moving to enforcing

Permissive logs are the input. Run the real workload, resolve every denial
as above, and repeat until a full run is clean. Enforcing also needs:

- policy for this distro's own services and correct labels on persistent
  `/data` and the accelerator device nodes
- `DEFAULT_ENFORCING` changed in `edge-floor.inc`
- `CONFIG_SECURITY_SELINUX_DEVELOP` and `CONFIG_SECURITY_SELINUX_BOOTPARAM`
  dropped from the prod kernel, tracked in the
  [kernel hardening baselines](kernel-config/README.md)

## References

- [The SELinux Notebook](https://github.com/SELinuxProject/selinux-notebook),
  the full reference for the concepts above
- [Reference Policy](https://github.com/SELinuxProject/refpolicy), the source
  of `refpolicy-mcs`
- [meta-selinux](https://git.yoctoproject.org/meta-selinux), the layer, with
  its own README and FAQ
