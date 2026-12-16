#!/bin/bash
# Run the pinned fxgl/steamac meta-push test against a private ICD, offline.
# See README.md for source and expected pixels. No guest or geometry shaders.
set -euo pipefail
if (( $# < 1 || $# > 2 )); then
    echo "usage: $0 /path/to/steamac [mesa-build]" >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
build=${2:-"$here/../../target/vendor/src/mesa/build"}
driver=$(cd "$build/src/kosmickrisp/vulkan" && pwd)
export VK_DRIVER_FILES="$driver/kosmickrisp_mesa_devenv_icd.aarch64.json"
test -f "$VK_DRIVER_FILES"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
source_dir="$1/host/moltenvk/repro"
cp "$source_dir/geometry.c" "$source_dir/shaders/v.vert" "$source_dir/shaders/meta_push.frag" "$work/"
cd "$work"
shasum -a 256 -c <<'HASHES'
1cfeabfb7e537de4cb33b0672f765c15b38ff7fcdf8bfcd7c4a0249e5eb34fab  geometry.c
3df59f5ebae9e43555b1a6ef747244d4b590e2f9187abd6e9172dd107642db8e  meta_push.frag
f8d2548a27136e7fab5f6906e608a84ba302e0a6c1f93307e127ebe574d2358d  v.vert
HASHES
# The upstream harness enables geometryShader for its other workloads.
# Only this VS+FS case runs, so remove that device and layout requirement.
sed -e 's/geometryShader = VK_TRUE/geometryShader = VK_FALSE/' \
    -e 's/ | VK_SHADER_STAGE_GEOMETRY_BIT//g' geometry.c >meta.c
prefix=$(brew --prefix)
xcrun clang -std=c11 -O1 -I"$prefix/include" -L"$prefix/lib" meta.c -lvulkan -o meta
glslangValidator -V v.vert -o v.vert.spv
glslangValidator -V meta_push.frag -o meta_push.frag.spv
glslangValidator -V -DMULTISAMPLE meta_push.frag -o meta_push_ms.frag.spv
./meta "$work" meta-push
