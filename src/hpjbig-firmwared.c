/*
 * hpjbig-firmwared - send firmware to HP LaserJet P1005/P1006/P1007/P1008/P1009/P1505
 *
 * These printers keep no firmware of their own: it has to be sent every
 * time they are switched on.  launchd starts this program when one of them
 * appears on USB (an IOKit matching event, see the LaunchDaemon plist) and
 * once at boot.  It asks the CUPS usb backend for the attached printers;
 * any supported model whose IEEE 1284 device ID has no FWVER field gets its
 * firmware, sent through the same usb backend that CUPS prints with.
 *
 * The firmware is HP's and is not shipped with this driver.  If it is
 * missing, this program runs hpjbig-get-firmware once to fetch it from
 * Apple's HP printer driver package.
 *
 * Copyright (c) 2026 the hp-laserjet-macos-arm64 authors.
 * This program is free software; you can redistribute it and/or modify it
 * under the terms of the GNU General Public License as published by the
 * Free Software Foundation; either version 2 of the License, or (at your
 * option) any later version.
 */

#include <dispatch/dispatch.h>
#include <xpc/xpc.h>

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef HPJBIG_PREFIX
#define HPJBIG_PREFIX "/Library/Printers/hpjbig"
#endif
#define FIRMWARE_DIR  HPJBIG_PREFIX "/firmware"
#define GET_FIRMWARE  HPJBIG_PREFIX "/bin/hpjbig-get-firmware"
#define USB_BACKEND   "/usr/libexec/cups/backend/usb"

#define SCAN_DELAY_S  3     /* let the printer settle after it appears */
#define IDLE_EXIT_S   120   /* launchd starts us again on the next event */

extern char **environ;

static const struct {
    const char *model;      /* substring of the 1284 MDL field */
    const char *firmware;
} Models[] = {
    { "P1005", "sihpP1005.dl" },
    { "P1006", "sihpP1006.dl" },
    { "P1007", "sihpP1005.dl" },
    { "P1008", "sihpP1006.dl" },
    { "P1009", "sihpP1006.dl" },   /* as HP's own driver did */
    { "P1505n", NULL },            /* no firmware download (HP, HPLIP) */
    { "P1505", "sihpP1505.dl" },
};
#define NMODELS (sizeof(Models) / sizeof(Models[0]))

static int Fetched;             /* hpjbig-get-firmware already tried */
static dispatch_source_t ScanTimer, IdleTimer;

static void
logmsg(const char *fmt, ...)
{
    char ts[32];
    time_t now = time(NULL);
    va_list ap;

    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", localtime(&now));
    fprintf(stderr, "%s hpjbig-firmwared: ", ts);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    fflush(stderr);
}

/* Run argv with extra environment, wait for it, return exit status. */
static int
run(char *const argv[], const char *extra_env, const char *stdout_path)
{
    posix_spawn_file_actions_t fa;
    pid_t pid;
    int status = -1, rc;
    char *envp[64];
    int n = 0;

    for (char **e = environ; *e && n < 60; e++)
        if (!extra_env || strncmp(*e, "DEVICE_URI=", 11))
            envp[n++] = *e;
    if (extra_env)
        envp[n++] = (char *)extra_env;
    envp[n] = NULL;

    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    if (stdout_path)
        posix_spawn_file_actions_addopen(&fa, 1, stdout_path,
                                         O_WRONLY | O_CREAT | O_TRUNC, 0600);
    rc = posix_spawn(&pid, argv[0], &fa, NULL, argv, envp);
    posix_spawn_file_actions_destroy(&fa);
    if (rc) {
        logmsg("cannot run %s: %s", argv[0], strerror(rc));
        return -1;
    }
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
        ;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128;
}

static const char *
firmware_for(const char *devid)
{
    const char *mdl = strstr(devid, "MDL:");
    if (!mdl)
        return NULL;
    const char *end = strchr(mdl, ';');
    size_t len = end ? (size_t)(end - mdl) : strlen(mdl);
    for (size_t i = 0; i < NMODELS; i++) {
        const char *hit = strstr(mdl, Models[i].model);
        if (hit && (size_t)(hit - mdl) < len)
            return Models[i].firmware;
    }
    return NULL;
}

