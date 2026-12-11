# SPDX-License-Identifier: MIT
"""Cooperative admission for the build launcher and BitBake preflight."""

import fcntl
import os
import pwd
from pathlib import Path


class HostBuildBusy(RuntimeError):
    pass


def host_lock_path():
    override = os.environ.get("EDGE_BUILD_HOST_LOCK")
    if override:
        return Path(override).expanduser().resolve()
    # One path with no fallback: a second choice would let two sessions that see
    # different directories both be admitted. /tmp and /run/user can be private
    # to a sandbox. Where this one is not writable, the build is refused.
    home = Path(pwd.getpwuid(os.getuid()).pw_dir)
    return home / ".cache" / "edge-agent-build.lock"


def acquire_host_lock(path):
    Path(path).parent.mkdir(exist_ok=True)
    lock = open(path, "a")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lock.close()
        raise HostBuildBusy(
            f"Another build owns the host lock {path}; one build at a time"
        ) from None
    except OSError:
        lock.close()
        raise
    return lock
