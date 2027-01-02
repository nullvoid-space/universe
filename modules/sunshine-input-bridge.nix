{pkgs, ...}: let
  virtualKeyboardXml = pkgs.writeText "virtual-keyboard-unstable-v1.xml" ''
    <?xml version="1.0" encoding="UTF-8"?>
    <protocol name="virtual_keyboard_unstable_v1">
      <copyright>
        Copyright © 2008-2011 Kristian Høgsberg
        Copyright © 2010-2013 Intel Corporation
        Copyright © 2012-2013 Collabora, Ltd.
        Copyright © 2018 Purism SPC
      </copyright>

      <interface name="zwp_virtual_keyboard_v1" version="1">
        <enum name="error">
          <entry name="no_keymap" value="0" summary="No keymap was set"/>
        </enum>

        <request name="keymap">
          <arg name="format" type="uint" summary="keymap format"/>
          <arg name="fd" type="fd" summary="keymap file descriptor"/>
          <arg name="size" type="uint" summary="keymap size, in bytes"/>
        </request>

        <request name="key">
          <arg name="time" type="uint" summary="timestamp with millisecond granularity"/>
          <arg name="key" type="uint" summary="key that produced the event"/>
          <arg name="state" type="uint" summary="physical state of the key"/>
        </request>

        <request name="modifiers">
          <arg name="mods_depressed" type="uint" summary="depressed modifiers"/>
          <arg name="mods_latched" type="uint" summary="latched modifiers"/>
          <arg name="mods_locked" type="uint" summary="locked modifiers"/>
          <arg name="group" type="uint" summary="keyboard layout"/>
        </request>

        <request name="destroy" type="destructor" since="1"/>
      </interface>

      <interface name="zwp_virtual_keyboard_manager_v1" version="1">
        <enum name="error">
          <entry name="unauthorized" value="0" summary="client not authorized to use the interface"/>
        </enum>

        <request name="create_virtual_keyboard">
          <arg name="seat" type="object" interface="wl_seat"/>
          <arg name="id" type="new_id" interface="zwp_virtual_keyboard_v1"/>
        </request>
      </interface>
    </protocol>
  '';

  bridgeSrc = pkgs.writeText "sunshine-input-bridge.c" ''
    #define _GNU_SOURCE
    #include <dirent.h>
    #include <errno.h>
    #include <fcntl.h>
    #include <libevdev/libevdev.h>
    #include <linux/input.h>
    #include <poll.h>
    #include <signal.h>
    #include <stdbool.h>
    #include <stdint.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/inotify.h>
    #include <sys/ioctl.h>
    #include <sys/mman.h>
    #include <time.h>
    #include <unistd.h>
    #include <wayland-client.h>
    #include <xkbcommon/xkbcommon.h>

    #include "virtual-keyboard-unstable-v1-client-protocol.h"
    #include "wlr-virtual-pointer-unstable-v1-client-protocol.h"

    #define MAX_DEVICES 16

    enum dev_kind {
        DEV_NONE = 0,
        DEV_KEYBOARD,
        DEV_MOUSE_REL,
        DEV_MOUSE_ABS,
    };

    struct input_dev {
        int fd;
        struct libevdev *evdev;
        enum dev_kind kind;
        char path[512];
        int abs_x_min, abs_x_max;
        int abs_y_min, abs_y_max;
        int cur_abs_x, cur_abs_y;
        bool abs_dirty;
        bool ptr_dirty;
    };

    static volatile sig_atomic_t running = 1;

    static void on_signal(int sig) {
        (void)sig;
        running = 0;
    }

    static uint32_t now_ms(void) {
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        return (uint32_t)((uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL);
    }

    struct app_state {
        struct wl_display *display;
        struct wl_registry *registry;
        struct wl_seat *seat;
        struct zwlr_virtual_pointer_manager_v1 *vp_mgr;
        struct zwp_virtual_keyboard_manager_v1 *vk_mgr;
        struct zwlr_virtual_pointer_v1 *vp;
        struct zwp_virtual_keyboard_v1 *vk;

        struct xkb_context *xkb_ctx;
        struct xkb_keymap *xkb_keymap;
        struct xkb_state *xkb_state;

        struct input_dev devs[MAX_DEVICES];
        int num_devs;
    };

    static void registry_global(
        void *data,
        struct wl_registry *registry,
        uint32_t name,
        const char *interface,
        uint32_t version
    ) {
        struct app_state *st = data;
        if (strcmp(interface, wl_seat_interface.name) == 0 && st->seat == NULL) {
            st->seat = wl_registry_bind(registry, name, &wl_seat_interface, 1);
        } else if (strcmp(interface, zwlr_virtual_pointer_manager_v1_interface.name) == 0 && st->vp_mgr == NULL) {
            uint32_t v = version < 2 ? version : 2;
            st->vp_mgr = wl_registry_bind(registry, name, &zwlr_virtual_pointer_manager_v1_interface, v);
        } else if (strcmp(interface, zwp_virtual_keyboard_manager_v1_interface.name) == 0 && st->vk_mgr == NULL) {
            st->vk_mgr = wl_registry_bind(registry, name, &zwp_virtual_keyboard_manager_v1_interface, 1);
        }
    }

    static void registry_global_remove(void *data, struct wl_registry *registry, uint32_t name) {
        (void)data;
        (void)registry;
        (void)name;
    }

    static const struct wl_registry_listener registry_listener = {
        .global = registry_global,
        .global_remove = registry_global_remove,
    };

    static enum dev_kind classify_device(const char *name) {
        if (name == NULL) return DEV_NONE;
        if (strcmp(name, "libvirtualhid Keyboard") == 0) return DEV_KEYBOARD;
        if (strcmp(name, "libvirtualhid Mouse") == 0) return DEV_MOUSE_REL;
        if (strcmp(name, "libvirtualhid Mouse (Absolute)") == 0) return DEV_MOUSE_ABS;
        return DEV_NONE;
    }

    static bool is_path_open(const struct app_state *st, const char *path) {
        for (int i = 0; i < st->num_devs; i++) {
            if (strcmp(st->devs[i].path, path) == 0) return true;
        }
        return false;
    }

    static void try_open_device(struct app_state *st, const char *path) {
        if (st->num_devs >= MAX_DEVICES || is_path_open(st, path)) return;

        int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) return;

        struct libevdev *evdev = NULL;
        if (libevdev_new_from_fd(fd, &evdev) < 0) {
            close(fd);
            return;
        }

        const char *name = libevdev_get_name(evdev);
        enum dev_kind kind = classify_device(name);
        if (kind == DEV_NONE) {
            libevdev_free(evdev);
            close(fd);
            return;
        }

        if (ioctl(fd, EVIOCGRAB, (void *)1) < 0) {
            fprintf(stderr, "sunshine-input-bridge: EVIOCGRAB failed on %s (%s): %s\n", path, name, strerror(errno));
        }

        struct input_dev *d = &st->devs[st->num_devs++];
        memset(d, 0, sizeof(*d));
        d->fd = fd;
        d->evdev = evdev;
        d->kind = kind;
        snprintf(d->path, sizeof(d->path), "%s", path);

        if (kind == DEV_MOUSE_ABS) {
            d->abs_x_min = libevdev_get_abs_minimum(evdev, ABS_X);
            d->abs_x_max = libevdev_get_abs_maximum(evdev, ABS_X);
            d->abs_y_min = libevdev_get_abs_minimum(evdev, ABS_Y);
            d->abs_y_max = libevdev_get_abs_maximum(evdev, ABS_Y);
            if (d->abs_x_max <= d->abs_x_min) d->abs_x_max = d->abs_x_min + 1;
            if (d->abs_y_max <= d->abs_y_min) d->abs_y_max = d->abs_y_min + 1;
            d->cur_abs_x = libevdev_get_event_value(evdev, EV_ABS, ABS_X);
            d->cur_abs_y = libevdev_get_event_value(evdev, EV_ABS, ABS_Y);
        }

        fprintf(stderr, "sunshine-input-bridge: attached %s (%s)\n", path, name);
    }

    static void close_device(struct app_state *st, int idx) {
        struct input_dev *d = &st->devs[idx];
        fprintf(stderr, "sunshine-input-bridge: detached %s\n", d->path);
        ioctl(d->fd, EVIOCGRAB, (void *)0);
        libevdev_free(d->evdev);
        close(d->fd);
        st->num_devs--;
        if (idx < st->num_devs) {
            st->devs[idx] = st->devs[st->num_devs];
        }
    }

    static void scan_input_dir(struct app_state *st) {
        DIR *dir = opendir("/dev/input");
        if (!dir) return;
        struct dirent *ent;
        while ((ent = readdir(dir)) != NULL) {
            if (strncmp(ent->d_name, "event", 5) != 0) continue;
            char path[512];
            snprintf(path, sizeof(path), "/dev/input/%s", ent->d_name);
            try_open_device(st, path);
        }
        closedir(dir);
    }

    static void handle_event(struct app_state *st, struct input_dev *d, const struct input_event *ev) {
        uint32_t t = now_ms();

        if (d->kind == DEV_KEYBOARD) {
            if (ev->type == EV_KEY && (ev->value == 0 || ev->value == 1)) {
                uint32_t state = ev->value ? WL_KEYBOARD_KEY_STATE_PRESSED : WL_KEYBOARD_KEY_STATE_RELEASED;
                zwp_virtual_keyboard_v1_key(st->vk, t, ev->code, state);

                enum xkb_state_component changed = xkb_state_update_key(
                    st->xkb_state,
                    (xkb_keycode_t)ev->code + 8,
                    ev->value ? XKB_KEY_DOWN : XKB_KEY_UP
                );
                if (changed & (XKB_STATE_MODS_DEPRESSED | XKB_STATE_MODS_LATCHED | XKB_STATE_MODS_LOCKED | XKB_STATE_LAYOUT_EFFECTIVE)) {
                    uint32_t depressed = xkb_state_serialize_mods(st->xkb_state, XKB_STATE_MODS_DEPRESSED);
                    uint32_t latched = xkb_state_serialize_mods(st->xkb_state, XKB_STATE_MODS_LATCHED);
                    uint32_t locked = xkb_state_serialize_mods(st->xkb_state, XKB_STATE_MODS_LOCKED);
                    uint32_t group = xkb_state_serialize_layout(st->xkb_state, XKB_STATE_LAYOUT_EFFECTIVE);
                    zwp_virtual_keyboard_v1_modifiers(st->vk, depressed, latched, locked, group);
                }
            }
            return;
        }

        if (ev->type == EV_REL) {
            switch (ev->code) {
                case REL_X:
                    zwlr_virtual_pointer_v1_motion(st->vp, t, wl_fixed_from_int(ev->value), 0);
                    d->ptr_dirty = true;
                    break;
                case REL_Y:
                    zwlr_virtual_pointer_v1_motion(st->vp, t, 0, wl_fixed_from_int(ev->value));
                    d->ptr_dirty = true;
                    break;
                case REL_WHEEL:
                    zwlr_virtual_pointer_v1_axis_source(st->vp, WL_POINTER_AXIS_SOURCE_WHEEL);
                    zwlr_virtual_pointer_v1_axis_discrete(
                        st->vp, t, WL_POINTER_AXIS_VERTICAL_SCROLL,
                        wl_fixed_from_double(-ev->value * 15.0), -ev->value
                    );
                    d->ptr_dirty = true;
                    break;
                case REL_HWHEEL:
                    zwlr_virtual_pointer_v1_axis_source(st->vp, WL_POINTER_AXIS_SOURCE_WHEEL);
                    zwlr_virtual_pointer_v1_axis_discrete(
                        st->vp, t, WL_POINTER_AXIS_HORIZONTAL_SCROLL,
                        wl_fixed_from_double(ev->value * 15.0), ev->value
                    );
                    d->ptr_dirty = true;
                    break;
                default:
                    break;
            }
        } else if (ev->type == EV_ABS && d->kind == DEV_MOUSE_ABS) {
            if (ev->code == ABS_X) {
                d->cur_abs_x = ev->value;
                d->abs_dirty = true;
            } else if (ev->code == ABS_Y) {
                d->cur_abs_y = ev->value;
                d->abs_dirty = true;
            }
        } else if (ev->type == EV_KEY && (ev->value == 0 || ev->value == 1)) {
            zwlr_virtual_pointer_v1_button(
                st->vp, t, ev->code,
                ev->value ? WL_POINTER_BUTTON_STATE_PRESSED : WL_POINTER_BUTTON_STATE_RELEASED
            );
            d->ptr_dirty = true;
        } else if (ev->type == EV_SYN && ev->code == SYN_REPORT) {
            if (d->abs_dirty) {
                int x = d->cur_abs_x - d->abs_x_min;
                int y = d->cur_abs_y - d->abs_y_min;
                uint32_t x_ext = (uint32_t)(d->abs_x_max - d->abs_x_min);
                uint32_t y_ext = (uint32_t)(d->abs_y_max - d->abs_y_min);
                if (x < 0) x = 0;
                if (y < 0) y = 0;
                zwlr_virtual_pointer_v1_motion_absolute(st->vp, t, (uint32_t)x, (uint32_t)y, x_ext, y_ext);
                d->abs_dirty = false;
                d->ptr_dirty = true;
            }
            if (d->ptr_dirty) {
                zwlr_virtual_pointer_v1_frame(st->vp);
                d->ptr_dirty = false;
            }
        }
    }

    static bool init_keymap(struct app_state *st) {
        st->xkb_ctx = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
        if (!st->xkb_ctx) return false;

        st->xkb_keymap = xkb_keymap_new_from_names(st->xkb_ctx, NULL, XKB_KEYMAP_COMPILE_NO_FLAGS);
        if (!st->xkb_keymap) return false;

        st->xkb_state = xkb_state_new(st->xkb_keymap);
        if (!st->xkb_state) return false;

        char *str = xkb_keymap_get_as_string(st->xkb_keymap, XKB_KEYMAP_FORMAT_TEXT_V1);
        if (!str) return false;

        size_t len = strlen(str) + 1;
        int fd = memfd_create("sunshine-xkb-keymap", MFD_CLOEXEC);
        if (fd < 0) {
            free(str);
            return false;
        }
        if (ftruncate(fd, (off_t)len) < 0 || write(fd, str, len) != (ssize_t)len) {
            close(fd);
            free(str);
            return false;
        }
        free(str);

        zwp_virtual_keyboard_v1_keymap(st->vk, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, (uint32_t)len);
        close(fd);
        return true;
    }

    int main(void) {
        signal(SIGINT, on_signal);
        signal(SIGTERM, on_signal);

        struct app_state st;
        memset(&st, 0, sizeof(st));

        st.display = wl_display_connect(NULL);
        if (!st.display) {
            fprintf(stderr, "sunshine-input-bridge: failed to connect to Wayland display\n");
            return 1;
        }

        st.registry = wl_display_get_registry(st.display);
        wl_registry_add_listener(st.registry, &registry_listener, &st);
        wl_display_roundtrip(st.display);

        if (!st.seat || !st.vp_mgr || !st.vk_mgr) {
            fprintf(stderr, "sunshine-input-bridge: missing required Wayland globals (seat=%p vp=%p vk=%p)\n",
                    (void *)st.seat, (void *)st.vp_mgr, (void *)st.vk_mgr);
            return 1;
        }

        st.vp = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(st.vp_mgr, st.seat);
        st.vk = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(st.vk_mgr, st.seat);

        if (!init_keymap(&st)) {
            fprintf(stderr, "sunshine-input-bridge: failed to initialize XKB keymap\n");
            return 1;
        }
        wl_display_flush(st.display);

        int inotify_fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
        if (inotify_fd >= 0) {
            inotify_add_watch(inotify_fd, "/dev/input", IN_CREATE | IN_ATTRIB);
        }

        scan_input_dir(&st);

        int wl_fd = wl_display_get_fd(st.display);
        while (running) {
            struct pollfd pfds[2 + MAX_DEVICES];
            int n = 0;

            pfds[n].fd = wl_fd;
            pfds[n].events = POLLIN;
            n++;

            int inotify_idx = -1;
            if (inotify_fd >= 0) {
                inotify_idx = n;
                pfds[n].fd = inotify_fd;
                pfds[n].events = POLLIN;
                n++;
            }

            int dev_start = n;
            for (int i = 0; i < st.num_devs; i++) {
                pfds[n].fd = st.devs[i].fd;
                pfds[n].events = POLLIN;
                n++;
            }

            if (wl_display_flush(st.display) < 0 && errno != EAGAIN) {
                break;
            }

            int ret = poll(pfds, (nfds_t)n, 1000);
            if (ret < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (ret == 0) {
                scan_input_dir(&st);
                continue;
            }

            if (pfds[0].revents & (POLLERR | POLLHUP)) {
                break;
            }
            if (pfds[0].revents & POLLIN) {
                if (wl_display_dispatch(st.display) < 0) break;
            }

            if (inotify_idx >= 0 && (pfds[inotify_idx].revents & POLLIN)) {
                char buf[4096];
                while (read(inotify_fd, buf, sizeof(buf)) > 0) {}
                scan_input_dir(&st);
            }

            for (int i = st.num_devs - 1; i >= 0; i--) {
                short rev = pfds[dev_start + i].revents;
                if (rev & (POLLERR | POLLHUP | POLLNVAL)) {
                    close_device(&st, i);
                    continue;
                }
                if (rev & POLLIN) {
                    struct input_event ev;
                    int rc;
                    while ((rc = libevdev_next_event(st.devs[i].evdev, LIBEVDEV_READ_FLAG_NORMAL, &ev)) == LIBEVDEV_READ_STATUS_SUCCESS ||
                           rc == LIBEVDEV_READ_STATUS_SYNC) {
                        handle_event(&st, &st.devs[i], &ev);
                    }
                    if (rc < 0 && rc != -EAGAIN) {
                        close_device(&st, i);
                    }
                }
            }
        }

        while (st.num_devs > 0) {
            close_device(&st, st.num_devs - 1);
        }
        if (inotify_fd >= 0) close(inotify_fd);
        if (st.vk) zwp_virtual_keyboard_v1_destroy(st.vk);
        if (st.vp) zwlr_virtual_pointer_v1_destroy(st.vp);
        if (st.xkb_state) xkb_state_unref(st.xkb_state);
        if (st.xkb_keymap) xkb_keymap_unref(st.xkb_keymap);
        if (st.xkb_ctx) xkb_context_unref(st.xkb_ctx);
        wl_display_disconnect(st.display);
        return 0;
    }
  '';
in
  pkgs.runCommand "sunshine-input-bridge" {
    nativeBuildInputs = [
      pkgs.pkg-config
      pkgs.stdenv.cc
      pkgs.wayland-scanner
    ];
    buildInputs = [
      pkgs.libevdev
      pkgs.libxkbcommon
      pkgs.wayland
      pkgs.wlr-protocols
    ];
  } ''
    mkdir -p "$out/bin" build
    cd build

    wayland-scanner client-header \
      "${pkgs.wlr-protocols}/share/wlr-protocols/unstable/wlr-virtual-pointer-unstable-v1.xml" \
      wlr-virtual-pointer-unstable-v1-client-protocol.h
    wayland-scanner private-code \
      "${pkgs.wlr-protocols}/share/wlr-protocols/unstable/wlr-virtual-pointer-unstable-v1.xml" \
      wlr-virtual-pointer-unstable-v1-client-protocol.c

    wayland-scanner client-header \
      "${virtualKeyboardXml}" \
      virtual-keyboard-unstable-v1-client-protocol.h
    wayland-scanner private-code \
      "${virtualKeyboardXml}" \
      virtual-keyboard-unstable-v1-client-protocol.c

    "$CC" -Wall -Wextra -Werror -O2 -I. \
      ${bridgeSrc} \
      wlr-virtual-pointer-unstable-v1-client-protocol.c \
      virtual-keyboard-unstable-v1-client-protocol.c \
      $(pkg-config --cflags --libs wayland-client libevdev xkbcommon) \
      -o "$out/bin/sunshine-input-bridge"
  ''
