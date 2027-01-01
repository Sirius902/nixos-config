#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#ifndef SAVESYNC_BIN
#error "SAVESYNC_BIN must be defined at compile time"
#endif

static int stash_and_unset(const char *name, const char *orig_val, const char *orig_set) {
  const char *val = getenv(name);
  if (val != NULL) {
    /* Copy `val` before mutating environ with `orig_set` per POSIX getenv(3). */
    if (setenv(orig_val, val, 1) != 0 || setenv(orig_set, "1", 1) != 0 || unsetenv(name) != 0) {
      return -1;
    }
  } else {
    /* Clear any pre-existing stash variables so ambient SAVESYNC_ORIG_*
       values cannot be injected into the child process environment. */
    if (unsetenv(orig_set) != 0 || unsetenv(orig_val) != 0) {
      return -1;
    }
  }
  return 0;
}

int main(int argc, char **argv) {
  if (argc < 1) {
    fprintf(stderr, "savesync: empty argv\n");
    return 127;
  }

  if (stash_and_unset("LD_PRELOAD", "SAVESYNC_ORIG_LD_PRELOAD", "SAVESYNC_ORIG_LD_PRELOAD_SET") != 0 ||
      stash_and_unset("LD_AUDIT", "SAVESYNC_ORIG_LD_AUDIT", "SAVESYNC_ORIG_LD_AUDIT_SET") != 0 ||
      stash_and_unset("LD_LIBRARY_PATH", "SAVESYNC_ORIG_LD_LIBRARY_PATH", "SAVESYNC_ORIG_LD_LIBRARY_PATH_SET") != 0 ||
      stash_and_unset("GCONV_PATH", "SAVESYNC_ORIG_GCONV_PATH", "SAVESYNC_ORIG_GCONV_PATH_SET") != 0 ||
      stash_and_unset("LOCPATH", "SAVESYNC_ORIG_LOCPATH", "SAVESYNC_ORIG_LOCPATH_SET") != 0) {
    perror("savesync: env setup failed");
    return 127;
  }

  execv(SAVESYNC_BIN, argv);
  perror(SAVESYNC_BIN);
  return 127;
}
