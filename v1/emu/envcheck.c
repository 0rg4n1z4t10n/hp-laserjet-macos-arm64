/* SPDX-License-Identifier: Apache-2.0 */
/*
 * hpv1-envcheck: what an x86_64 emulator can rely on, on this Mac and in
 * this process.  Built as a CUPS filter, so CI can run it both from a shell
 * and from cupsd (inside the CUPS sandbox, where HP's filters will run).
 *
 * It ignores its input and writes a plain-text report to stdout, which a
 * CUPS queue sends to the (fake) printer; the same lines go to stderr.
 *
 * Checks:
 *   - which CPUs /usr/lib/dyld has code for (an emulator would run the
 *     x86_64 dyld that macOS itself ships, to load programs the normal way)
 *   - whether macOS's x86_64 system library cache is on disk and readable
 *   - whether the addresses Intel programs and that cache use are free
 *   - whether this process may write and run generated code (JIT)
 *   - whether Unicorn can run x86_64 code here, on memory the host shares
 *
 * Copyright (C) 2026  hp-laserjet-macos-arm64 contributors.
 */
#include <errno.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>
#include <unistd.h>
#include <unicorn/unicorn.h>

int sandbox_check(pid_t pid, const char *operation, int type, ...);

static void say(const char *fmt, ...)
{
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    fprintf(stdout, "%s\n", buf);
    fprintf(stderr, "INFO: envcheck: %s\n", buf);
    fflush(stdout);
}

static const char *CACHES[] = {
    "/System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld/dyld_shared_cache_x86_64",
    "/System/Cryptexes/OS/System/Library/dyld/dyld_shared_cache_x86_64",
    "/System/Library/dyld/dyld_shared_cache_x86_64",
    "/private/var/db/dyld/dyld_shared_cache_x86_64",
    NULL,
};

static void check_dyld(void)
{
    int fd = open("/usr/lib/dyld", O_RDONLY);
    if (fd < 0) { say("dyld: cannot open /usr/lib/dyld: %s", strerror(errno)); return; }
    struct fat_header fh;
    if (read(fd, &fh, sizeof fh) != sizeof fh) { say("dyld: short read"); close(fd); return; }
    uint32_t magic = OSSwapBigToHostInt32(fh.magic);
    if (magic != FAT_MAGIC && magic != FAT_MAGIC_64) {
        say("dyld: not a universal file (magic %08x): one CPU only", fh.magic);
        close(fd);
        return;
    }
    uint32_t n = OSSwapBigToHostInt32(fh.nfat_arch);
    char list[256] = "";
    for (uint32_t i = 0; i < n && i < 8; i++) {
        struct fat_arch fa;
        if (read(fd, &fa, sizeof fa) != sizeof fa) break;
        int ct = (int)OSSwapBigToHostInt32((uint32_t)fa.cputype);
        int cs = (int)OSSwapBigToHostInt32((uint32_t)fa.cpusubtype) & 0xff;
        const char *name = ct == CPU_TYPE_X86_64 ? "x86_64" : ct == CPU_TYPE_ARM64 ? (cs == 2 ? "arm64e" : "arm64") : "other";
        strlcat(list, name, sizeof list);
        strlcat(list, " ", sizeof list);
    }
    say("dyld: universal, CPUs: %s", list);
    close(fd);
}

static void check_cache(void)
{
    int found = 0;
    for (int i = 0; CACHES[i]; i++) {
        int fd = open(CACHES[i], O_RDONLY);
        if (fd < 0) {
            if (errno != ENOENT) say("cache: %s: %s", CACHES[i], strerror(errno));
            continue;
        }
        char magic[17] = {0};
        ssize_t r = read(fd, magic, 16);
        off_t size = lseek(fd, 0, SEEK_END);
        say("cache: %s readable, %lld bytes, magic \"%.16s\"", CACHES[i], (long long)size, r == 16 ? magic : "?");
        close(fd);
        /* Newer caches are split into numbered sub-caches beside it. */
        int subs = 0;
        for (int k = 1; k < 64; k++) {
            char p[512];
            snprintf(p, sizeof p, "%s.%02d", CACHES[i], k);
            if (access(p, R_OK) != 0) break;
            subs++;
        }
        char p[512];
        snprintf(p, sizeof p, "%s.symbols", CACHES[i]);
        say("cache: %d numbered sub-caches readable%s", subs, access(p, R_OK) == 0 ? ", .symbols readable" : "");
        found = 1;
        break;
    }
    if (!found) say("cache: no x86_64 system library cache found");
}

