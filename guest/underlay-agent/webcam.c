// Adapted from Robert Borg, seg6/underlay PR #5 (76d2ad8), GPL-3.0-only.
// SPDX-License-Identifier: GPL-3.0-only
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libkmod.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <linux/videodev2.h>
#include <linux/vm_sockets.h>

// Matches the wire format in Webcam.swift.
enum {
    STOP = 0, FRAME = 1, BUFFERS = 2,
    WIDTH = 1280, HEIGHT = 720, LUMA = WIDTH * HEIGHT,
    CHROMA = LUMA / 4, FRAME_BYTES = LUMA + 2 * CHROMA,
};
static const char greeting[] = "ULCAM1\n";
static const char camera_name[] = "Underlay Camera";

// The v4l2loopback 0.15 control interface. The matching module ships with
// linux-underlay. Client usage reports streaming state, even for read().
struct loopback_config {
    int32_t output_nr, unused;
    char card_label[32];
    uint32_t min_width, max_width, min_height, max_height;
    int32_t max_buffers, max_openers, debug, announce_all_caps;
};
#define LOOPBACK_ADD _IOW('~', 1, struct loopback_config)
#define LOOPBACK_USAGE (V4L2_EVENT_PRIVATE_START + 0x08e00001)

static bool load_loopback(void)
{
    struct kmod_ctx *ctx = kmod_new(NULL, NULL);
    if (ctx == NULL)
        return false;
    struct kmod_module *module;
    int result = kmod_module_new_from_name(ctx, "v4l2loopback", &module);
    if (result == 0) {
        result = kmod_module_probe_insert_module(module, 0, "devices=0", NULL, NULL, NULL);
        kmod_module_unref(module);
    }
    kmod_unref(ctx);
    if (result < 0)
        fprintf(stderr, "Loading v4l2loopback: %s\n", strerror(-result));
    return result == 0;
}

static int camera_number(void)
{
    // Reuse the device across sharing sessions.
    DIR *dir = opendir("/sys/class/video4linux");
    if (dir != NULL) {
        struct dirent *entry;
        while ((entry = readdir(dir)) != NULL) {
            int number;
            char extra;
            if (sscanf(entry->d_name, "video%d%c", &number, &extra) != 1 || number < 0)
                continue;
            char path[80], name[64];
            snprintf(path, sizeof(path), "/sys/class/video4linux/video%d/name", number);
            FILE *file = fopen(path, "r");
            if (file == NULL)
                continue;
            bool read_name = fgets(name, sizeof(name), file) != NULL;
            fclose(file);
            if (read_name) {
                name[strcspn(name, "\n")] = '\0';
                if (strcmp(name, camera_name) == 0) {
                    closedir(dir);
                    return number;
                }
            }
        }
        closedir(dir);
    }
    int ctl = open("/dev/v4l2loopback", O_RDWR | O_CLOEXEC);
    if (ctl < 0)
        return -1;
    struct loopback_config cfg = {
        .output_nr = -1, .unused = -1, .card_label = "Underlay Camera",
        .min_width = WIDTH, .max_width = WIDTH,
        .min_height = HEIGHT, .max_height = HEIGHT,
        .max_buffers = BUFFERS, .announce_all_caps = 0,
    };
    int number = ioctl(ctl, LOOPBACK_ADD, &cfg);
    close(ctl);
    return number;
}

