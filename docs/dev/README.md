# Development and operation guides

Board-specific pages sit next to the overview of their topic.

| Task | Guide |
|---|---|
| **Build and contribute** | |
| Boards, tiers, flags and kas composition | [Build system](workflow/build-system.md) |
| Host checks and hosted CI | [CI](workflow/ci.md) |
| Yocto layer checks | [Layer compatibility](workflow/layer-compatibility.md) |
| Detached builds and evidence for agent work | [Agent-run builds](workflow/agent-builds.md), [evidence and handoff](workflow/agent-workflow.md) |
| **Install and access a board** | |
| Choose a flashing method | [Flashing media](bench/flashing-media.md) |
| Use the serial console | [Serial console](bench/serial-console.md) |
| Install to eMMC | [Overview](emmc/README.md), [RZ/V2L](emmc/rzv2l.md), [VENTUNO Q](emmc/ventuno-q.md) |
| Boot from the network | [Overview](netboot/README.md), [RZ/V2L](netboot/rzv2l.md) |
| **Update and recover** | |
| Install an A/B update | [OTA updates](ota/README.md) |
| Test rollback | [Failure-injection plan](ota/rollback-test-plan.md) |
| Update or restore the boot chain | [Overview](bootchain/README.md), [RZ/V2L](bootchain/rzv2l.md), [Raspberry Pi 5](bootchain/raspberrypi5.md) |
| **Run and debug** | |
| Containers and Quadlet services | [Podman](containers/README.md) |
| Kernel debugging on RZ/V2L | [JTAG and kgdb](jtag/README.md) |
| DX-M1 profiling | [Profiling](../dxm1/profiling.md) |
