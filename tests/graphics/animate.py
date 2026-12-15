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
gtk.gtk_widget_set_size_request(area, 960, 540)
gtk.gtk_container_add(window, area)
ticks = []


@c.CFUNCTYPE(integer, ptr, ptr, ptr)
def draw(_, cr, data):
    cairo = ptr(cr)
    gtk.cairo_set_source_rgb(cairo, real(.1), real(.2), real(.3))
    gtk.cairo_paint(cairo)
    gtk.cairo_set_source_rgb(cairo, real(len(ticks) % 2), real(.8), real(.5))
    gtk.cairo_rectangle(cairo, real(0), real(0), real(64), real(64))
    gtk.cairo_fill(cairo)
    return 0


@c.CFUNCTYPE(integer, ptr, ptr, ptr)
def tick(_, clock, data):
    ticks.append((time.monotonic_ns(), gtk.gdk_frame_clock_get_frame_time(ptr(clock))))
    if len(ticks) >= 240:
        gtk.gtk_main_quit()
        return 0
    if sys.argv[1] == "full":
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
