#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef SAVESYNC_BIN
#error "SAVESYNC_BIN must be defined at compile time"
#endif

#ifndef GAME_ID
#error "GAME_ID must be defined at compile time"
#endif

#ifndef UNWRAPPED_BIN
#error "UNWRAPPED_BIN must be defined at compile time"
#endif

int main(int argc, char **argv) {
  if (argc < 1) {
    fprintf(stderr, "savesync-launcher: empty argv\n");
    return 127;
  }

  const char *disable = getenv("SAVESYNC_DISABLE");
  if (disable != NULL && strcmp(disable, "1") == 0) {
    execv(UNWRAPPED_BIN, argv);
    perror(UNWRAPPED_BIN);
    return 127;
  }

  const char *active = getenv("SAVESYNC_ACTIVE_GAME");
  if (active != NULL && strcmp(active, GAME_ID) == 0) {
    execv(UNWRAPPED_BIN, argv);
    perror(UNWRAPPED_BIN);
    return 127;
  }

  size_t extra = 5; /* savesync, run, GAME_ID, --, UNWRAPPED_BIN */
  size_t n = (size_t)(argc - 1) + extra + 1;
  char **new_argv = calloc(n, sizeof(char *));
  if (new_argv == NULL) {
    perror("calloc");
    return 127;
  }

  new_argv[0] = SAVESYNC_BIN;
  new_argv[1] = "run";
  new_argv[2] = GAME_ID;
  new_argv[3] = "--";
  new_argv[4] = UNWRAPPED_BIN;
  for (int i = 1; i < argc; ++i) {
    new_argv[extra + (size_t)(i - 1)] = argv[i];
  }
  new_argv[n - 1] = NULL;

  execv(SAVESYNC_BIN, new_argv);
  perror(SAVESYNC_BIN);
  return 127;
}
