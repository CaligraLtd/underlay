"""Use the same shader with Wayland EGL swaps instead of GtkGLArea ticks.

compare.py prepends opengl.py. GTK handles fullscreen window setup only.
The disposable client owns the surface until it exits after the sweep.
"""
import ctypes as c
import sys
import time

gtk = c.CDLL("libgtk-3.so.0")
egl = c.CDLL("libEGL.so.1")
wl = c.CDLL("libwayland-egl.so.1")
P, I = c.c_void_p, c.c_int
for func in (gtk.gtk_window_new, gtk.gtk_widget_get_window, gtk.gdk_display_get_default,
             gtk.gdk_wayland_display_get_wl_display, gtk.gdk_wayland_window_get_wl_surface,
             wl.wl_egl_window_create, egl.eglGetDisplay, egl.eglCreateContext, egl.eglCreateWindowSurface):
    func.restype = P


def checked(value, step):
    if not value:
        raise RuntimeError(f"{step} failed, EGL error {egl.eglGetError():#x}")
    return value


def attrs(*values):
    return (I * (len(values) + 1))(*values, 0x3038)  # EGL_NONE


@c.CFUNCTYPE(I, P)
def ready(_):
    gtk.gtk_main_quit()
    return 0


# opengl.py has loaded libGL, but neither a display nor a Vulkan device
# has been opened. Scope the change to this test process.
stress = sys.argv[1].startswith('swap-')
if stress:
    import os
    if sys.argv[1] == 'swap-sync':
        os.environ['VN_PERF'] = 'no_async_present'
    else:
        os.environ.pop('VN_PERF', None)

gtk.gtk_init(None, None)
window = P(gtk.gtk_window_new(0))
gtk.gtk_window_set_decorated(window, 0)
gtk.gtk_window_fullscreen(window)
gtk.gtk_widget_show_all(window)
gtk.g_timeout_add(450, ready, None)
gtk.gtk_main()
width = gtk.gtk_widget_get_allocated_width(window)
height = gtk.gtk_widget_get_allocated_height(window)
scale = gtk.gtk_widget_get_scale_factor(window)
display = P(gtk.gdk_wayland_display_get_wl_display(P(gtk.gdk_display_get_default())))
surface = P(gtk.gdk_wayland_window_get_wl_surface(P(gtk.gtk_widget_get_window(window))))
d = P(checked(egl.eglGetDisplay(display), 'display'))
checked(egl.eglInitialize(d, None, None), 'initialize')
checked(egl.eglBindAPI(0x30a2), 'OpenGL')
config, count = P(), I()
# EGL_WINDOW_BIT, EGL_OPENGL_BIT and eight bits per color component.
options = attrs(0x3033, 4, 0x3040, 8, 0x3024, 8, 0x3023, 8, 0x3022, 8)
checked(egl.eglChooseConfig(d, options, c.byref(config), 1, c.byref(count)) and count.value, 'config')
core = attrs(0x3098, 3, 0x30fb, 2, 0x30fd, 1)  # OpenGL 3.2 core profile
ctx = P(checked(egl.eglCreateContext(d, config, None, core), 'context'))
native = P(checked(wl.wl_egl_window_create(surface, width * scale, height * scale), 'window'))
out = P(checked(egl.eglCreateWindowSurface(d, config, native, None), 'window surface'))
checked(egl.eglMakeCurrent(d, out, out, ctx), 'current')
checked(egl.eglSwapInterval(d, 1), 'vsync')
gl.glViewport(0, 0, width * scale, height * scale)
renderer = ScrollGL()
ticks = []
for i in range(int(sys.argv[2])):
    # EGL's swap queue does not dispatch the toolkit's Wayland events.
    # Handle shell pings even during a long uninterrupted animation.
    for _ in range(8):
        if not gtk.g_main_context_iteration(None, 0):
            break
    ticks.append(time.monotonic_ns())
    w = width
    if stress:
        # Exercise interval changes alone and in combination with a resize.
        # The marker stays near the center at both sizes.
        if i % 7 == 0:
            checked(egl.eglSwapInterval(d, (i // 7) % 2), 'change swap interval')
        w -= (i // 11 % 2) * 12
        if i % 11 == 0:
            wl.wl_egl_window_resize(native, w * scale, height * scale, 0, 0)
            gl.glViewport(0, 0, w * scale, height * scale)
    renderer.render(w, height, scale, i)
    checked(egl.eglSwapBuffers(d, out), 'swap')
    if stress and i % 11 == 0:
        actual = I()
        checked(egl.eglQuerySurface(d, out, 0x3057, c.byref(actual)), 'query width')
        if actual.value != w * scale:
            raise RuntimeError(f'Expected width {w * scale}, got {actual.value}')
egl.eglMakeCurrent(d, None, None, None)
egl.eglDestroySurface(d, out)
egl.eglDestroyContext(d, ctx)
wl.wl_egl_window_destroy(native)
for t in ticks:
    print(t)
