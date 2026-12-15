#!/usr/bin/env python3
"""Compare GL_CLAMP_TO_BORDER pixels on guest llvmpipe and Zink/Venus."""

import ctypes as c
import json
import os
import subprocess
import statistics
import sys
import time

CASES = {
    "transparent black": (0, 0, 0, 0),
    "opaque black": (0, 0, 0, 255),
    "opaque white": (255, 255, 255, 255),
    "custom": (32, 96, 224, 128),
}
TEXEL = (192, 64, 32, 255)
RGBA, U8, TEXTURE = 0x1908, 0x1401, 0x0DE1


def context():
    # Use a private RGBA8 pbuffer and desktop OpenGL's compatibility profile.
    egl = c.CDLL("libEGL.so.1")
    ptr, integer = c.c_void_p, c.c_int

    def call(name, result, types, *args):
        fn = getattr(egl, name)
        fn.restype = result
        fn.argtypes = types
        value = fn(*args)
        if not value:
            raise RuntimeError(f"{name} failed, EGL error {egl.eglGetError():#x}")
        return value

    def attrs(*pairs):
        return (integer * (len(pairs) + 1))(*pairs, 0x3038)  # EGL_NONE

    display = call("eglGetDisplay", ptr, [ptr], None)
    call("eglInitialize", integer, [ptr, ptr, ptr], display, None, None)
    call("eglBindAPI", integer, [integer], 0x30A2)  # EGL_OPENGL_API
    config, count = ptr(), integer()
    call("eglChooseConfig", integer, [ptr, ptr, ptr, integer, ptr], display,
         attrs(0x3033, 1, 0x3040, 8,  # PBUFFER_BIT, OPENGL_BIT
               0x3024, 8, 0x3023, 8, 0x3022, 8, 0x3021, 8),
         c.byref(config), 1, c.byref(count))
    if not count.value:
        raise RuntimeError("No OpenGL RGBA8 pbuffer config")
    surface = call("eglCreatePbufferSurface", ptr, [ptr, ptr, ptr],
                   display, config, attrs(0x3057, 512, 0x3056, 512))
    ctx = call("eglCreateContext", ptr, [ptr] * 4, display, config, None, None)
    call("eglMakeCurrent", integer, [ptr] * 4, display, surface, surface, ctx)


def program(gl, sampler, expression):
    vertex = """
        vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
        gl_Position = vec4(p * 2.0 - 1.0, 0, 1);
    """
    fragment = f"""
        uniform {sampler} tex;
        uniform float width;
        out vec4 result;
        void main() {{
            vec2 uv = vec2(3.0 * gl_FragCoord.x / width - 1.0, 0.5);
            result = {expression};
        }}
    """
    shaders = [(0x8B31, "void main() {" + vertex + "}"), (0x8B30, fragment)]
    pipeline = gl.glCreateProgram()
    for stage, source in shaders:
        shader = gl.glCreateShader(stage)
        gl.glShaderSource(shader, 1, c.byref(c.c_char_p(("#version 400\n" + source).encode())), None)
        gl.glCompileShader(shader)
        gl.glAttachShader(pipeline, shader)
    gl.glLinkProgram(pipeline)
    status = c.c_int()
    gl.glGetProgramiv(pipeline, 0x8B82, c.byref(status))
    if not status.value:
        log = c.create_string_buffer(4096)
        gl.glGetProgramInfoLog(pipeline, len(log), None, log)
        raise RuntimeError(log.value)
    return pipeline