static void
send_firmware(const char *uri, const char *fw)
{
    char path[1024], env[2048];
    struct stat st;

    snprintf(path, sizeof(path), "%s/%s", FIRMWARE_DIR, fw);
    if (stat(path, &st) != 0 && !Fetched) {
        Fetched = 1;
        logmsg("%s is missing; running hpjbig-get-firmware", path);
        char *argv[] = { GET_FIRMWARE, NULL };
        int rc = run(argv, NULL, NULL);
        if (rc)
            logmsg("hpjbig-get-firmware failed (exit %d)", rc);
    }
    if (stat(path, &st) != 0) {
        logmsg("cannot send firmware to %s: %s is missing "
               "(run 'sudo %s')", uri, path, GET_FIRMWARE);
        return;
    }

    logmsg("sending %s (%lld bytes) to %s", fw, (long long)st.st_size, uri);
    snprintf(env, sizeof(env), "DEVICE_URI=%s", uri);
    char *argv[] = { USB_BACKEND, "1", "root", "hpjbig-firmware", "1", "",
                     path, NULL };
    int rc = run(argv, env, NULL);
    logmsg("usb backend finished with status %d", rc);
}

/* One line of `usb` backend output looks like:
   direct usb://HP/LaserJet%20P1005?serial=XXX "HP LaserJet P1005" "..." "MFG:...;MDL:...;" "" */
static void
scan(void)
{
    char tmp[] = "/tmp/hpjbig-firmwared.XXXXXX";
    int fd = mkstemp(tmp);
    if (fd < 0) {
        logmsg("mkstemp: %s", strerror(errno));
        return;
    }
    close(fd);

    char *argv[] = { USB_BACKEND, NULL };
    run(argv, NULL, tmp);

    FILE *fp = fopen(tmp, "r");
    unlink(tmp);
    if (!fp)
        return;

    char line[4096];
    int found = 0;
    while (fgets(line, sizeof(line), fp)) {
        char uri[1024];
        if (sscanf(line, "%*s %1023s", uri) != 1 || strncmp(uri, "usb://", 6))
            continue;
        /* The device ID is the 4th quoted field (3rd after the URI). */
        char *q = line;
        for (int i = 0; i < 5 && q; i++)
            q = strchr(q + 1, '"');
        if (!q)
            continue;
        char *devid = q + 1, *e = strchr(devid, '"');
        if (e)
            *e = '\0';
        const char *fw = firmware_for(devid);
        if (!fw)
            continue;
        found++;
        if (strstr(devid, "FWVER")) {
            logmsg("%s already has its firmware", uri);
            continue;
        }
        send_firmware(uri, fw);
    }
    fclose(fp);
    if (!found)
        logmsg("no printer that needs firmware is attached");
}

static void
arm_idle_exit(void)
{
    dispatch_source_set_timer(IdleTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)IDLE_EXIT_S * NSEC_PER_SEC),
        DISPATCH_TIME_FOREVER, NSEC_PER_SEC);
}

static void
schedule_scan(void)
{
    dispatch_source_set_timer(ScanTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)SCAN_DELAY_S * NSEC_PER_SEC),
        DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 2);
    arm_idle_exit();
}

int
main(int argc, char *argv[])
{
    dispatch_queue_t q = dispatch_get_main_queue();

    if (argc > 1 && !strcmp(argv[1], "--scan")) {  /* manual one-shot */
        scan();
        return 0;
    }
    if (argc > 1) {
        fprintf(stderr, "usage: %s [--scan]\n", argv[0]);
        return 2;
    }

    signal(SIGPIPE, SIG_IGN);
    ScanTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_event_handler(ScanTimer, ^{
        scan();
        arm_idle_exit();
    });
    dispatch_resume(ScanTimer);

    IdleTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_event_handler(IdleTimer, ^{
        logmsg("idle, exiting");
        exit(0);
    });
    dispatch_resume(IdleTimer);

    /* Consume IOKit matching events so launchd does not start us again
       for the same event; each one triggers a (debounced) scan. */
    xpc_set_event_stream_handler("com.apple.iokit.matching", q,
        ^(xpc_object_t event) {
            const char *name = xpc_dictionary_get_string(event,
                                                         XPC_EVENT_KEY_NAME);
            logmsg("USB event %s", name ? name : "(unnamed)");
            schedule_scan();
        });

    logmsg("started");
    schedule_scan();
    dispatch_main();
}
