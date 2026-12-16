"""A GTK3 Wayland client with identical pixels under two damage strategies."""
import ctypes as c
import sys
import time

gtk = c.CDLL("libgtk-3.so.0")
ptr, integer, real = c.c_void_p, c.c_int, c.c_double
gtk.gtk_window_new.restype = ptr
gtk.gtk_drawing_area_new.restype = ptr
gtk.gdk_frame_clock_get_frame_time.restype = c.c_int64
gtk.gtk_init(None, None)
window = ptr(gtk.gtk_window_new(0))
area = ptr(gtk.gtk_drawing_area_new())
gtk.gtk_container_add(window, area)
ticks = []
motion = sys.argv[1] in ("motion", "patch")
limit = int(sys.argv[2]) if motion else 240
if motion:
    gtk.gtk_window_fullscreen(window)
else:
    gtk.gtk_widget_set_size_request(area, 960, 540)


@c.CFUNCTYPE(integer, ptr, ptr, ptr)
def draw(_, cr, data):
    cairo = ptr(cr)
    gtk.cairo_set_source_rgb(cairo, real(.1), real(.2), real(.3))
    gtk.cairo_paint(cairo)
    if motion:
        # Simulate a scrolling list. A grayscale marker distinguishes new
        # content from duplicate frames even if the VMM sequence advances.
        width = gtk.gtk_widget_get_allocated_width(area)
        height = gtk.gtk_widget_get_allocated_height(area)
        gtk.cairo_set_source_rgb(cairo, real(.7), real(.75), real(.8))
        for y in range(-(len(ticks) * 5 % 44), height, 44):
            gtk.cairo_rectangle(cairo, real(20), real(y), real(width - 40), real(24))
        gtk.cairo_fill(cairo)
        shade = real((len(ticks) % 16) / 15)
        gtk.cairo_set_source_rgb(cairo, shade, shade, shade)
        gtk.cairo_rectangle(cairo, real(width / 2 - 64), real(height / 2 - 64), real(128), real(128))
        gtk.cairo_fill(cairo)
        return 0
    gtk.cairo_set_source_rgb(cairo, real(len(ticks) % 2), real(.8), real(.5))
    gtk.cairo_rectangle(cairo, real(0), real(0), real(64), real(64))
    gtk.cairo_fill(cairo)
    return 0


@c.CFUNCTYPE(integer, ptr, ptr, ptr)
def tick(_, clock, data):
    ticks.append((time.monotonic_ns(), gtk.gdk_frame_clock_get_frame_time(ptr(clock))))
    if len(ticks) >= limit:
        gtk.gtk_main_quit()
        return 0
    if sys.argv[1] == "patch":
        width = gtk.gtk_widget_get_allocated_width(area)
        height = gtk.gtk_widget_get_allocated_height(area)
        gtk.gtk_widget_queue_draw_area(area, width // 2 - 64, height // 2 - 64, 128, 128)
    elif motion or sys.argv[1] == "full":
        gtk.gtk_widget_queue_draw(area)
    else:
        gtk.gtk_widget_queue_draw_area(area, 0, 0, 64, 64)
    return 1


gtk.g_signal_connect_data(area, b"draw", draw, None, None, 0)
gtk.gtk_widget_add_tick_callback(area, tick, None, None)
gtk.gtk_widget_show_all(window)
gtk.gtk_main()
for pair in ticks:
    print(*pair)