static void check_address(uint64_t addr, uint64_t size, const char *what)
{
    vm_address_t a = (vm_address_t)addr;
    kern_return_t kr = vm_allocate(mach_task_self(), &a, (vm_size_t)size, VM_FLAGS_FIXED);
    say("address 0x%llx + 0x%llx (%s): %s", (unsigned long long)addr, (unsigned long long)size, what,
        kr == KERN_SUCCESS ? "free, allocated" : mach_error_string(kr));
    if (kr == KERN_SUCCESS) vm_deallocate(mach_task_self(), a, (vm_size_t)size);
}

static void check_jit(void)
{
    void *p = mmap(NULL, 16384, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
    if (p == MAP_FAILED) { say("jit: MAP_JIT refused: %s", strerror(errno)); return; }
    pthread_jit_write_protect_np(0);
    uint32_t code[] = { 0x52800540 /* mov w0, #42 */, 0xd65f03c0 /* ret */ };
    memcpy(p, code, sizeof code);
    pthread_jit_write_protect_np(1);
    sys_icache_invalidate(p, sizeof code);
    int (*fn)(void) = (int (*)(void))p;
    say("jit: generated code ran, returned %d", fn());
    munmap(p, 16384);
}

static void check_unicorn(void)
{
    uc_engine *uc;
    uc_err err = uc_open(UC_ARCH_X86, UC_MODE_64, &uc);
    if (err) { say("unicorn: uc_open: %s", uc_strerror(err)); return; }
    /* Guest memory that is the host's own memory at the same address, as
     * an emulator needs so that pointers mean the same to both. */
    uint64_t base = 0x7ff810000000ULL, size = 0x200000;
    vm_address_t a = (vm_address_t)base;
    kern_return_t kr = vm_allocate(mach_task_self(), &a, size, VM_FLAGS_FIXED);
    if (kr != KERN_SUCCESS) {
        say("unicorn: cannot reserve host memory at 0x%llx: %s", (unsigned long long)base, mach_error_string(kr));
        uc_close(uc);
        return;
    }
    err = uc_mem_map_ptr(uc, base, size, UC_PROT_ALL, (void *)a);
    if (err) { say("unicorn: uc_mem_map_ptr: %s", uc_strerror(err)); uc_close(uc); return; }
    /* mov rax, 0x1122334455667788; mov [rdi], rax; add rax, rbx; */
    const uint8_t code[] = {
        0x48, 0xb8, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11,
        0x48, 0x89, 0x07,
        0x48, 0x01, 0xd8,
    };
    memcpy((void *)a, code, sizeof code);
    uint64_t rdi = base + 0x1000, rbx = 1;
    uc_reg_write(uc, UC_X86_REG_RDI, &rdi);
    uc_reg_write(uc, UC_X86_REG_RBX, &rbx);
    err = uc_emu_start(uc, base, base + sizeof code, 0, 0);
    uint64_t rax = 0;
    uc_reg_read(uc, UC_X86_REG_RAX, &rax);
    uint64_t seen = *(volatile uint64_t *)(a + 0x1000);
    say("unicorn: %s, rax=0x%llx, host sees guest store 0x%llx (%s)", err ? uc_strerror(err) : "ran",
        (unsigned long long)rax, (unsigned long long)seen,
        seen == 0x1122334455667788ULL && rax == 0x1122334455667789ULL ? "ok" : "WRONG");
    uc_close(uc);
    vm_deallocate(mach_task_self(), a, size);
}

int main(int argc, char **argv)
{
    (void)argv;
    struct utsname u;
    uname(&u);
    say("hpv1-envcheck: %s %s, uid %d, %s", u.machine, u.release, (int)getuid(),
        argc > 1 ? "started as a CUPS filter" : "started from a shell");
    say("sandbox: %s", sandbox_check(getpid(), NULL, 0) ? "this process is sandboxed" : "not sandboxed");
    int translated = 0;
    size_t sz = sizeof translated;
    if (sysctlbyname("sysctl.proc_translated", &translated, &sz, NULL, 0) == 0)
        say("rosetta: this process is %s", translated ? "translated" : "native");
    check_dyld();
    check_cache();
    check_address(0x100000000ULL, 0x1000000, "where Intel programs load");
    check_address(0x7ff800000000ULL, 0x40000000, "the x86_64 cache's usual base");
    check_address(0x7fffffe00000ULL, 0x1000, "the x86_64 commpage");
    check_jit();
    check_unicorn();
    say("done");
    return 0;
}
