#!/bin/bash
# Tests that need no GPU. They compile the real driver (and plugin) code against stubs.
#   tests/run.sh                              driver tests and the nvhw unit tests
#   NULLMOTH_SOURCE=/dir tests/run.sh         also the plugin tests; /dir/plugin is the patched plugin source,
#                                             i.e. the output of tools/repro/build-nullmoth-3.2.sh
#   VULKAN_HEADERS=/dir/include               also the one plugin test that needs the Vulkan headers
#   NVHW_VBIOS=/path/to/vbios.rom             also the nvhw tests that parse the real VBIOS
# Needs macOS with the Command Line Tools and a nightly rustc (RUSTUP_TOOLCHAIN).
set -uo pipefail
R=$(cd "$(dirname "$0")/.." && pwd); T=$(mktemp -d); fail=0
run() { local n=$1; shift; if "$@" >"$T/$n.log" 2>&1; then echo "ok    $n"; else echo "FAIL  $n  ($T/$n.log)"; fail=1; fi; }
(cd "$R/rust" && CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$T/target} cargo test -q -p nvhw) && echo "ok    nvhw" || fail=1
for t in "$R"/tests/driver/test_*.py; do
  n=$(basename "$t" .py)
  if [ "$n" = test_pascal_unbind ]; then run "$n" python3 "$t" "$R/userland/mesa/pascal"; else run "$n" python3 "$t" "$R" "$T/$n"; fi
done
run test_installer_cache_rotation python3 "$R/tests/plugin/test_installer_cache_rotation.py"
run test_mtlsuite_child_exit python3 "$R/tests/plugin/test_mtlsuite_child_exit.py" "$T/child_exit"
if [ -n "${NULLMOTH_SOURCE:-}" ]; then
  for n in object_indirect_status texture_buffer_bounds texture_buffer_resource_options tiled_texture_copy_bounds; do
    run "test_$n" python3 "$R/tests/plugin/test_$n.py" "$NULLMOTH_SOURCE" "$T/$n"
  done
  [ -z "${VULKAN_HEADERS:-}" ] || run test_object_indirect_host_barrier python3 "$R/tests/plugin/test_object_indirect_host_barrier.py" "$NULLMOTH_SOURCE" "$T/host_barrier" "$VULKAN_HEADERS"
fi
[ $fail = 0 ] && rm -rf "$T"
exit $fail
