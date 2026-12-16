#!/usr/bin/env python3
"""Check KosmicKrisp's private device and disk caches without a guest."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import subprocess as sp
import sys
import tempfile

here = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("build", type=Path, nargs="?", default=here / "../../target/vendor/src/mesa/build")
parser.add_argument("--stress", action="store_true", help="repeat concurrent cold startup and teardown")
args = parser.parse_args()
build = args.build.resolve()
driver = build.resolve() / "src/kosmickrisp/vulkan/kosmickrisp_mesa_devenv_icd.aarch64.json"
if not driver.is_file():
    sys.exit(f"Missing test ICD {driver}")
prefix = sp.check_output(["brew", "--prefix"], text=True).strip()


def run(args, **options):
    env = dict(os.environ, VK_DRIVER_FILES=str(driver), MESA_SHADER_CACHE_DIR=str(root),
               MESA_DISK_CACHE_SINGLE_FILE="false", MESA_DISK_CACHE_DATABASE="false",
               MESA_DISK_CACHE_MULTI_FILE="true", MESA_SHADER_CACHE_SHOW_STATS="true",
               MESA_KK_COMPILE_LOG="1", VK_ENABLE_PIPELINE_CACHE="true",
               MESA_SHADER_CACHE_DISABLE="false", MESA_KK_DEBUG="")
    env.update(options)
    p = sp.run(args, cwd=root, env=env, stdout=sp.PIPE, stderr=sp.STDOUT, text=True, timeout=90)
    if p.returncode:
        sys.exit(f"{args} returned {p.returncode}\n{p.stdout}")
    return p.stdout


def entries():
    return sorted((root / "mesa_shader_cache").glob("??/*"))


def compute(label, count, translations, **options):
    log = run(["./cache", str(count)], **options)
    times = re.findall(r"kk: translated 1 stages in (\d+) ns", log)
    if len(times) != translations:
        sys.exit(f"{label} expected {translations} translations\n{log}")
    elapsed = int(re.search(r"create_us=(\d+)", log)[1])
    print(f"{label}: {count} pipelines in {elapsed} µs, "
          f"{len(times)} translations in {sum(map(int, times)) // 1000} µs")


def graphics(expected):
    log = run(["bash", str(here / "run.sh"), str(build.resolve())])
    if (log.count("1024 pixels verified") != 3 or
            log.count("kk: translated 2 stages") != expected):
        sys.exit(f"Unexpected graphics cache result\n{log}")
    print(f"Graphics: 3 × 1024 pixels verified, {expected} translations")


with tempfile.TemporaryDirectory() as work:
    root = Path(work)
    (root / "cache.comp").write_text("""#version 450
layout(local_size_x=8) in;
layout(constant_id=0) const uint id = 0;
layout(set=0, binding=0) buffer Output { uint data[]; };
void main() {
    uint i = gl_GlobalInvocationID.x;
    uint x = data[i] + id;
    for (int j = 0; j < 12; j++) x = (x ^ (x >> 7)) * 0x9e3779b9u;
    data[i] = x;
}
""")
    run(["glslangValidator", "-V", "cache.comp", "-o", "cache.spv"])
    run(["clang++", "-O2", "-std=c++17", f"-I{prefix}/include", f"-L{prefix}/lib",
         str(here / "cache.cpp"), "-lvulkan", "-o", "cache"])
    compute("disk disabled", 4, 4, MESA_SHADER_CACHE_DISABLE="true")
    if entries():
        sys.exit("Disabled disk cache wrote entries")
    graphics(1)
    paths = entries()
    if len(paths) != 4:
        sys.exit(f"Expected two NIR and two MSL entries, got {len(paths)}")
    graphics(0)
    # Rotate intact files across keys. Mesa's outer CRC still matches.
    items = [path.read_bytes() for path in paths]
    for path, data in zip(paths, items[1:] + items[:1]):
        path.write_bytes(data)
    graphics(1)
    graphics(0)
    for path in paths:
        path.write_bytes(path.read_bytes()[:8])
    graphics(1)
    graphics(0)
    compute("cold", 24, 24)
    compute("warm", 24, 0)
    compute("robustness changed", 24, 24, MESA_KK_DEBUG="force_robustness")
    compute("original settings", 24, 0)
    if args.stress:
        def trial(i):
            folder = root / f"group-{i // 4}"
            folder.mkdir(exist_ok=True)
            run(["./cache", "24"], MESA_SHADER_CACHE_DIR=str(folder))

        with ThreadPoolExecutor(max_workers=4) as pool:
            list(pool.map(trial, range(100)))
        print("100 concurrent startup and teardown trials completed")
