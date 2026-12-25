/* SPDX-License-Identifier: Apache-2.0 */
/*
 * hpv1-run - stands in for one of HP's Intel-only programs (a CUPS filter
 * or backend) on an Apple silicon Mac, and starts HP's own program:
 * translated by Rosetta when Rosetta is installed, otherwise in our
 * emulator, hpv1-x86.
 *
 * hpv1-setup copies this program over each of HP's Intel programs that
 * CUPS can run, and moves HP's program next to it (NAME becomes
 * NAME.intel), or, in folders where every file counts (CUPS's backend
 * folder), into /Library/Printers/hpv1/intel/ under the same path.  So
 * printer files and queues keep pointing where they always did.
 *
 * Which way HP's program runs:
 *   HPV1_ENGINE in the environment, else the first word of
 *   /Library/Printers/hpv1/etc/engine, else "auto":
 *     auto      Rosetta if it is installed, otherwise the emulator
 *     rosetta   Rosetta only (fails if it is not installed)
 *     emulator  the emulator only
 *
 * Copyright (C) 2026 the hp-laserjet-macos-arm64 authors.
 */
#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef PREFIX
#define PREFIX "/Library/Printers/hpv1"
#endif

#ifndef EBADARCH
#define EBADARCH 86
#endif

static const char *self_name = "hpv1-run";

static void say(const char *level, const char *msg, const char *what)
{
    /* CUPS reads "ERROR: ..." lines on stderr into its log and the job's state */
    fprintf(stderr, "%s: %s: %s%s%s\n", level, self_name, msg, what ? ": " : "", what ? what : "");
}

static int exists(const char *p)
{
    struct stat st;
    return stat(p, &st) == 0 && S_ISREG(st.st_mode);
}

static void engine(char *out, size_t n)
{
    const char *e = getenv("HPV1_ENGINE");
    char buf[64] = "";
    if (!e || !*e) {
        FILE *f = fopen(PREFIX "/etc/engine", "r");
        if (f) {
            if (fscanf(f, "%63s", buf) != 1) buf[0] = 0;
            fclose(f);
        }
        e = buf;
    }
    if (strcmp(e, "rosetta") != 0 && strcmp(e, "emulator") != 0) e = "auto";
    snprintf(out, n, "%s", e);
}

int main(int argc, char **argv)
{
    char self[PATH_MAX], real[PATH_MAX], target[PATH_MAX + 16], mode[16];
    uint32_t size = sizeof self;
    if (_NSGetExecutablePath(self, &size) != 0 || !realpath(self, real)) {
        say("ERROR", "cannot find where I am", NULL);
        return 1;
    }
    const char *base = strrchr(real, '/');
    self_name = base ? base + 1 : real;

    /* HP's program: beside us, or kept under PREFIX/intel at our own path */
    snprintf(target, sizeof target, "%s.intel", real);
    if (!exists(target)) {
        snprintf(target, sizeof target, "%s/intel%s", PREFIX, real);
        if (!exists(target)) {
            say("ERROR", "HP's program is missing (run hpv1-setup again)", real);
            return 1;
        }
    }

    engine(mode, sizeof mode);
    if (strcmp(mode, "emulator") != 0) {
        /* the kernel hands an Intel program to Rosetta by itself */
        execv(target, argv);
        int err = errno;
        if (err != EBADARCH || strcmp(mode, "rosetta") == 0) {
            say("ERROR", err == EBADARCH ? "Rosetta is not installed" : strerror(err), target);
            return 1;
        }
        /* no Rosetta: the emulator */
    }

    char **nargv = calloc((size_t)argc + 5, sizeof *nargv);
    if (!nargv) return 1;
    int k = 0;
    nargv[k++] = "hpv1-x86";
    nargv[k++] = "--argv0";
    nargv[k++] = argc > 0 ? argv[0] : target;
    nargv[k++] = target;
    for (int i = 1; i < argc; i++) nargv[k++] = argv[i];
    nargv[k] = NULL;
    /* PREFIX/etc/trace: every emulated program writes down its system calls (for bug reports) */
    if (exists(PREFIX "/etc/trace")) {
        char tf[PATH_MAX];
        const char *tmp = getenv("TMPDIR");
        snprintf(tf, sizeof tf, "%s/hpv1-x86-%s-%d.trace", tmp && *tmp ? tmp : "/tmp", self_name, (int)getpid());
        setenv("HPV1_X86_TRACE", "1", 1);
        setenv("HPV1_X86_TRACE_FILE", tf, 1);
        fprintf(stderr, "DEBUG: hpv1-run: tracing to %s\n", tf);
    }
    const char *emu = getenv("HPV1_EMULATOR");
    if (!emu || !*emu) emu = PREFIX "/libexec/hpv1-x86";
    execv(emu, nargv);
    say("ERROR", strerror(errno), emu);
    return 1;
}
