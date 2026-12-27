#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Fail unless an OP-TEE core holds the expected TA public key and not the
published default one."""

import sys

from cryptography.hazmat.primitives import serialization


def modulus(path):
    with open(path, "rb") as f:
        data = f.read()
    if b"PRIVATE KEY" in data:
        key = serialization.load_pem_private_key(data, password=None).public_key()
    else:
        key = serialization.load_pem_public_key(data)
    return key.public_numbers().n.to_bytes(key.key_size // 8, "big")


def main():
    if len(sys.argv) != 4:
        sys.exit("usage: check-ta-key.py CORE_BIN EXPECTED_KEY DEFAULT_KEY")
    core_path, expected, default = sys.argv[1:]
    with open(core_path, "rb") as f:
        core = f.read()
    if modulus(default) in core:
        sys.exit(f"{core_path} trusts OP-TEE's published default TA key")
    if modulus(expected) not in core:
        sys.exit(f"{core_path} does not hold the TA public key {expected}")


if __name__ == "__main__":
    main()
