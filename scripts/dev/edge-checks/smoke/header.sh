#!/usr/bin/env bash
# On-device smoke test for the edge-ai distro: the running product's
# properties, on every board, from the image's own facts.
#
# Owns: board identity, system health, /data and the persistence binds,
# journald/machine-id/sshd-key persistence, the container runtime (root,
# rootless, edge-ctr, Quadlet, user API), RAUC pre-flight (installed, keyring,
# data directory), security baseline, the accelerator stack, the RPi 5 fan, networking.
# The verity suite owns the boot chain:
# cmdline, dm-verity, slot FITs/ESP entries, boot env and RAUC slot state.
#
# Run as devel (or root); sudo only where required; non-destructive apart
# from short-lived test containers and, on dev images, one stored core dump. Assembled on the host and piped over ssh:
#   scripts/dev/edge-checks/build.sh smoke | ssh devel@<board> bash -s
#   scripts/dev/edge-checks/build.sh smoke | ssh devel@<board> 'EDGE_CHECK_IDS="accel.*" bash -s'
#   scripts/dev/edge-checks/build.sh smoke | bash -s -- --list
