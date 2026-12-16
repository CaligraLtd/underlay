"""Fullscreen guest test pattern. Each input changes one 64×64 square."""
import ctypes as c
import time
import sys

gtk = c.CDLL("libgtk-3.so.0")
ptr, integer, real = c.c_void_p, c.c_int, c.c_double
gtk.gtk_window_new.restype = ptr
gtk.gtk_drawing_area_new.restype = ptr
gtk.gtk_init(None, None)
window = ptr(gtk.gtk_window_new(0))
area = ptr(gtk.gtk_drawing_area_new())
gtk.gtk_container_add(window, area)
blue = True
last = 0
queued = None
intervals = []


def center():
    return (gtk.gtk_widget_get_allocated_width(area) // 2 - 32,
            gtk.gtk_widget_get_allocated_height(area) // 2 - 32)


@c.CFUNCTYPE(integer, ptr, ptr, ptr)
def draw(_, cr, data):
    global queued
    if queued is not None:
        intervals.append(time.monotonic_ns() - queued)
        queued = None
    cr = ptr(cr)
    gtk.cairo_set_source_rgb(cr, real(.2), real(.2), real(.2))
    gtk.cairo_paint(cr)
    x, y = center()
    gtk.cairo_rectangle(cr, real(x), real(y), real(64), real(64))
    gtk.cairo_set_source_rgb(cr, real(0), real(not blue), real(blue))
    gtk.cairo_fill(cr)
    if len(intervals) == 252:
        with open(sys.argv[1], 'w') as f:
            print(*intervals, file=f)
    return 0


@c.CFUNCTYPE(integer, ptr, ptr, ptr)
def change(_, event, data):
    global blue, last, queued
    # Some backends deliver both smooth and discrete scroll notifications.
    now = time.monotonic()
    if now - last < .02:
        return 1
    last = now
    queued = time.monotonic_ns()
    blue = not blue
    gtk.gtk_widget_queue_draw_area(area, *center(), 64, 64)
    return 1


gtk.g_signal_connect_data(area, b'draw', draw, None, None, 0)
gtk.gtk_widget_add_events(window, (1 << 8) | (1 << 10) | (1 << 21))
for signal in [b'key-press-event', b'button-press-event', b'scroll-event']:
    gtk.g_signal_connect_data(window, signal, change, None, None, 0)
gtk.gtk_window_fullscreen(window)
gtk.gtk_widget_show_all(window)
gtk.gtk_main()
