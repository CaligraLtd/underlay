#!/bin/bash
# Test KosmicKrisp without a guest. Pass a private Mesa build directory
# to test a development build. See tests/mesa/README.md for fault injection.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
build=${1:-"$here/../../target/vendor/src/mesa/build"}
driver=$(cd "$build/src/kosmickrisp/vulkan" && pwd)
export VK_DRIVER_FILES="$driver/kosmickrisp_mesa_devenv_icd.aarch64.json"
test -f "$VK_DRIVER_FILES"
work=$(mktemp -d)
trap 'trash "$work"' EXIT
cd "$work"
cat >draw.vert <<'GLSL'
#version 450
void main() {
    vec2 p = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    gl_Position = vec4(p * 2.0 - 1.0, 0, 1);
}
GLSL
cat >draw.frag <<'GLSL'
#version 450
layout(location = 0) out vec4 color;
void main() { color = vec4(0, 1, 0, 1); }
GLSL
glslangValidator -V draw.vert -o vert.spv
glslangValidator -V draw.frag -o frag.spv
brew_prefix=$(brew --prefix)
clang++ -O2 -std=c++17 -I"$brew_prefix/include" -L"$brew_prefix/lib" "$here/draw.cpp" -lvulkan -o draw
if [[ ${2:-} == fail ]]; then
    MESA_KK_COMPILE_THREADS=4 ./draw fail
else
    for threads in 0 1 4; do
        MESA_KK_COMPILE_THREADS=$threads ./draw
    done
fi
