# EDGE_PROFILE = "prod" — production tier defaults.
#
# Required by edge-ai.conf when EDGE_PROFILE = "prod". Selected by the make
# target (make prod, make bundle IMAGE=prod) through the kas/base.yml env: key.

# No observability tooling in prod. Operators who want it set
# EDGE_ENABLE_OBSERVABILITY = "1" explicitly.
EDGE_ENABLE_OBSERVABILITY ?= "0"

# Production appliances run headless. Dev keeps the compositor for bring-up.
EDGE_ENABLE_DISPLAY:prod = "0"

# Kernel observability and crash-debug fragments are off in the prod tier.
EDGE_KERNEL_DEV_FRAGMENTS ?= "0"

# Immutable rootfs intent: no runtime package install.
# (Tier images that explicitly want dnf/rpm at runtime can re-add it.)
IMAGE_FEATURES:remove = "package-management"
