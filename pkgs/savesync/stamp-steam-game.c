#include <errno.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <X11/Xatom.h>
#include <X11/Xlib.h>

static int ignore_x_error(Display *dpy, XErrorEvent *ev) {
  (void)dpy;
  (void)ev;
  return 0;
}

static int parse_u32_nonzero(const char *s, uint32_t *out) {
  if (s == NULL || s[0] < '0' || s[0] > '9') {
    return 0;
  }
  errno = 0;
  char *end = NULL;
  unsigned long long v = strtoull(s, &end, 10);
  if (errno != 0 || end == s || *end != '\0' || v == 0 || v > UINT32_MAX) {
    return 0;
  }
  *out = (uint32_t)v;
  return 1;
}

/* Resolves the 32-bit AppID Gamescope expects in STEAM_GAME(CARDINAL):
   SteamAppId / STEAM_COMPAT_APP_ID for Steam games, or the high 32 bits of
   SteamGameId for non-Steam shortcuts (CGameID type nibble == 2). */
static uint32_t resolve_steam_appid(void) {
  uint32_t id = 0;
  if (parse_u32_nonzero(getenv("SteamAppId"), &id)) {
    return id;
  }
  if (parse_u32_nonzero(getenv("STEAM_COMPAT_APP_ID"), &id)) {
    return id;
  }
  const char *gid = getenv("SteamGameId");
  if (gid != NULL && gid[0] >= '0' && gid[0] <= '9') {
    errno = 0;
    char *end = NULL;
    unsigned long long v = strtoull(gid, &end, 10);
    if (errno == 0 && end != gid && *end == '\0' && v != 0) {
      if (v <= UINT32_MAX) {
        return (uint32_t)v;
      }
      if (((v >> 24) & 0xffULL) == 2ULL) {
        return (uint32_t)(v >> 32);
      }
    }
  }
  return 0;
}

static int read_cardinal_prop(Display *dpy, Window w, Atom prop, unsigned long *out) {
  Atom actual_type = None;
  int actual_fmt = 0;
  unsigned long nitems = 0;
  unsigned long bytes_after = 0;
  unsigned char *data = NULL;
  if (XGetWindowProperty(dpy, w, prop, 0, 1, False, XA_CARDINAL,
                         &actual_type, &actual_fmt, &nitems, &bytes_after,
                         &data) != Success) {
    return 0;
  }
  int ok = 0;
  if (actual_type == XA_CARDINAL && actual_fmt == 32 && nitems >= 1 && data != NULL) {
    *out = *(unsigned long *)data;
    ok = 1;
  }
  if (data != NULL) {
    XFree(data);
  }
  return ok;
}

static void maybe_stamp_window(Display *dpy, Window w, Atom pid_atom,
                               Atom game_atom, pid_t target_pid,
                               unsigned long appid) {
  unsigned long win_pid = 0;
  if (!read_cardinal_prop(dpy, w, pid_atom, &win_pid) ||
      win_pid != (unsigned long)target_pid) {
    return;
  }
  unsigned long existing = 0;
  if (read_cardinal_prop(dpy, w, game_atom, &existing) && existing != 0) {
    return;
  }
  XChangeProperty(dpy, w, game_atom, XA_CARDINAL, 32, PropModeReplace,
                  (const unsigned char *)&appid, 1);
  XFlush(dpy);
}

static void scan_root_children(Display *dpy, Window root, Atom pid_atom,
                               Atom game_atom, pid_t target_pid,
                               unsigned long appid) {
  Window dummy_root = None;
  Window dummy_parent = None;
  Window *children = NULL;
  unsigned int nchildren = 0;
  if (XQueryTree(dpy, root, &dummy_root, &dummy_parent, &children, &nchildren) == 0) {
    return;
  }
  for (unsigned int i = 0; i < nchildren; ++i) {
    maybe_stamp_window(dpy, children[i], pid_atom, game_atom, target_pid, appid);
  }
  if (children != NULL) {
    XFree(children);
  }
}

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "--print-appid") == 0) {
    printf("%u\n", resolve_steam_appid());
    return 0;
  }
  if (argc != 2) {
    return 1;
  }

  uint32_t raw_pid = 0;
  if (!parse_u32_nonzero(argv[1], &raw_pid)) {
    return 1;
  }
  pid_t target_pid = (pid_t)raw_pid;

  uint32_t appid32 = resolve_steam_appid();
  if (appid32 == 0) {
    return 0;
  }
  unsigned long appid = (unsigned long)appid32;

  Display *dpy = XOpenDisplay(NULL);
  if (dpy == NULL) {
    return 0;
  }
  XSetErrorHandler(ignore_x_error);

  Window root = DefaultRootWindow(dpy);
  Atom pid_atom = XInternAtom(dpy, "_NET_WM_PID", False);
  Atom game_atom = XInternAtom(dpy, "STEAM_GAME", False);

  XSelectInput(dpy, root, SubstructureNotifyMask);
  XFlush(dpy);

  scan_root_children(dpy, root, pid_atom, game_atom, target_pid, appid);

  struct pollfd pfd;
  pfd.fd = ConnectionNumber(dpy);
  pfd.events = POLLIN;

  /* Exit as soon as the parent zenity process finishes and reparents us. */
  while (getppid() == target_pid) {
    while (XPending(dpy) > 0) {
      XEvent ev;
      XNextEvent(dpy, &ev);
      if (ev.type == MapNotify) {
        maybe_stamp_window(dpy, ev.xmap.window, pid_atom, game_atom, target_pid, appid);
      } else if (ev.type == CreateNotify) {
        maybe_stamp_window(dpy, ev.xcreatewindow.window, pid_atom, game_atom, target_pid, appid);
      }
    }

    int r = poll(&pfd, 1, 100);
    if (r < 0) {
      if (errno == EINTR) {
        continue;
      }
      break;
    }
    if (r == 0) {
      scan_root_children(dpy, root, pid_atom, game_atom, target_pid, appid);
    } else if ((pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) {
      break;
    }
  }

  XCloseDisplay(dpy);
  return 0;
}
