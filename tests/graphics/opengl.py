"""GL implementation of the GTK scrolling list. Prepended to animate.py."""
import ctypes as c

gl = c.CDLL("libGL.so.1")
gl.glGetString.restype = c.c_char_p
gl.glGetUniformLocation.restype = c.c_int
vertex = b"""#version 150
void main() {
    vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
    gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
}
"""
fragment = b"""#version 150
uniform vec2 size;
uniform float scale;
uniform float offset;
uniform float shade;
out vec4 color;
void main() {
    vec2 p = gl_FragCoord.xy / scale;
    p.y = size.y - p.y;
    bool stripe = p.x >= 20.0 && p.x < size.x - 20.0 && mod(p.y + offset, 44.0) < 24.0;
    vec3 rgb = stripe ? vec3(0.7, 0.75, 0.8) : vec3(0.1, 0.2, 0.3);
    if (all(lessThan(abs(p - size * 0.5), vec2(64.0)))) rgb = vec3(shade);
    color = vec4(rgb, 1.0);
}
"""


def program():
    result = gl.glCreateProgram()
    for kind, source in ((0x8B31, vertex), (0x8B30, fragment)):
        shader = gl.glCreateShader(kind)
        gl.glShaderSource(shader, 1, c.byref(c.c_char_p(source)), None)
        gl.glCompileShader(shader)
        gl.glAttachShader(result, shader)
        gl.glDeleteShader(shader)
    gl.glLinkProgram(result)
    linked = c.c_int()
    gl.glGetProgramiv(result, 0x8B82, c.byref(linked))
    if not linked.value:
        message = c.create_string_buffer(1024)
        gl.glGetProgramInfoLog(result, len(message), None, message)
        raise RuntimeError(message.value)
    return result


class ScrollGL:
    def __init__(self):
        print('GL_RENDERER', gl.glGetString(0x1F01).decode(), flush=True)
        self.program = program()
        self.vao = c.c_uint()
        gl.glGenVertexArrays(1, c.byref(self.vao))
        self.uniforms = [gl.glGetUniformLocation(self.program, key)
                         for key in (b'size', b'scale', b'offset', b'shade')]

    def render(self, width, height, scale, frame):
        gl.glUseProgram(self.program)
        gl.glBindVertexArray(self.vao)
        size, factor, offset, shade = self.uniforms
        gl.glUniform2f(size, c.c_float(width), c.c_float(height))
        gl.glUniform1f(factor, c.c_float(scale))
        gl.glUniform1f(offset, c.c_float(frame * 5 % 44))
        gl.glUniform1f(shade, c.c_float((frame % 16) / 15))
        gl.glDrawArrays(4, 0, 3)
        gl.glBindVertexArray(0)
        gl.glUseProgram(0)
        error = gl.glGetError()
        if error:
            raise RuntimeError(f'GL error {error:#x}')