def sample():
    context()
    gl = c.CDLL("libGL.so.1")
    gl.glGetString.restype = c.c_char_p
    renderer = gl.glGetString(0x1F01).decode()
    gl.glDisable(0x0BD0)  # DITHER
    pixels, timings = {}, {}

    def texture(name, internal, fmt, kind, value):
        gl.glBindTexture(TEXTURE, name)
        gl.glTexImage2D(TEXTURE, 0, internal, 1, 1, 0, fmt, kind, value)
        for param in (0x2801, 0x2800):  # MIN_FILTER, MAG_FILTER
            gl.glTexParameteri(TEXTURE, param, 0x2600)  # NEAREST
        for param in (0x2802, 0x2803):  # WRAP_S, WRAP_T
            gl.glTexParameteri(TEXTURE, param, 0x812D)  # CLAMP_TO_BORDER

    def draw(case, pipeline, color, integer=False, benchmark=False):
        if integer:
            gl.glTexParameterIuiv(TEXTURE, 0x1004, (c.c_uint * 4)(*color))
        else:
            border = (c.c_float * 4)(*(v / 255 for v in color))
            gl.glTexParameterfv(TEXTURE, 0x1004, border)
        gl.glUseProgram(pipeline)
        width = gl.glGetUniformLocation(pipeline, b"width")
        # Sample left border, center texel and right border.
        gl.glUniform1f(width, c.c_float(3))
        gl.glViewport(0, 0, 3, 1)
        gl.glDrawArrays(4, 0, 3)
        buf = (c.c_ubyte * 12)()
        gl.glReadPixels(0, 0, 3, 1, RGBA, U8, buf)
        pixels[case] = [bytes(buf[i:i+4]).hex() for i in (0, 4, 8)]
        if benchmark and "--time" in sys.argv and "zink" in renderer.lower():
            gl.glUniform1f(width, c.c_float(512))
            gl.glViewport(0, 0, 512, 512)
            # Keep each layer relevant on tile-based GPUs.
            gl.glClear(0x4000)
            gl.glEnable(0x0BE2)  # BLEND
            gl.glBlendFunc(0x0302, 0x0303)  # SRC_ALPHA, ONE_MINUS_SRC_ALPHA
            samples = []
            for _ in range(35):
                start = time.perf_counter_ns()
                for _ in range(32):
                    gl.glDrawArrays(4, 0, 3)
                gl.glFinish()
                samples.append((time.perf_counter_ns() - start) / 1e6)
            timings[case] = samples[5:]
            gl.glDisable(0x0BE2)
        error = gl.glGetError()
        if error:
            raise RuntimeError(f"{case}: GL error {error:#x}")

    basic = program(gl, "sampler2D", "texture(tex, uv)")
    texel = (c.c_ubyte * 4)(*TEXEL)
    custom = CASES["custom"]
    texture(1, 0x8058, RGBA, U8, texel)  # RGBA8
    for case, color in CASES.items():
        draw(case, basic, color, benchmark=case in ("transparent black", "custom"))
    gather = program(gl, "sampler2D", "textureGather(tex, vec2(2.0 * uv.x - 0.5, 0.5), 0)")
    draw("red gather", gather, custom)
    texture(2, 0x881A, RGBA, U8, texel)  # RGBA16F
    draw("float16", basic, custom)
    texture(3, 0x8D7C, 0x8D99, U8, texel)  # RGBA8UI, RGBA_INTEGER
    uint = program(gl, "usampler2D", "vec4(texture(tex, uv)) / 255.0")
    draw("uint8", uint, custom, integer=True)
    texture(4, 0x8CAC, 0x1902, 0x1406, c.byref(c.c_float(0.9)))  # DEPTH_COMPONENT32F
    gl.glTexParameteri(TEXTURE, 0x884C, 0x884E)  # COMPARE_REF_TO_TEXTURE
    gl.glTexParameteri(TEXTURE, 0x884D, 0x0203)  # LEQUAL
    for ref in (0.125, 0.5):
        shadow = program(gl, "sampler2DShadow", f"vec4(texture(tex, vec3(uv, {ref})))")
        draw(f"shadow {ref}", shadow, (64, 64, 64, 64))
        if ref == 0.5:
            draw("shadow opaque black", shadow, CASES["opaque black"])
    return renderer, pixels, timings


def run(driver, **options):
    env = dict(os.environ, EGL_PLATFORM="surfaceless", GALLIUM_DRIVER=driver, **options)
    renderer, pixels, timings = json.loads(subprocess.check_output(
        [sys.executable, __file__, "--sample", *sys.argv[1:]], env=env))
    print(renderer)
    if (driver not in renderer.lower() or
            (driver == "zink" and "venus" not in renderer.lower())):
        raise RuntimeError(f"unexpected renderer for {driver}: {renderer}")
    for case, times in timings.items():
        print(f"{case}: 32 draws in {statistics.median(times):.3f} ms median, "
              f"{sorted(times)[28]:.3f} ms p95")
    return pixels


def compare():
    software = run("llvmpipe", MESA_LOADER_DRIVER_OVERRIDE="swrast", LIBGL_ALWAYS_SOFTWARE="1")
    gpu = run("zink", MESA_LOADER_DRIVER_OVERRIDE="zink", LIBGL_ALWAYS_SOFTWARE="0")
    failures = 0
    for case, reference in software.items():
        if case in CASES:
            expected = [bytes(p).hex() for p in (CASES[case], TEXEL, CASES[case])]
            if reference != expected:
                raise RuntimeError(f"{case}: incorrect reference {reference} vs {expected}")
        match = gpu[case] == reference
        print(f"{case}: software {reference}, gpu {gpu[case]} {'PASS' if match else 'FAIL'}")
        failures += not match
    return int(bool(failures))


if __name__ == "__main__":
    if "--sample" in sys.argv:
        print(json.dumps(sample()))
    else:
        sys.exit(compare())