static int open_camera(int number)
{
    char path[32];
    snprintf(path, sizeof(path), "/dev/video%d", number);
    int fd = open(path, O_RDWR | O_CLOEXEC | O_NONBLOCK);
    // devtmpfs normally makes the node synchronously. Allow udev to catch up.
    for (int attempt = 0; fd < 0 && errno == ENOENT && attempt < 20; ++attempt) {
        usleep(25000);
        fd = open(path, O_RDWR | O_CLOEXEC | O_NONBLOCK);
    }
    if (fd < 0)
        return -1;

    struct v4l2_capability cap = {0};
    struct v4l2_format format = {
        .type = V4L2_BUF_TYPE_VIDEO_OUTPUT,
        .fmt.pix = {
            .width = WIDTH, .height = HEIGHT, .pixelformat = V4L2_PIX_FMT_YUV420,
            .field = V4L2_FIELD_NONE, .colorspace = V4L2_COLORSPACE_JPEG,
        },
    };
    struct v4l2_streamparm rate = {
        .type = V4L2_BUF_TYPE_VIDEO_OUTPUT,
        .parm.output.timeperframe = {1, 30},
    };
    struct v4l2_event_subscription sub = {
        .type = LOOPBACK_USAGE, .flags = V4L2_EVENT_SUB_FL_SEND_INITIAL,
    };
    if (ioctl(fd, VIDIOC_QUERYCAP, &cap) < 0 ||
        strcmp((const char *)cap.driver, "v4l2 loopback") != 0 ||
        ioctl(fd, VIDIOC_S_FMT, &format) < 0 ||
        format.fmt.pix.pixelformat != V4L2_PIX_FMT_YUV420 ||
        format.fmt.pix.sizeimage != FRAME_BYTES || format.fmt.pix.bytesperline != WIDTH ||
        ioctl(fd, VIDIOC_S_PARM, &rate) < 0 ||
        ioctl(fd, VIDIOC_SUBSCRIBE_EVENT, &sub) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void camera_changed(int number)
{
    // The device is registered before v4l2loopback switches to capture mode.
    // Ask udev to probe the new capabilities when the writer opens or closes.
    char path[80];
    snprintf(path, sizeof(path), "/sys/class/video4linux/video%d/uevent", number);
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd >= 0) {
        (void)write(fd, "change\n", sizeof("change\n") - 1);
        close(fd);
    }
}

static bool read_all(int fd, void *dest, size_t remaining)
{
    uint8_t *next = dest;
    while (remaining > 0) {
        ssize_t size = recv(fd, next, remaining, 0);
        if (size < 0 && errno == EINTR)
            continue;
        if (size <= 0)
            return false;
        next += size;
        remaining -= (size_t)size;
    }
    return true;
}

static bool update_demand(int camera, bool *active)
{
    struct v4l2_event event;
    while (ioctl(camera, VIDIOC_DQEVENT, &event) == 0) {
        uint32_t readers;
        memcpy(&readers, event.u.data, sizeof(readers));
        *active = readers != 0;
    }
    // DQEVENT reports an empty queue as ENOENT on Linux. An empty queue
    // means the current demand is unchanged, including while idle.
    return errno == ENOENT || errno == EAGAIN;
}

static void clear_frames(uint8_t **frames)
{
    for (unsigned i = 0; i < BUFFERS; ++i)
        memset(frames[i], 0, FRAME_BYTES);
}

// Start the output stream without publishing a placeholder. v4l2loopback
// shares these buffers with capture clients, so wipe both between sessions.
static bool prepare_frames(int camera, uint8_t **frames)
{
    struct v4l2_requestbuffers req = {
        .count = BUFFERS, .type = V4L2_BUF_TYPE_VIDEO_OUTPUT, .memory = V4L2_MEMORY_MMAP,
    };
    if (ioctl(camera, VIDIOC_REQBUFS, &req) < 0 || req.count != BUFFERS)
        return false;
    for (unsigned i = 0; i < BUFFERS; ++i) {
        struct v4l2_buffer buf = {.type = req.type, .memory = req.memory, .index = i};
        if (ioctl(camera, VIDIOC_QUERYBUF, &buf) < 0 || buf.length < FRAME_BYTES)
            return false;
        frames[i] = mmap(NULL, FRAME_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, camera, buf.m.offset);
        if (frames[i] == MAP_FAILED)
            return false;
    }
    clear_frames(frames);
    return ioctl(camera, VIDIOC_STREAMON, &req.type) == 0;
}

static void stream(int link, int camera, int number, uint8_t *nv12, uint8_t **frames)
{
    bool active = false, requesting = false;
    camera_changed(number);
    // Let the Mac clear any connection error even if no app opens the camera.
    uint8_t stop = STOP;
    if (send(link, &stop, 1, MSG_NOSIGNAL) != 1)
        return;
    for (;;) {
        if (!update_demand(camera, &active))
            break;
        if (!active) {
            if (requesting) {
                clear_frames(frames);
                if (send(link, &stop, 1, MSG_NOSIGNAL) != 1)
                    break;
                requesting = false;
            }
            struct pollfd fds[] = {{camera, POLLPRI, 0}, {link, POLLIN, 0}};
            int ready = poll(fds, 2, -1);
            if (ready < 0 && errno == EINTR)
                continue;
            if (ready < 0 || fds[1].revents || !(fds[0].revents & POLLPRI))
                break;
            continue;
        }
        uint8_t request = FRAME;
        if (send(link, &request, 1, MSG_NOSIGNAL) != 1)
            break;
        // Keep watching for the last reader leaving during a cold start.
        // STOP cancels capture, but we still drain the one outstanding reply.
        struct pollfd wait[] = {{link, POLLIN, 0}, {camera, POLLPRI, 0}};
        if (poll(wait, 2, requesting ? 3000 : 12000) <= 0 ||
            !update_demand(camera, &active))
            break;
        if (!active) {
            clear_frames(frames);
            if (send(link, &stop, 1, MSG_NOSIGNAL) != 1 || !read_all(link, nv12, FRAME_BYTES))
                break;
            requesting = false;
            continue;
        }
        requesting = true;
        if (!read_all(link, nv12, FRAME_BYTES) || !update_demand(camera, &active))
            break;
        if (!active)
            continue;
        struct v4l2_buffer buf = {.type = V4L2_BUF_TYPE_VIDEO_OUTPUT, .memory = V4L2_MEMORY_MMAP};
        if (ioctl(camera, VIDIOC_DQBUF, &buf) < 0 || buf.index >= BUFFERS)
            break;
        uint8_t *frame = frames[buf.index];
        memcpy(frame, nv12, LUMA);
        for (size_t i = 0; i < CHROMA; ++i) {
            frame[LUMA + i] = nv12[LUMA + 2 * i];
            frame[LUMA + CHROMA + i] = nv12[LUMA + 2 * i + 1];
        }
        buf.bytesused = FRAME_BYTES;
        buf.timestamp = (struct timeval){0};
        if (ioctl(camera, VIDIOC_QBUF, &buf) < 0)
            break;
    }
    clear_frames(frames);
}

int main(void)
{
    // systemd hands us one connected stream. A local vsock client must
    // never cause the module to load or the camera to appear.
    int link = STDIN_FILENO;
    struct sockaddr_vm peer = {0};
    socklen_t len = sizeof(peer);
    if (getpeername(link, (struct sockaddr *)&peer, &len) < 0 || len != sizeof(peer) ||
        peer.svm_family != AF_VSOCK || peer.svm_cid != VMADDR_CID_HOST)
        return 0;

    const struct timeval timeout = {.tv_sec = 3};
    char hello[sizeof(greeting) - 1];
    if (setsockopt(link, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) < 0 ||
        setsockopt(link, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) < 0 ||
        !read_all(link, hello, sizeof(hello)) || memcmp(hello, greeting, sizeof(hello)) != 0)
        return 0;

    if (!load_loopback())
        return 1;
    uint8_t *nv12 = malloc(FRAME_BYTES);
    uint8_t *frames[BUFFERS];
    if (nv12 == NULL) {
        perror("webcam buffers");
        return 1;
    }
    int number = camera_number();
    int camera = number >= 0 ? open_camera(number) : -1;
    if (camera < 0 || !prepare_frames(camera, frames)) {
        fputs("Could not prepare the Underlay Camera loopback device\n", stderr);
        return 1;
    }
    stream(link, camera, number, nv12, frames);
    for (unsigned i = 0; i < BUFFERS; ++i)
        munmap(frames[i], FRAME_BYTES);
    close(camera);
    camera_changed(number);
    return 0;
}
