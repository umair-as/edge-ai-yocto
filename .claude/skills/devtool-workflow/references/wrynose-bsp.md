# Wrynose and BSP source work

Read the patch headers, sstate and meta-arm U-Boot sections in
`.claude/rules/yocto-patterns.md` before exporting BSP patches.

## Conditional sources and local files

- Inspect `SRC_URI` history with `bitbake-getvar -r <pn> SRC_URI` (omit
  `--value` for history), the selected recipe and its appends. For work
  limited to the selected board, consider `devtool modify --no-overrides`
  and preserve the intended override scope in the permanent metadata.
  This flag skips alternate branch extraction while retaining the selected
  composition. For an existing override-branch workspace, inspect the main
  branch and each affected branch. Return to the main development branch
  for ordinary multi-branch export. Use `finish
  --no-overrides` only when intentionally exporting the checked-out scope.
- Wrynose dropped the old `oe-local-files` workflow. Its export routine skips
  the local-file pass on override branches. That pass can copy modified
  tracked files directly into recipe space if a dirty finish is forced.
  Edit layer-owned Kconfig fragments directly and review any generated
  config fragment or other non-patch file in the export.
- Compare devtool's recorded initial revision and patch ancestry with the
  commits you intend to export. Review each new or refreshed patch against
  the intended source diff, including ordering and paths selected by the
  board's `SRC_URI`. Keep existing protected patch headers per repo rules.
  When export risks rewriting an unrelated stack, use the repo's scoped
  patch workflow and verify that the applied stack reproduces the intended
  source change. See the [Wrynose devtool reference](https://docs.yoctoproject.org/6.0/ref-manual/devtool-reference.html).
- In this pin, an add/upgrade recipe can use a partial path within a layer.
  Supply a path resolved from the kas build shell. Vendor append export
  reads `conf/layer.conf` at the destination and matches its `BBFILES`.
  A dynamic-layer subdirectory is unsuitable as that argument, and the
  generated append can land outside the intended collection or be too broad.

## Kernels and bootloaders

- Resolve the actual board provider and dynamic-layer append. Kernel
  workspaces can use a provider branch and can move the existing
  work-shared source tree during extraction. Check the source Git root
  again after reset. A missing work-shared source will be repopulated by
  normal tasks as needed.
- A kernel workspace holds a `.config`, so an `O=` build in it fails; do not
  `mrproper` it. Compile-check a committed backport from a disposable copy
  (`git archive HEAD` leaves out uncommitted edits):
  `git archive HEAD` into `<tmp>/src`, the workspace `.config` into
  `<tmp>/obj`, then `make -C <tmp>/src O=<tmp>/obj ARCH=arm64
  CROSS_COMPILE=<recipe-sysroot-native prefix> W=1 olddefconfig prepare
  <file>.o`.
- For RZ/V2L U-Boot, check the meta-arm `class-devupstream` trap in the
  Yocto rules if an unexpected provider fails to patch. Regenerate a
  vendor defconfig source patch against the actual Renesas tree. Load the
  board defconfig, resolve the intended inputs with the provider's Kconfig
  tools and use `savedefconfig` if that is the patch's format. Review the
  resolved delta and record how to regenerate it. Kconfig fragment-only
  changes belong in the layer.
- For existing CVE patch stacks and other exceptional export paths, follow
  the repo's patch and attribution rules. Preserve the upstream revision,
  justify adaptation, and compare the upstream and adapted patch. Apply
  the recipe's patch order to the same pre-patch base using a disposable
  copy or Git index, then compare the resulting tree with the workspace
  revision. Plain finish can replace deliberate patch names, paths and metadata.
