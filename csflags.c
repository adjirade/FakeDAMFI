// csflags — print the code-signing flags of a running process, so "is this third-party binary still
// tagged CS_PLATFORM_BINARY?" becomes a number instead of a guess.
//
// Why this exists: tccd refuses to raise a privacy prompt when the requesting binary is tagged
// CS_PLATFORM_BINARY without being Apple-signed ("prompt policy is Deny"). That tag is a side effect
// of the AMFI bitmask this machine boots with (amfi=0x80, AMFI_ALLOW_EVERYTHING). Any experiment with
// a different mask is judged by this probe: no CS_PLATFORM_BINARY on an ad-hoc binary means tccd will
// prompt again, which is exactly what this machine has never had.
//
//   ./csflags            flags of this binary (clang output, ad-hoc signed)
//   ./csflags <pid>      flags of another process
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// csops() lives in libsystem_kernel but sys/codesign.h is not part of the public SDK, so the one
// declaration needed here is spelled out instead of pulling in a private header.
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#define CS_OPS_STATUS 0

#ifndef CS_ADHOC
#define CS_ADHOC            0x00000002
#endif
#ifndef CS_HARD
#define CS_HARD             0x00000100
#endif
#ifndef CS_RESTRICT
#define CS_RESTRICT         0x00000800
#endif
#ifndef CS_ENFORCEMENT
#define CS_ENFORCEMENT      0x00001000
#endif
#ifndef CS_REQUIRE_LV
#define CS_REQUIRE_LV       0x00002000
#endif
#ifndef CS_PLATFORM_BINARY
#define CS_PLATFORM_BINARY  0x04000000
#endif
#ifndef CS_GET_TASK_ALLOW
#define CS_GET_TASK_ALLOW   0x00000004
#endif
#ifndef CS_INSTALLER
#define CS_INSTALLER        0x00000008
#endif
#ifndef CS_DEBUGGED
#define CS_DEBUGGED         0x10000000
#endif

static const struct { unsigned int mask; const char *name; } kBits[] = {
    { CS_ADHOC,           "ADHOC" },
    { CS_GET_TASK_ALLOW,  "GET_TASK_ALLOW" },
    { CS_INSTALLER,       "INSTALLER" },
    { CS_HARD,            "HARD" },
    { CS_RESTRICT,        "RESTRICT" },
    { CS_ENFORCEMENT,     "ENFORCEMENT" },
    { CS_REQUIRE_LV,      "REQUIRE_LV" },
    { CS_PLATFORM_BINARY, "PLATFORM_BINARY" },
    { CS_DEBUGGED,        "DEBUGGED" },
};

int main(int argc, char **argv) {
    pid_t pid = argc > 1 ? (pid_t)atoi(argv[1]) : getpid();
    unsigned int flags = 0;
    if (csops(pid, CS_OPS_STATUS, &flags, sizeof flags) == -1) {
        fprintf(stderr, "csops(%d) failed: %s\n", (int)pid, strerror(errno));
        return 1;
    }
    printf("pid %d flags 0x%08x:", (int)pid, flags);
    for (size_t i = 0; i < sizeof kBits / sizeof kBits[0]; i++)
        if (flags & kBits[i].mask)
            printf(" %s", kBits[i].name);
    printf("\n");
    // The one line a mask experiment cares about.
    if (flags & CS_PLATFORM_BINARY)
        printf("verdict: platform-binary-tagged -> tccd will deny prompts for this binary\n");
    else
        printf("verdict: normal third-party -> tccd may prompt for this binary\n");
    return 0;
}
