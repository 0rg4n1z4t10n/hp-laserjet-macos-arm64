/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * hpv1-x86: run an Intel (x86_64) macOS program on Apple silicon, without
 * Rosetta.
 *
 *     hpv1-x86 [-t] PROGRAM [ARG...]
 *
 * The program runs the way macOS itself would start it: we load it and the
 * Intel half of /usr/lib/dyld into memory, and dyld then loads every library
 * the program needs from the Intel system library cache that macOS keeps on
 * disk (and from the program's own frameworks).  Nothing from Apple or HP is
 * copied or shipped with this program; it uses the files already on the Mac.
 *
 * The Intel instructions run in Unicorn (an x86_64 CPU emulator).  Intel
 * programs talk to the kernel through system calls; we pass those to the
 * macOS kernel, which takes the same calls from Apple silicon programs, with
 * the same numbers and the same 64-bit structures.  Memory is shared: the
 * Intel code sees our own address space at the same addresses, so pointers
 * passed to the kernel need no translation.  The few things that differ
 * between an Intel Mac and this one are handled here:
 *   - page size: Intel programs expect 4 KB pages, Apple silicon has 16 KB;
 *   - the "commpage", a page of system data at a fixed Intel address;
 *   - questions about the CPU (sysctl, cpuid, the timebase);
 *   - signals and threads, which carry CPU state.
 *
 * -t (or HPV1_X86_TRACE=1) logs every system call to stderr.
 *
 * Copyright (C) 2026  hp-laserjet-macos-arm64 contributors.
 */
#define _DARWIN_C_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <libproc.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#include <unicorn/unicorn.h>

extern char **environ;

/* ---------- logging ---------- */

static int trace;
/* HPV1_X86_STATS=1: where the time went, printed at the end */
static int stats;
/* CPUs the Intel code is told about: one by default.  Only one Intel thread runs at a time (the
   lock), so more would only add threads that wait for each other; HPV1_X86_NCPU changes it. */
static int emu_ncpu = 1;
static struct { uint64_t t0, emu_ns, host_ns, gilwait_ns, forget_ns, starts, syscalls, forgets, forget_pages, faultmaps, preempts; } st;
static uint64_t stat_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static void print_stats(void)
{
    if (!stats) return;
    uint64_t total = stat_ns() - st.t0;
    fprintf(stderr, "hpv1-x86 stats: %.2f s in all; Intel code %.2f s (%llu runs), system calls %.2f s (%llu), "
            "waiting for the lock %.2f s, %llu forgets (%llu pages, %.2f s), %llu maps on fault, %llu switches\n",
            total / 1e9, st.emu_ns / 1e9, (unsigned long long)st.starts, st.host_ns / 1e9,
            (unsigned long long)st.syscalls, st.gilwait_ns / 1e9, (unsigned long long)st.forgets,
            (unsigned long long)st.forget_pages, st.forget_ns / 1e9, (unsigned long long)st.faultmaps, (unsigned long long)st.preempts);
}

static void die(const char *fmt, ...) __attribute__((noreturn, format(printf, 1, 2)));
static void die(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    char msg[2048];
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    fprintf(stderr, "hpv1-x86: %s\n", msg);
    const char *log = getenv("HPV1_X86_LOG");    /* where a caller that drops our stderr can look */
    if (log) {
        FILE *f = fopen(log, "a");
        if (f) { fprintf(f, "hpv1-x86 (pid %d): %s\n", (int)getpid(), msg); fclose(f); }
    }
    exit(127);
}

static FILE *tracef;                    /* HPV1_X86_TRACE_FILE, or stderr */
/* (a trace file also names the thread on each line) */
#define TRACE(...) do { if (trace) { if (tracef) fprintf(tracef, "hpv1-x86 [%x]: ", trace_thread()); \
                                     else fputs("hpv1-x86: ", stderr);                               \
                                     fprintf(tracef ? tracef : stderr, __VA_ARGS__); } } while (0)
static unsigned trace_thread(void);

/* ---------- pages ---------- */

#define GPAGE 0x1000ULL                 /* guest (Intel) page */
#define WINDOW_END 0x180000000ULL     /* build.sh links with a __PAGEZERO up to here: below it is free for windows */
static uint64_t HPAGE;                  /* host page, 16 KB on Apple silicon */
#define DOWN(x, p) ((x) & ~((p) - 1))
#define UP(x, p) (((x) + (p) - 1) & ~((p) - 1))

/*
 * What the Intel code believes each 4 KB page's protection is.  The host can
 * only protect 16 KB pages, so a host page gets the union of its four guest
 * pages (without execute: the host never runs Intel code).  Two-level table
 * over the 47-bit user address space.
 */
#define PROT_UNSET 0x80
static uint8_t *gprot_l1[1 << 17];      /* 2^35 pages / 2^18 per leaf */

static uint8_t *gprot_slot(uint64_t addr, bool create)
{
    uint64_t page = addr >> 12;
    uint64_t i = page >> 18, j = page & ((1 << 18) - 1);
    if (i >= (1 << 17)) return NULL;
    if (!gprot_l1[i]) {
        if (!create) return NULL;
        gprot_l1[i] = malloc(1 << 18);
        if (!gprot_l1[i]) die("out of memory");
        memset(gprot_l1[i], PROT_UNSET, 1 << 18);
    }
    return &gprot_l1[i][j];
}

static void gprot_set(uint64_t addr, uint64_t len, int prot)
{
    for (uint64_t a = DOWN(addr, GPAGE); a < addr + len; a += GPAGE) {
        uint8_t *s = gprot_slot(a, true);
        if (s) *s = (uint8_t)(prot & 7);
    }
}

static int host_prot_of(uint64_t addr)
{
    mach_vm_address_t a = addr;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj;
    if (mach_vm_region(mach_task_self(), &a, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &obj))
        return -1;
    if (a > addr) return -1;
    return info.protection & 7;
}

/* The host protection a 16 KB page needs: the union of its guest pages. */
static int union_prot(uint64_t hpage_addr)
{
    int p = 0;
    bool any = false;
    for (uint64_t a = hpage_addr; a < hpage_addr + HPAGE; a += GPAGE) {
        uint8_t *s = gprot_slot(a, false);
        if (s && *s != PROT_UNSET) { p |= *s; any = true; }
    }
    if (!any) {
        int h = host_prot_of(hpage_addr);
        return h < 0 ? 0 : h;
    }
    if (p & PROT_EXEC) p |= PROT_READ;
    return p & (PROT_READ | PROT_WRITE);
}

/* ---------- the guest-owned address ranges ---------- */

/*
 * MAP_FIXED and friends may replace whatever is at an address.  The Intel
 * code may only do that to memory it owns (or to free space), never to our
 * own memory, Unicorn's, or the stack we run on.
 */
struct range { uint64_t start, end; };
static struct range *owned;
static size_t nowned, capowned;

static void owned_add(uint64_t start, uint64_t end)
{
    start = DOWN(start, GPAGE);
    end = UP(end, GPAGE);
    /* merge */
    size_t i = 0;
    while (i < nowned && owned[i].end < start) i++;
    size_t j = i;
    while (j < nowned && owned[j].start <= end) {
        if (owned[j].start < start) start = owned[j].start;
        if (owned[j].end > end) end = owned[j].end;
        j++;
    }
    if (j - i == 0) {
        if (nowned == capowned) {
            capowned = capowned ? capowned * 2 : 64;
            owned = realloc(owned, capowned * sizeof *owned);
            if (!owned) die("out of memory");
        }
        memmove(&owned[i + 1], &owned[i], (nowned - i) * sizeof *owned);
        nowned++;
    } else if (j - i > 1) {
        memmove(&owned[i + 1], &owned[j], (nowned - j) * sizeof *owned);
        nowned -= (j - i - 1);
    }
    owned[i].start = start;
    owned[i].end = end;
}

static void owned_remove(uint64_t start, uint64_t end)
{
    for (size_t i = 0; i < nowned; i++) {
        struct range r = owned[i];
        if (r.end <= start || r.start >= end) continue;
        if (r.start < start && r.end > end) {          /* split: cut first, or the add merges back into it */
            owned[i].end = start;
            owned_add(end, r.end);
            return;
        }
        if (r.start < start) owned[i].end = start;
        else if (r.end > end) owned[i].start = end;
        else {
            memmove(&owned[i], &owned[i + 1], (nowned - i - 1) * sizeof *owned);
            nowned--;
            i--;
        }
    }
}

static bool is_owned(uint64_t addr)
{
    for (size_t i = 0; i < nowned; i++)
        if (addr >= owned[i].start && addr < owned[i].end) return true;
    return false;
}

/* May the guest replace [start, end)?  Each host page must be the guest's or free. */
static bool may_replace(uint64_t start, uint64_t end)
{
    for (uint64_t a = DOWN(start, HPAGE); a < end; a += HPAGE) {
        if (is_owned(a < start ? start : a)) continue;
        mach_vm_address_t r = a;
        mach_vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj;
        if (mach_vm_region(mach_task_self(), &r, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &obj))
            continue;                     /* nothing above: free */
        if (r < a + HPAGE) return false;  /* something of ours is in this page */
        a = DOWN(r, HPAGE) - HPAGE;       /* skip the free gap */
    }
    return true;
}

/* ---------- Unicorn ---------- */

/*
 * Each Intel thread runs on its own host thread with its own Unicorn engine.
 * Only one runs Intel code at a time (a lock, like Python's), handed over at
 * system calls that may wait and every 10 ms otherwise, so Intel code's
 * atomic instructions stay atomic.
 */
struct tstate {
    uc_engine *uc_;
    bool running_, preempt, exiting, worker;
    struct range pending_[256];
    int npending_;
    uint64_t retry_addr_;
    uint64_t wq_self, wq_stack; bool bridged, br_done; uint64_t br_list, br_n;
    volatile long last_sc; volatile uint64_t last_a0, last_a1, last_rip; volatile bool in_host;             /* a pool thread's pthread and stack bottom */
    mach_port_t port;
    volatile uint32_t sigpend;          /* signals for this thread's Intel handlers, not yet delivered */
    struct { uint64_t uctx; uc_context *ctx; uint32_t mask; } sigframes[16];
    int nsigframes;
    uc_context *sigreturn_to;           /* set by sigreturn: the context to go back to */
    pthread_t pth;
    struct tstate *next;
};
static __thread struct tstate *ts;
static unsigned trace_thread(void) { return ts ? (unsigned)ts->port : 0; }
static struct tstate *all_threads;
static int nthreads = 1;
#define uc (ts->uc_)
/* Older Intel programs (not PIE, no rebase information) must sit at the address they were
   linked for, usually 0x100000000. An arm64 process can't map anything below its own page
   zero (4 GB, and we link ours at 8 GB), so the Intel program's copy lives elsewhere in our
   memory and Unicorn shows it to the Intel code at its own address: the "window".
   System calls that pass addresses in the window get them translated. */
static uint64_t win_lo, win_hi, win_host;
static inline bool in_win(uint64_t a) { return a >= win_lo && a < win_hi; }
static inline uint64_t xl(uint64_t a) { return in_win(a) ? a - win_lo + win_host : a; }
static inline bool in_win_host(uint64_t a) { return win_host && a >= win_host && a < win_host + (win_hi - win_lo); }
static inline uint64_t unxl(uint64_t a) { return in_win_host(a) ? a - win_host + win_lo : a; }
static uint8_t *commpage;               /* host buffer behind the Intel commpage */
#define COMMPAGE 0x00007fffffe00000ULL

/*
 * Forget what Unicorn knows about [start, end): its mappings and its
 * translated code.  Unicorn mustn't lose memory under code it is running, so
 * while it runs we only note the range and ask it to stop; the run loop in
 * main() forgets the noted ranges and carries on.
 */
#define running (ts->running_)
#define pending (ts->pending_)
#define npending (ts->npending_)

static void uc_forget_now(uint64_t start, uint64_t end);

static void queue_forget(struct tstate *t, uint64_t start, uint64_t end)
{
    if (t->npending_ == 256) {            /* too many: forget everything noted, merged */
        for (int i = 1; i < t->npending_; i++) {
            if (t->pending_[i].start < t->pending_[0].start) t->pending_[0].start = t->pending_[i].start;
            if (t->pending_[i].end > t->pending_[0].end) t->pending_[0].end = t->pending_[i].end;
        }
        t->npending_ = 1;
    }
    t->pending_[t->npending_].start = start;
    t->pending_[t->npending_].end = end;
    t->npending_++;
}

/* every thread's engine forgets; the others do it when they next hold the lock */
static void uc_forget(uint64_t start, uint64_t end)
{
    for (struct tstate *t = all_threads; t; t = t->next) {
        if (t != ts) { queue_forget(t, start, end); continue; }
        if (!running) { uc_forget_now(start, end); continue; }
        queue_forget(t, start, end);
        uc_emu_stop(uc);
    }
}

static void uc_forget_now(uint64_t start, uint64_t end)
{
    start = DOWN(start, GPAGE);
    end = UP(end, GPAGE);
    uint64_t f0 = stats ? stat_ns() : 0;
    if (stats) { st.forgets++; st.forget_pages += (end - start) / GPAGE; }
    uc_mem_region *regs;
    uint32_t n;
    if (uc_mem_regions(uc, &regs, &n) == UC_ERR_OK) {
        for (uint32_t i = 0; i < n; i++) {
            uint64_t s = regs[i].begin, e = regs[i].end + 1;
            if (e <= start || s >= end || s == COMMPAGE) continue;
            if (s < start) s = start;
            if (e > end) e = end;
            uc_mem_unmap(uc, s, e - s);
        }
        uc_free(regs);
    }
    uc_ctl_remove_cache(uc, start, end);
    if (stats) st.forget_ns += stat_ns() - f0;
}

/*
 * Intel code touched memory Unicorn hasn't been told about: if our address
 * space has something there, give Unicorn the same memory (the gap around the
 * address, up to the host region's ends), with the host's protection.
 */
static bool map_on_fault(uint64_t addr, int access)
{
    mach_vm_address_t a = DOWN(addr, GPAGE);
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj;
    if (mach_vm_region(mach_task_self(), &a, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &obj))
        return false;
    if (a > addr) return false;
    int p = info.protection;
    if (!(p & VM_PROT_READ)) return false;
    if ((access == UC_MEM_WRITE_UNMAPPED || access == UC_MEM_WRITE_PROT) && !(p & VM_PROT_WRITE)) return false;
    uint64_t start = a, end = a + size;
    /* clamp to the gap between Unicorn's neighbouring regions */
    uc_mem_region *regs;
    uint32_t n;
    if (uc_mem_regions(uc, &regs, &n) == UC_ERR_OK) {
        for (uint32_t i = 0; i < n; i++) {
            uint64_t s = regs[i].begin, e = regs[i].end + 1;
            if (e <= addr && e > start) start = e;
            if (s > addr && s < end) end = s;
        }
        uc_free(regs);
    }
    /* Keep regions small: to forget part of a region Unicorn unmaps and remaps all of it,
       flushing it page by page, so a 1 GB region made every small forget cost seconds. */
#define FAULT_CHUNK (2ULL << 20)
    if (start < DOWN(addr, FAULT_CHUNK)) start = DOWN(addr, FAULT_CHUNK);
    if (end > DOWN(addr, FAULT_CHUNK) + FAULT_CHUNK) end = DOWN(addr, FAULT_CHUNK) + FAULT_CHUNK;
    uint32_t up = UC_PROT_READ | UC_PROT_EXEC | ((p & VM_PROT_WRITE) ? UC_PROT_WRITE : 0);
    uc_err err = uc_mem_map_ptr(uc, start, end - start, up, (void *)start);
    if (stats) st.faultmaps++;
    if (err) {
        TRACE("map %#llx-%#llx for %#llx failed: %s\n", (unsigned long long)start,
              (unsigned long long)end, (unsigned long long)addr, uc_strerror(err));
        return false;
    }
    return true;
}

#define retry_addr (ts->retry_addr_)

static bool hook_fault(uc_engine *u, uc_mem_type type, uint64_t addr, int size, int64_t value, void *user)
{
    (void)u; (void)size; (void)value; (void)user;
    if (type == UC_MEM_WRITE_PROT || type == UC_MEM_READ_PROT || type == UC_MEM_FETCH_PROT) {
        /* the host's protection may have changed: if it now allows this, forget and retry */
        int hp = host_prot_of(addr);
        bool ok = hp > 0 && (type != UC_MEM_WRITE_PROT || (hp & PROT_WRITE));
        if (ok && retry_addr != addr) {
            retry_addr = addr;
            uc_forget(addr, addr + 1);
            return false;
        }
    } else if (map_on_fault(addr, type)) {
        return true;
    }
    uint64_t rip;
    uc_reg_read(uc, UC_X86_REG_RIP, &rip);
    mach_vm_address_t ra = addr; mach_vm_size_t rs = 0; vm_region_basic_info_data_64_t bi;
    mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t on;
    kern_return_t kr = mach_vm_region(mach_task_self(), &ra, &rs, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&bi, &cnt, &on);
    uint8_t *gs = gprot_slot(addr, false);
    fprintf(stderr, "hpv1-x86: bad memory access (%d) at %#llx from %#llx; host region %s%#llx-%#llx prot %d, "
            "Intel page prot %d, ours %d\n", type, (unsigned long long)addr, (unsigned long long)rip,
            kr ? "none, next " : "", (unsigned long long)ra, (unsigned long long)(ra + rs),
            kr ? -1 : bi.protection, gs ? *gs : -1, is_owned(addr));
    return false;
}

static uint64_t rd64(uint64_t addr) { return *(volatile uint64_t *)(uintptr_t)addr; }

/* ---------- loading Mach-O files ---------- */

struct image {
    uint64_t base;          /* where its __TEXT (mach header) is */
    uint64_t slide;
    uint64_t entry;         /* LC_UNIXTHREAD's rip, slid; 0 if none */
    uint32_t flags;
};

static void *read_x86_slice(const char *path, size_t *len)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0) die("%s: %s", path, strerror(errno));
    struct stat st;
    fstat(fd, &st);
    uint8_t *file = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (file == MAP_FAILED) die("%s: %s", path, strerror(errno));
    uint64_t off = 0, size = (uint64_t)st.st_size;
    uint32_t magic = *(uint32_t *)file;
    if (magic == FAT_CIGAM || magic == FAT_MAGIC) {
        struct fat_header *fh = (struct fat_header *)file;
        uint32_t n = OSSwapBigToHostInt32(fh->nfat_arch);
        struct fat_arch *fa = (struct fat_arch *)(fh + 1);
        bool found = false;
        for (uint32_t i = 0; i < n; i++) {
            if ((cpu_type_t)OSSwapBigToHostInt32((uint32_t)fa[i].cputype) == CPU_TYPE_X86_64) {
                off = OSSwapBigToHostInt32(fa[i].offset);
                size = OSSwapBigToHostInt32(fa[i].size);
                found = true;
                break;
            }
        }
        if (!found) die("%s has no Intel (x86_64) code", path);
    }
    struct mach_header_64 *mh = (struct mach_header_64 *)(file + off);
    if (mh->magic != MH_MAGIC_64 || mh->cputype != CPU_TYPE_X86_64)
        die("%s is not an Intel (x86_64) program", path);
    *len = size;
    return mh;
}

/* Our own binary sits at 0x180000000, so the 2 GB below it is the first free space the kernel
   hands out: a file mapping or Unicorn's code buffer would land exactly where older Intel
   programs must load.  Hold that range from the start; the Intel program is mapped over its
   part of it in one step, and the rest stays held. */
static mach_vm_address_t resv_lo, resv_hi;
static bool held_from_start;

/* The linker ignores -image_base for this arm64 program, so the kernel puts it at
   0x100000000 plus a random slide, often inside the window HP's programs need. HP's
   programs are small and load at its start, so what matters is the first HOLD_MIN bytes:
   hold the whole window if we can, else as much of it as lies below us; when even the
   first HOLD_MIN are taken, start ourselves again (same process, new slide), a few times. */
#define HOLD_MIN (64ULL << 20)
static bool hold_range(mach_vm_address_t lo, mach_vm_address_t hi)
{
    mach_vm_address_t a = lo;
    if (mach_vm_allocate(mach_task_self(), &a, hi - lo, VM_FLAGS_FIXED) != KERN_SUCCESS) return false;
    mach_vm_protect(mach_task_self(), a, hi - lo, true, VM_PROT_NONE);
    resv_lo = lo; resv_hi = hi; held_from_start = true;
    return true;
}
__attribute__((constructor(101))) static void hold_window(int argc, char **argv, char **envp, char **apple)
{
    const mach_vm_address_t lo = 0x100000000ULL;
    if (hold_range(lo, WINDOW_END)) { unsetenv("HPV1_X86_TRIES"); return; }
    /* the lowest thing in the window */
    mach_vm_address_t r = lo;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj;
    mach_vm_address_t first = WINDOW_END;
    if (mach_vm_region(mach_task_self(), &r, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &obj) == KERN_SUCCESS) {
        /* linked with a __PAGEZERO that covers the whole window (build.sh does): it is held
           for us from the start, nothing of ours can ever land there */
        if (r <= lo && r + size >= WINDOW_END && info.protection == VM_PROT_NONE && info.max_protection == VM_PROT_NONE) {
            resv_lo = lo; resv_hi = WINDOW_END; held_from_start = true;
            unsetenv("HPV1_X86_TRIES");
            return;
        }
        first = r < lo ? lo : r;
    }
    if (first >= lo + HOLD_MIN && hold_range(lo, first < WINDOW_END ? first : WINDOW_END)) {
        unsetenv("HPV1_X86_TRIES");
        return;
    }
    const char *t = getenv("HPV1_X86_TRIES");
    int tries = t ? atoi(t) : 0;
    char self[PATH_MAX];
    uint32_t n = sizeof self;
    if (tries >= 12 || _NSGetExecutablePath(self, &n) != 0) { unsetenv("HPV1_X86_TRIES"); return; }
    char buf[16];
    snprintf(buf, sizeof buf, "%d", tries + 1);
    setenv("HPV1_X86_TRIES", buf, 1);
    execv(self, argv);
    unsetenv("HPV1_X86_TRIES");     /* exec failed: carry on, load_image says what is in the way */
}

static struct image load_image(const char *path, bool main_exe)
{
    size_t len;
    uint8_t *file = read_x86_slice(path, &len);
    struct mach_header_64 *mh = (struct mach_header_64 *)file;
    uint64_t lo = UINT64_MAX, hi = 0;
    struct load_command *lc = (struct load_command *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (struct load_command *)((uint8_t *)lc + lc->cmdsize)) {
        if (lc->cmd != LC_SEGMENT_64) continue;
        struct segment_command_64 *sg = (struct segment_command_64 *)lc;
        if (sg->initprot == 0 && sg->maxprot == 0 && sg->filesize == 0) continue;   /* __PAGEZERO */
        if (sg->vmaddr < lo) lo = sg->vmaddr;
        if (sg->vmaddr + sg->vmsize > hi) hi = sg->vmaddr + sg->vmsize;
    }
    if (lo == UINT64_MAX) die("%s has no segments", path);
    uint64_t size = UP(hi - lo, HPAGE);
    mach_vm_address_t at = lo;
    kern_return_t kr = KERN_FAILURE;
    bool pie = !main_exe || (mh->flags & MH_PIE);
    /* inside the range held since startup: replace that part in one step, so no other thread
       of ours can take the addresses in between */
    bool in_resv = resv_hi && lo >= resv_lo && lo + size <= resv_hi;
    if (main_exe && lo % HPAGE == 0)
        kr = mach_vm_allocate(mach_task_self(), &at, size, VM_FLAGS_FIXED | (in_resv ? VM_FLAGS_OVERWRITE : 0));
    if (kr != KERN_SUCCESS) {
        if (!pie) {
            /* Older programs (not PIE) were linked to load at 0x100000000, which an arm64
               process can't use (the kernel keeps the low 4 GB for itself). x86_64 code only
               reaches its own data RIP-relative, so the image can move as long as the linker
               left rebase information for the pointers in its data; dyld applies it once it
               sees the image is not where it was linked. */
            bool fixups = false;
            struct load_command *c = (struct load_command *)(mh + 1);
            for (uint32_t i = 0; i < mh->ncmds; i++, c = (struct load_command *)((uint8_t *)c + c->cmdsize)) {
                if ((c->cmd == LC_DYLD_INFO || c->cmd == LC_DYLD_INFO_ONLY) &&
                    ((struct dyld_info_command *)c)->rebase_size)
                    fixups = true;
                if (c->cmd == LC_DYLD_CHAINED_FIXUPS) fixups = true;
            }
            if (!fixups) {
                if (lo % GPAGE || hi > WINDOW_END)
                    die("%s must load at %#llx-%#llx, which this Mac reserves for itself", path,
                        (unsigned long long)lo, (unsigned long long)hi);
                mach_vm_address_t r = lo; mach_vm_size_t rs; vm_region_basic_info_data_64_t bi;
                mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t on;
                if (!(resv_hi && lo >= resv_lo && hi <= resv_hi) &&
                    mach_vm_region(mach_task_self(), &r, &rs, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&bi, &cnt, &on) == KERN_SUCCESS && r < hi) {
                    vm_region_extended_info_data_t xi; mach_vm_address_t xr = r; mach_vm_size_t xs;
                    mach_msg_type_number_t xc = VM_REGION_EXTENDED_INFO_COUNT;
                    unsigned tag = mach_vm_region(mach_task_self(), &xr, &xs, VM_REGION_EXTENDED_INFO, (vm_region_info_t)&xi, &xc, &on) ? 0 : xi.user_tag;
                    char fn[PATH_MAX] = "";
                    proc_regionfilename(getpid(), r, fn, sizeof fn);
                    die("%s must load at %#llx, where this process already has memory (%#llx-%#llx, protection %d, tag %u, %s; held from start: %s)",
                        path, (unsigned long long)lo, (unsigned long long)r, (unsigned long long)(r + rs), bi.protection, tag,
                        fn[0] ? fn : "no file", held_from_start ? "yes" : "no");
                }
                /* where the kernel would let us have those addresses, hold them, so nothing of
                   ours or of the Intel program's lands where the Intel code sees its window */
                for (uint64_t p = DOWN(lo, HPAGE); p < hi; p += HPAGE) {
                    mach_vm_address_t h = p;
                    if (mach_vm_allocate(mach_task_self(), &h, HPAGE, VM_FLAGS_FIXED) == KERN_SUCCESS)
                        mach_vm_protect(mach_task_self(), h, HPAGE, true, VM_PROT_NONE);
                }
                at = 0;
                if (mach_vm_allocate(mach_task_self(), &at, size, VM_FLAGS_ANYWHERE)) die("no memory for %s", path);
                win_lo = lo; win_hi = lo + size; win_host = at;
                owned_add(at, at + size);
                gprot_set(at, size, PROT_READ | PROT_WRITE);
                uc_err ue = uc_mem_map_ptr(uc, lo, size, UC_PROT_ALL, (void *)(uintptr_t)at);
                if (ue) die("Unicorn can't show %s at %#llx: %s", path, (unsigned long long)lo, uc_strerror(ue));
                struct image im = { .base = lo, .slide = 0, .flags = mh->flags };
                lc = (struct load_command *)(mh + 1);
                for (uint32_t i = 0; i < mh->ncmds; i++, lc = (struct load_command *)((uint8_t *)lc + lc->cmdsize)) {
                    if (lc->cmd == LC_SEGMENT_64) {
                        struct segment_command_64 *sg = (struct segment_command_64 *)lc;
                        if (sg->initprot == 0 && sg->maxprot == 0 && sg->filesize == 0) continue;
                        if (sg->fileoff + sg->filesize > len) die("%s is truncated", path);
                        memcpy((void *)(uintptr_t)xl(sg->vmaddr), file + sg->fileoff, sg->filesize);
                    } else if (lc->cmd == LC_UNIXTHREAD && ((uint32_t *)(lc + 1))[0] == 4) {
                        im.entry = ((uint64_t *)((uint32_t *)(lc + 1) + 2))[16];
                    }
                }
                TRACE("%s is not relocatable: shown to the Intel code at %#llx-%#llx, kept at %#llx\n",
                      path, (unsigned long long)lo, (unsigned long long)win_hi, (unsigned long long)at);
                return im;
            }
            TRACE("%s is not PIE; moving it away from %#llx and letting dyld rebase it\n",
                  path, (unsigned long long)lo);
        }
        at = 0;
        kr = mach_vm_allocate(mach_task_self(), &at, size, VM_FLAGS_ANYWHERE);
        if (kr) die("no memory for %s", path);
    }
    struct image im = { .base = at, .slide = at - lo, .flags = mh->flags };
    owned_add(at, at + size);
    lc = (struct load_command *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (struct load_command *)((uint8_t *)lc + lc->cmdsize)) {
        if (lc->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *sg = (struct segment_command_64 *)lc;
            if (sg->initprot == 0 && sg->maxprot == 0 && sg->filesize == 0) continue;
            if (sg->fileoff + sg->filesize > len) die("%s is truncated", path);
            memcpy((void *)(uintptr_t)(sg->vmaddr + im.slide), file + sg->fileoff, sg->filesize);
            gprot_set(sg->vmaddr + im.slide, sg->vmsize, sg->initprot);
        } else if (lc->cmd == LC_UNIXTHREAD) {
            uint32_t *t = (uint32_t *)(lc + 1);
            if (t[0] == 4 /* x86_THREAD_STATE64 */) {
                uint64_t *regs = (uint64_t *)(t + 2);
                im.entry = regs[16] + im.slide;      /* rip */
            }
        }
    }
    for (uint64_t a = at; a < at + size; a += HPAGE)
        mprotect((void *)(uintptr_t)a, HPAGE, union_prot(a));
    TRACE("loaded %s at %#llx (slide %#llx%s)\n", path, (unsigned long long)at,
          (unsigned long long)im.slide, (mh->flags & MH_PIE) ? ", PIE" : "");
    return im;
}

/* ---------- the commpage ---------- */

static uint64_t ticks_to_ns(uint64_t t);
static void make_commpage(void)
{
    if (posix_memalign((void **)&commpage, HPAGE, HPAGE)) die("out of memory");
    memset(commpage, 0, HPAGE);
    memcpy(commpage, "commpage 64-bit", 16);
    int ncpu = emu_ncpu;
    size_t sz;
    uint64_t caps = 0x1 | 0x2 | 0x4 | 0x8 | 0x20 | 0x80 | 0x100 | 0x200 | 0x400 | 0x800 |
                    ((uint64_t)ncpu << 16) | (ncpu == 1 ? 0x8000 : 0);     /* kUP: spin locks yield at once */
    *(uint64_t *)(commpage + 0x010) = caps;
    *(uint16_t *)(commpage + 0x01e) = 14;
    *(uint32_t *)(commpage + 0x020) = (uint32_t)caps;
    *(uint8_t *)(commpage + 0x022) = (uint8_t)ncpu;
    *(uint16_t *)(commpage + 0x026) = 64;
    *(uint8_t *)(commpage + 0x034) = (uint8_t)ncpu;
    *(uint8_t *)(commpage + 0x035) = (uint8_t)ncpu;
    *(uint8_t *)(commpage + 0x036) = (uint8_t)ncpu;
    *(uint8_t *)(commpage + 0x037) = 1;
    uint64_t mem = 0;
    sz = sizeof mem;
    sysctlbyname("hw.memsize", &mem, &sz, NULL, 0);
    *(uint64_t *)(commpage + 0x038) = mem;
    *(uint32_t *)(commpage + 0x040) = 0x6b5a4cd2;     /* CPUFAMILY_INTEL_NEHALEM */
    *(uint8_t *)(commpage + 0x04d) = 12;              /* kernel page shift: 4 KB */
    *(uint8_t *)(commpage + 0x04e) = 12;              /* user page shift: 4 KB */
    /* nanotime: ns = ((tsc - 0) << 1) * 0x80000000 >> 32 = tsc; our rdtsc returns ns */
    *(uint64_t *)(commpage + 0x050) = 0;
    *(uint32_t *)(commpage + 0x058) = 0x80000000u;
    *(uint32_t *)(commpage + 0x05c) = 1;
    *(uint64_t *)(commpage + 0x060) = 0;
    *(uint32_t *)(commpage + 0x068) = 1;
    /* mach_continuous_time() = mach_absolute_time() + this (in Intel Mach time, ns): the Mac's own
       offset, so a NOTE_MACH_CONTINUOUS_TIME timer deadline means the same to the kernel (left at
       0 it was in the past by the time asleep, and dispatch timers fired over and over) */
    *(uint64_t *)(commpage + 0x0c0) = ticks_to_ns(mach_continuous_time() - mach_absolute_time());
    /* gettimeofday's commpage data stays 0: libc then asks the kernel */
    uc_err err = uc_mem_map_ptr(uc, COMMPAGE, HPAGE, UC_PROT_READ | UC_PROT_EXEC, commpage);
    if (err) die("cannot map the commpage: %s", uc_strerror(err));
}

static void hook_syscall(uc_engine *u, void *user);
static uint32_t hook_rdtsc(uc_engine *u, void *user);

/* a Unicorn engine for the current thread, seeing the same memory as the others */
static void new_engine(void)
{
    uc_err err = uc_open(UC_ARCH_X86, UC_MODE_64, &ts->uc_);
    if (err) die("Unicorn: %s", uc_strerror(err));
    uc_ctl_set_cpu_model(uc, UC_CPU_X86_NEHALEM);
    /* Nehalem has no XSAVE, so Unicorn leaves SSE switched off; switch it on as macOS does */
    uint64_t cr4;
    uc_reg_read(uc, UC_X86_REG_CR4, &cr4);
    cr4 |= (1 << 9) | (1 << 10);                /* OSFXSR, OSXMMEXCPT */
    uc_reg_write(uc, UC_X86_REG_CR4, &cr4);
    if (commpage && (err = uc_mem_map_ptr(uc, COMMPAGE, HPAGE, UC_PROT_READ | UC_PROT_EXEC, commpage)))
        die("cannot map the commpage: %s", uc_strerror(err));
    if (win_host && (err = uc_mem_map_ptr(uc, win_lo, win_hi - win_lo, UC_PROT_ALL, (void *)(uintptr_t)win_host)))
        die("cannot map the program's window: %s", uc_strerror(err));
    uc_hook h1, h2, h3;
    uc_hook_add(uc, &h1, UC_HOOK_INSN, (void *)hook_syscall, NULL, 1, 0, UC_X86_INS_SYSCALL);
    uc_hook_add(uc, &h2, UC_HOOK_INSN, (void *)hook_rdtsc, NULL, 1, 0, UC_X86_INS_RDTSC);
    uc_hook_add(uc, &h3, UC_HOOK_MEM_INVALID, (void *)hook_fault, NULL, 1, 0);
    ts->retry_addr_ = 1;
}

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

/* Intel code counts Mach time in ns (we say so in mach_timebase_info and in the commpage);
   this kernel counts in its own ticks (24 MHz here). Times the Intel code hands the kernel
   in Mach units are turned into ticks, or a 15 s timeout would wait about ten minutes. */
static mach_timebase_info_data_t host_tb;
static uint64_t ns_to_ticks(uint64_t ns)
{
    if (!host_tb.denom) mach_timebase_info(&host_tb);
    if (host_tb.numer == host_tb.denom || ns >= (1ULL << 62)) return ns;      /* "forever" stays forever */
    return (uint64_t)(((__uint128_t)ns * host_tb.denom + host_tb.numer / 2) / host_tb.numer);
}
static uint64_t ticks_to_ns(uint64_t t)
{
    if (!host_tb.denom) mach_timebase_info(&host_tb);
    if (host_tb.numer == host_tb.denom || t >= (1ULL << 62) / 64) return t;
    return (uint64_t)(((__uint128_t)t * host_tb.numer) / host_tb.denom);
}

#define EVFILT_TIMER_ (-7)
#define NOTE_MACHTIME_ 0x100
#define NOTE_LEEWAY_ 0x10
/* kevent, kevent64, kevent_qos, kevent_id: a copy of the change list with Mach-time timers
   in ticks. Returns the copy (to free after the call) or NULL when nothing needed changing. */
static void *kevent_times(long num, uint64_t *a)
{
    int n = (int)a[2];
    if (!a[1] || n <= 0) return NULL;
    size_t sz = num == 363 ? 32 : num == 369 ? 48 : 72;
    size_t ofilter = 8, offlags = num == 374 || num == 375 ? 24 : 12, odata = num == 374 || num == 375 ? 32 : 16;
    size_t oleeway = num == 369 ? 40 : num == 363 ? 0 : 48;     /* ext[1] */
    uint8_t *src = (uint8_t *)(uintptr_t)a[1], *copy = NULL;
    for (int i = 0; i < n; i++) {
        uint8_t *e = src + i * sz;
        if (*(int16_t *)(e + ofilter) != EVFILT_TIMER_) continue;
        uint32_t ff = *(uint32_t *)(e + offlags);
        if (!(ff & NOTE_MACHTIME_)) continue;
        if (!copy) { copy = malloc(n * sz); memcpy(copy, src, n * sz); }
        uint8_t *c = copy + i * sz;
        *(uint64_t *)(c + odata) = ns_to_ticks(*(uint64_t *)(e + odata));
        if (oleeway && (ff & NOTE_LEEWAY_)) *(uint64_t *)(c + oleeway) = ns_to_ticks(*(uint64_t *)(e + oleeway));
    }
    if (copy) a[1] = (uint64_t)(uintptr_t)copy;
    return copy;
}

/* Memory a received Mach message brings out of line is mapped by the kernel; it belongs to
   the Intel program, which frees it later (MIG, XPC, Security), so it must count as its own. */
static void own_ool(uint64_t addr, uint64_t size)
{
    if (!addr || !size) return;
    uint64_t lo = DOWN(addr, HPAGE), hi = UP(addr + size, HPAGE);
    owned_add(lo, hi);
    gprot_set(lo, hi - lo, PROT_READ | PROT_WRITE);
    uc_forget(lo, hi);
}
static void note_ool(uint64_t msg)
{
    if (!msg) return;
    const uint32_t *h = (const uint32_t *)(uintptr_t)msg;
    if (!(h[0] & 0x80000000u)) return;                  /* MACH_MSGH_BITS_COMPLEX */
    uint32_t n = h[6], size = h[1];
    if (size < 28 || size > (64u << 20)) return;
    const uint8_t *d = (const uint8_t *)(h + 7), *end = (const uint8_t *)h + size;
    for (uint32_t i = 0; i < n && d + 12 <= end; i++) {
        uint8_t type = d[11];
        if (type == 0) { d += 12; continue; }           /* a port */
        if (d + 16 > end) break;
        uint64_t addr; memcpy(&addr, d, 8);
        uint32_t len; memcpy(&len, d + 12, 4);
        if (type == 1 || type == 3) own_ool(addr, len);             /* memory */
        else if (type == 2) own_ool(addr, (uint64_t)len * 4);        /* an array of ports */
        d += 16;
    }
}
/* messages a kevent call or the kernel's thread pool received (EVFILT_MACHPORT, ext[0]) */
static void note_kevent_ool(const uint8_t *ev, int n, size_t sz, size_t ofilter, size_t oext0)
{
    for (int i = 0; i < n; i++) {
        const uint8_t *e = ev + (size_t)i * sz;
        if (*(const int16_t *)(e + ofilter) != -8) continue;
        uint64_t m; memcpy(&m, e + oext0, 8);
        if (m) note_ool(m);
    }
}

/* ---------- the lock: one Intel thread at a time ---------- */

static pthread_mutex_t gil_m = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gil_c = PTHREAD_COND_INITIALIZER;
static uint64_t gil_next, gil_serving, gil_since;
static int gil_waiting;
static struct tstate *gil_holder;

static void gil_lock(void)
{
    uint64_t gw0 = stats ? stat_ns() : 0;
    pthread_mutex_lock(&gil_m);
    uint64_t t = gil_next++;
    gil_waiting++;
    while (t != gil_serving) pthread_cond_wait(&gil_c, &gil_m);
    gil_waiting--;
    gil_holder = ts;
    gil_since = now_ns();
    pthread_mutex_unlock(&gil_m);
    if (stats) st.gilwait_ns += stat_ns() - gw0;
    if (ts->npending_ && ts->running_) uc_emu_stop(ts->uc_);   /* another thread changed memory */
}

static void gil_unlock(void)
{
    pthread_mutex_lock(&gil_m);
    gil_holder = NULL;
    gil_serving++;
    pthread_cond_broadcast(&gil_c);
    pthread_mutex_unlock(&gil_m);
}

/* stop a thread that has held the lock for 10 ms while others wait */
static void *watchdog(void *arg)
{
    (void)arg;
    sigset_t all;                       /* signals are for the threads that run Intel code */
    sigfillset(&all);
    pthread_sigmask(SIG_BLOCK, &all, NULL);
    for (;;) {
        usleep(5000);
        pthread_mutex_lock(&gil_m);
        if (gil_waiting && gil_holder && now_ns() - gil_since > 10000000 && !gil_holder->preempt) {
            gil_holder->preempt = true;
            uc_emu_stop(gil_holder->uc_);
        }
        pthread_mutex_unlock(&gil_m);
    }
    return NULL;
}

static uint32_t hook_rdtsc(uc_engine *u, void *user)
{
    (void)user;
    uint64_t t = now_ns();
    uint64_t rax = (uint32_t)t, rdx = t >> 32;
    uc_reg_write(u, UC_X86_REG_RAX, &rax);
    uc_reg_write(u, UC_X86_REG_RDX, &rdx);
    return 1;   /* skip Unicorn's own rdtsc */
}

/* ---------- system calls ---------- */

struct hostret { uint64_t x0, x1; bool err; };

/* A BSD system call (num > 0) or a Mach trap (num < 0), straight to the kernel. */
static struct hostret host_call(long num, const uint64_t a[8])
{
    if (ts) { ts->last_sc = num; ts->last_a0 = a[0]; ts->last_a1 = a[1]; ts->in_host = true; }
    uint64_t hc0 = stats ? stat_ns() : 0;
    register uint64_t x0 __asm__("x0") = a[0];
    register uint64_t x1 __asm__("x1") = a[1];
    register uint64_t x2 __asm__("x2") = a[2];
    register uint64_t x3 __asm__("x3") = a[3];
    register uint64_t x4 __asm__("x4") = a[4];
    register uint64_t x5 __asm__("x5") = a[5];
    register uint64_t x6 __asm__("x6") = a[6];
    register uint64_t x7 __asm__("x7") = a[7];
    register long x16 __asm__("x16") = num;
    uint64_t carry;
    __asm__ volatile("svc #0x80\n\tcset %[c], cs"
                     : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3), "+r"(x4), "+r"(x5), "+r"(x6), "+r"(x7),
                       "+r"(x16), [c] "=r"(carry)
                     :
                     : "memory", "cc", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x17");
    struct hostret r = { x0, x1, num > 0 && carry };
    if (ts) ts->in_host = false;
    if (stats) { st.host_ns += stat_ns() - hc0; st.syscalls++; }
    return r;
}

/* argv or envp for the kernel: the strings may sit in the window (an old program's constants) */
static uint64_t *xl_vec(uint64_t v)
{
    if (!v) return NULL;
    const uint64_t *g = (const uint64_t *)(uintptr_t)v;
    size_t n = 0;
    while (g[n]) n++;
    uint64_t *h = calloc(n + 1, sizeof *h);
    if (!h) return NULL;
    for (size_t i = 0; i < n; i++) h[i] = xl(g[i]);
    return h;
}

#ifndef EBADARCH
#define EBADARCH 86
#endif

/* Intel processes' system call classes (rax >> 24) */
#define SC_MACH 1
#define SC_UNIX 2
#define SC_MDEP 3

static struct { uint64_t threadstart, wqthread, pthsize; uint32_t tsd_offset, mts_offset; } pthread_reg;

struct sig { uint64_t handler, tramp, mask, flags; };
static struct sig sigs[32];
static struct { int code, pid, uid; uint64_t addr; } siginfo_last[32];
static struct tstate *main_ts;
static void on_guest_signal(int s, siginfo_t *si, void *ctx);
static void set_host_signal(int s);
static char guest_exe[PATH_MAX];       /* the Intel program, as the kernel would name it */

static void run_guest(uint64_t pc);
static void dump_state(const char *why);
static void on_alarm(int sig);

/* rsp for entering a thread at an entry point that starts "push rbp; mov rbp,rsp;
   sub rsp,N; call ...": what makes the call's target see the stack as after a call */
static uint64_t entry_rsp(uint64_t entry, uint64_t top)
{
    const uint8_t *c = (const uint8_t *)(uintptr_t)entry;
    uint64_t sp = top & ~15ULL;
    if (c[0] == 0x55 && c[1] == 0x48 && c[2] == 0x89 && c[3] == 0xe5 && c[4] == 0x48 && c[5] == 0x83 && c[6] == 0xec) {
        if ((sp - 8 - c[7] - 8) % 16 != 8) sp -= 8;
    }
    return sp;
}

static void enter_thread(uint64_t rip, uint64_t rdi, uint64_t rsi, uint64_t rdx, uint64_t rcx,
                         uint64_t r8, uint64_t r9, uint64_t rsp, uint64_t gs)
{
    uc_reg_write(uc, UC_X86_REG_RIP, &rip);
    uc_reg_write(uc, UC_X86_REG_RDI, &rdi);
    uc_reg_write(uc, UC_X86_REG_RSI, &rsi);
    uc_reg_write(uc, UC_X86_REG_RDX, &rdx);
    uc_reg_write(uc, UC_X86_REG_RCX, &rcx);
    uc_reg_write(uc, UC_X86_REG_R8, &r8);
    uc_reg_write(uc, UC_X86_REG_R9, &r9);
    uc_reg_write(uc, UC_X86_REG_RSP, &rsp);
    uc_reg_write(uc, UC_X86_REG_GS_BASE, &gs);
}

static pthread_attr_t *host_thread_attr(pthread_attr_t *at)
{
    pthread_attr_init(at);
    pthread_attr_setdetachstate(at, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(at, 8 << 20);
    return at;
}

static bool watchdog_started;
static void start_watchdog(void)
{
    bool started = watchdog_started;
    watchdog_started = true;
    if (started) return;
    pthread_t w; pthread_attr_t at;
    if (pthread_create(&w, host_thread_attr(&at), watchdog, NULL)) die("cannot start a thread");
}

static void register_thread(void)       /* with the lock held */
{
    ts->next = all_threads;
    all_threads = ts;
}

static void unregister_thread(void)     /* with the lock held */
{
    for (struct tstate **pp = &all_threads; *pp; pp = &(*pp)->next)
        if (*pp == ts) { *pp = ts->next; break; }
    nthreads--;
}

/* --- pthread_create: bsdthread_create(func, arg, stack, pthread, flags) --- */

struct newthread {
    uint64_t func, arg, stack, self, flags;
    mach_port_t port;
    pthread_mutex_t m; pthread_cond_t c; bool ready;
};

static void *bsdthread_main(void *p)
{
    struct newthread *nt = p;
    ts = calloc(1, sizeof *ts);
    ts->port = mach_thread_self();
    uint64_t func = nt->func, arg = nt->arg, stack = nt->stack, self = nt->self, flags = nt->flags;
    pthread_mutex_lock(&nt->m);
    nt->port = ts->port;
    nt->ready = true;
    pthread_cond_signal(&nt->c);
    pthread_mutex_unlock(&nt->m);       /* nt is gone after this */
    gil_lock();
    /* the kernel puts the thread's port in its pthread_t before the thread runs;
       _pthread_start checks it there */
    if (pthread_reg.mts_offset)
        *(uint32_t *)(uintptr_t)(self + pthread_reg.tsd_offset + pthread_reg.mts_offset) = ts->port;
    register_thread();
    new_engine();
    /* the kernel tells libpthread it set the thread's TSD base (we do, through GS);
       _pthread_start crashes on purpose without PTHREAD_START_TSD_BASE_SET */
    enter_thread(pthread_reg.threadstart, self, ts->port, func, arg, stack, flags | 0x10000000,
                 entry_rsp(pthread_reg.threadstart, stack), self + pthread_reg.tsd_offset);
    TRACE("thread %#x starts\n", ts->port);
    run_guest(pthread_reg.threadstart);
    return NULL;
}

static int64_t emu_bsdthread_create(const uint64_t *a)
{
    if (!(a[4] & 0x01000000)) return -ENOTSUP;     /* PTHREAD_START_CUSTOM: the program made the stack */
    struct newthread nt = { .func = a[0], .arg = a[1], .stack = a[2], .self = a[3], .flags = a[4] };
    pthread_mutex_init(&nt.m, NULL);
    pthread_cond_init(&nt.c, NULL);
    pthread_t h; pthread_attr_t at;
    nthreads++;
    if (pthread_create(&h, host_thread_attr(&at), bsdthread_main, &nt)) { nthreads--; return -EAGAIN; }
    pthread_mutex_lock(&nt.m);
    while (!nt.ready) pthread_cond_wait(&nt.c, &nt.m);
    pthread_mutex_unlock(&nt.m);
    /* (the offset counts from the TSD, like the kernel's) */
    if (pthread_reg.mts_offset)
        *(uint32_t *)(uintptr_t)(a[3] + pthread_reg.tsd_offset + pthread_reg.mts_offset) = nt.port;
    start_watchdog();
    return (int64_t)a[3];
}

/* --- libdispatch's thread pool: workq_kernreturn(QUEUE_REQTHREADS) and friends --- */

#define WQ_STACK (512 << 10)
static pthread_mutex_t wq_m = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t wq_c = PTHREAD_COND_INITIALIZER;
static uint64_t wq_queue[1024];
static int wq_head, wq_count, wq_idle, wq_starting, wq_threads;

static uint32_t wq_flags(uint64_t prio)
{
    uint32_t qos = (uint32_t)__builtin_ffsll((long long)((prio >> 8) & 0x3fff));
    if (!qos) qos = 4;
    uint32_t f = 0x00040000 | 0x00200000 | 0x00004000 | qos;  /* NEWSPI, TSD_BASE_SET, PRIO_QOS, the QoS */
    if (prio & 0x80000000) f |= 0x00010000;         /* OVERCOMMIT */
    return f;
}

/* wait (without the lock) for work; returns the request's priority */
static uint64_t wq_wait(void)
{
    ts->last_sc = 0; ts->in_host = true;
    pthread_mutex_lock(&wq_m);
    wq_idle++;
    while (wq_count == 0) pthread_cond_wait(&wq_c, &wq_m);
    wq_idle--;
    uint64_t prio = wq_queue[wq_head];
    wq_head = (wq_head + 1) % 1024;
    wq_count--;
    pthread_mutex_unlock(&wq_m);
    ts->in_host = false;
    return prio;
}

static void *wq_main(void *p)
{
    (void)p;
    ts = calloc(1, sizeof *ts);
    ts->port = mach_thread_self();
    ts->worker = true;
    pthread_mutex_lock(&wq_m);
    wq_starting--;
    pthread_mutex_unlock(&wq_m);
    uint64_t prio = wq_wait();
    gil_lock();
    register_thread();
    new_engine();
    /* the kernel's layout: guard page, stack, then the pthread structure */
    mach_vm_address_t base = 0;
    mach_vm_size_t size = UP(GPAGE + WQ_STACK + pthread_reg.pthsize, HPAGE);
    if (mach_vm_allocate(mach_task_self(), &base, size, VM_FLAGS_ANYWHERE)) die("no memory for a thread");
    owned_add(base, base + size);
    gprot_set(base, size, PROT_READ | PROT_WRITE);
    gprot_set(base, GPAGE, PROT_NONE);
    ts->wq_stack = base + GPAGE;
    ts->wq_self = base + GPAGE + WQ_STACK;
    enter_thread(pthread_reg.wqthread, ts->wq_self, ts->port, ts->wq_stack, 0, wq_flags(prio), 0,
                 entry_rsp(pthread_reg.wqthread, ts->wq_self), ts->wq_self + pthread_reg.tsd_offset);
    TRACE("pool thread %#x starts\n", ts->port);
    run_guest(pthread_reg.wqthread);
    return NULL;
}

/* The kernel's thread pool for kevents and workloops (kevent_qos on kqueue -1, kevent_id). Those calls go
   to the kernel as they are; the kernel then runs our own (arm64) pool threads, with the events on their
   stacks. Each such thread gets an Intel thread of its own (an engine, a stack, a pthread structure) and runs
   the Intel libpthread's pool entry with the events; the changes it hands back go back to the kernel. */
struct kevent_qos_h { uint64_t ident; int16_t filter; uint16_t flags; int32_t qos; uint64_t udata;
                      uint32_t fflags, xflags; int64_t data; uint64_t ext[4]; };
#define KQ_LIST_LEN 16
extern int _pthread_workqueue_init_with_workloop(void (*)(uint64_t), void (*)(void **, int *),
                                                 void (*)(uint64_t *, void **, int *), int, int);

static uint64_t host_thread_priority(void)
{
    uint64_t tsd;
    __asm__ volatile("mrs %0, tpidrro_el0" : "=r"(tsd));
    tsd &= ~7ULL;
    return tsd ? ((uint64_t *)(uintptr_t)tsd)[4] : 0;       /* _PTHREAD_TSD_SLOT_PTHREAD_QOS_CLASS */
}

static void bridge_upcall(uint64_t *wlid, void **events, int *nevents)
{
    uint64_t pp = host_thread_priority();
    uint32_t flags;
    if (pp & 0x02000000) flags = 0x00040000 | 0x00200000 | 0x00100000;     /* the event manager */
    else flags = wq_flags(pp);
    flags |= 0x00080000;                                                     /* KEVENT */
    if (wlid) flags |= 0x00400000;                                           /* WORKLOOP */
    bool reuse = ts != NULL;
    if (!reuse) {
        ts = calloc(1, sizeof *ts);
        ts->port = mach_thread_self();
        ts->worker = ts->bridged = true;
        __atomic_add_fetch(&nthreads, 1, __ATOMIC_SEQ_CST);
        gil_lock();
        register_thread();
        new_engine();
        mach_vm_address_t base = 0;
        mach_vm_size_t size = UP(GPAGE + WQ_STACK + pthread_reg.pthsize, HPAGE);
        if (mach_vm_allocate(mach_task_self(), &base, size, VM_FLAGS_ANYWHERE)) die("no memory for a thread");
        owned_add(base, base + size);
        gprot_set(base, size, PROT_READ | PROT_WRITE);
        gprot_set(base, GPAGE, PROT_NONE);
        ts->wq_stack = base + GPAGE;
        ts->wq_self = base + GPAGE + WQ_STACK;
        start_watchdog();
        TRACE("kernel pool thread %#x joins\n", ts->port);
    } else {
        flags |= 0x00020000;                                                 /* REUSE */
        gil_lock();
    }
    int n = *nevents;
    if (n < 0) n = 0;
    if (n > KQ_LIST_LEN) n = KQ_LIST_LEN;
    uint64_t list = (ts->wq_self - KQ_LIST_LEN * sizeof(struct kevent_qos_h)) & ~15ULL;
    if (n) memcpy((void *)(uintptr_t)list, *events, n * sizeof(struct kevent_qos_h));
    if (n) note_kevent_ool((const uint8_t *)(uintptr_t)list, n, sizeof(struct kevent_qos_h), 8, 40);
    if (wlid) *(uint64_t *)(uintptr_t)(list - 8) = *wlid;
    uint64_t top = list - 64;
    TRACE("kernel pool thread %#x: %d events%s, flags %#x\n", ts->port, n, wlid ? " (workloop)" : "", flags);
    for (int i = 0; i < n && trace; i++) {
        const struct kevent_qos_h *ev = (const struct kevent_qos_h *)(uintptr_t)list + i;
        TRACE("  event %d: ident %#llx filter %d flags %#x fflags %#x data %lld\n", i, (unsigned long long)ev->ident,
              ev->filter, ev->flags, ev->fflags, (long long)ev->data);
    }
    enter_thread(pthread_reg.wqthread, ts->wq_self, ts->port, ts->wq_stack, list, flags, (uint64_t)n,
                 entry_rsp(pthread_reg.wqthread, top), ts->wq_self + pthread_reg.tsd_offset);
    run_guest(pthread_reg.wqthread);
    int m = (int)ts->br_n;
    if (m < 0) m = 0;
    if (m > KQ_LIST_LEN) m = KQ_LIST_LEN;
    if (m) memmove(*events, (void *)(uintptr_t)ts->br_list, m * sizeof(struct kevent_qos_h));
    /* changes handed back this way skip kevent_times: Mach-time timers to ticks here too
       (a dispatch timer re-armed from a workloop thread would otherwise wait 41 times too long) */
    struct kevent_qos_h *ch = (struct kevent_qos_h *)*events;
    for (int i = 0; i < m && trace; i++)
        TRACE("  change %d: ident %#llx filter %d flags %#x fflags %#x data %lld ext1 %llu\n", i,
              (unsigned long long)ch[i].ident, ch[i].filter, ch[i].flags, ch[i].fflags, (long long)ch[i].data,
              (unsigned long long)ch[i].ext[1]);
    for (int i = 0; i < m; i++) {
        if (ch[i].filter != EVFILT_TIMER_ || !(ch[i].fflags & NOTE_MACHTIME_)) continue;
        ch[i].data = (int64_t)ns_to_ticks((uint64_t)ch[i].data);
        if (ch[i].fflags & NOTE_LEEWAY_) ch[i].ext[1] = ns_to_ticks(ch[i].ext[1]);
        TRACE("  timer %d in ticks: %lld (now %llu ticks, Intel now %llu ns)\n", i, (long long)ch[i].data,
              (unsigned long long)mach_absolute_time(), (unsigned long long)now_ns());
    }
    *nevents = m;
    gil_unlock();
}
static void bridge_kevent(void **events, int *nevents) { bridge_upcall(NULL, events, nevents); }
static void bridge_workloop(uint64_t *id, void **events, int *nevents) { bridge_upcall(id, events, nevents); }
static void bridge_worker(uint64_t pp) { (void)pp; }      /* we never ask the kernel for plain threads */

static void bridge_init(void)
{
    int r = _pthread_workqueue_init_with_workloop(bridge_worker, bridge_kevent, bridge_workloop, 0, 0);
    if (r) fprintf(stderr, "hpv1-x86: the kernel's thread pool is not available (%d)\n", r);
}

/* In a forked child only this thread is left: forget the others, and locks they may have held. */
static void after_fork_child(void)
{
    gil_m = (pthread_mutex_t)PTHREAD_MUTEX_INITIALIZER;
    gil_c = (pthread_cond_t)PTHREAD_COND_INITIALIZER;
    gil_waiting = 0;
    gil_next = gil_serving + 1;         /* our ticket is the one being served */
    gil_holder = ts;
    wq_m = (pthread_mutex_t)PTHREAD_MUTEX_INITIALIZER;
    wq_c = (pthread_cond_t)PTHREAD_COND_INITIALIZER;
    wq_head = wq_count = wq_idle = wq_starting = wq_threads = 0;
    watchdog_started = false;
    ts->port = mach_thread_self();
    ts->pth = pthread_self();
    ts->next = NULL;
    all_threads = ts;
    nthreads = 1;
    main_ts = ts;
}

static void wq_request(int n, uint64_t prio)  /* with the lock held */
{
    if (!pthread_reg.wqthread || n <= 0) return;
    pthread_mutex_lock(&wq_m);
    for (int i = 0; i < n && wq_count < 1024; i++) {
        wq_queue[(wq_head + wq_count) % 1024] = prio;
        wq_count++;
    }
    int need = wq_count - wq_idle - wq_starting;
    if (need > 64 - wq_threads) need = 64 - wq_threads;
    if (need < 0) need = 0;
    wq_starting += need;
    wq_threads += need;
    pthread_cond_broadcast(&wq_c);
    pthread_mutex_unlock(&wq_m);
    for (int i = 0; i < need; i++) {
        pthread_t h; pthread_attr_t at;
        nthreads++;
        if (pthread_create(&h, host_thread_attr(&at), wq_main, NULL)) die("cannot start a thread");
    }
    if (need) start_watchdog();
    TRACE("thread pool: %d requests (priority %#llx), %d new threads\n", n, (unsigned long long)prio, need);
}


static bool str_eq(uint64_t gaddr, const char *s) { return gaddr && strcmp((const char *)(uintptr_t)gaddr, s) == 0; }

/* sysctl values an Intel Mac would give; NULL value: "not found" */
struct fake_sysctl { const char *name; int type; int64_t ival; const char *sval; };
static const struct fake_sysctl FAKE[] = {
    { "hw.ncpu", 'n', 0, NULL },
    { "hw.activecpu", 'n', 0, NULL },
    { "hw.logicalcpu", 'n', 0, NULL },
    { "hw.logicalcpu_max", 'n', 0, NULL },
    { "hw.physicalcpu", 'n', 0, NULL },
    { "hw.physicalcpu_max", 'n', 0, NULL },
    { "hw.cputype", 'i', 0x01000007, NULL },
    { "hw.cpusubtype", 'i', 3, NULL },
    { "hw.cpufamily", 'i', 0x6b5a4cd2, NULL },
    { "hw.cpu64bit_capable", 'i', 1, NULL },
    { "hw.pagesize", 'q', 4096, NULL },
    { "hw.pagesize32", 'q', 4096, NULL },
    { "hw.machine", 's', 0, "x86_64" },
    { "hw.optional.x86_64", 'i', 1, NULL },
    { "hw.optional.mmx", 'i', 1, NULL },
    { "hw.optional.sse", 'i', 1, NULL },
    { "hw.optional.sse2", 'i', 1, NULL },
    { "hw.optional.sse3", 'i', 1, NULL },
    { "hw.optional.supplementalsse3", 'i', 1, NULL },
    { "hw.optional.sse4_1", 'i', 1, NULL },
    { "hw.optional.sse4_2", 'i', 1, NULL },
    { "hw.optional.avx1_0", 'i', 0, NULL },
    { "hw.optional.avx2_0", 'i', 0, NULL },
    { "hw.optional.arm64", 'i', 0, NULL },
    { "sysctl.proc_translated", 'i', 0, NULL },
    { "sysctl.proc_native", 'i', 1, NULL },
    { "machdep.cpu.brand_string", 's', 0, "Intel(R) Core(TM) CPU (emulated by hpv1-x86)" },
    { "machdep.cpu.vendor", 's', 0, "GenuineIntel" },
    { "machdep.cpu.features", 's', 0, "FPU VME DE PSE TSC MSR PAE MCE CX8 APIC SEP MTRR PGE MCA CMOV PAT PSE36 CLFSH MMX FXSR SSE SSE2 SSE3 SSSE3 CX16 SSE4.1 SSE4.2 POPCNT" },
    { "machdep.cpu.leaf7_features", 's', 0, "" },
    { "machdep.cpu.extfeatures", 's', 0, "SYSCALL XD EM64T LAHF" },
    { "machdep.cpu.family", 'i', 6, NULL },
    { "machdep.cpu.model", 'i', 26, NULL },
};
#define NFAKE (sizeof FAKE / sizeof FAKE[0])
#define FAKE_OID 0x7f0000   /* our oids for names the host doesn't have */

static int fake_find(const char *name)
{
    for (size_t i = 0; i < NFAKE; i++)
        if (strcmp(FAKE[i].name, name) == 0) return (int)i;
    return -1;
}

/* oids the host gave for names we answer ourselves (sysctl via name2oid) */
static struct { int oid[CTL_MAXNAME]; unsigned len; int fake; } oidmap[64];
static int noidmap;

static int fake_lookup_mib(const int *mib, unsigned len)
{
    if (len == 1 && mib[0] >= FAKE_OID && mib[0] < FAKE_OID + (int)NFAKE) return mib[0] - FAKE_OID;
    if (len == 2 && mib[0] == CTL_HW && (mib[1] == HW_MACHINE || mib[1] == HW_MACHINE_ARCH)) return fake_find("hw.machine");
    if (len == 2 && mib[0] == CTL_HW && mib[1] == HW_PAGESIZE) return fake_find("hw.pagesize");
    if (len == 2 && mib[0] == CTL_HW && mib[1] == HW_NCPU) return fake_find("hw.ncpu");
    if (len == 2 && mib[0] == CTL_HW && mib[1] == HW_AVAILCPU) return fake_find("hw.activecpu");
    for (int i = 0; i < noidmap; i++)
        if (oidmap[i].len == len && memcmp(oidmap[i].oid, mib, len * sizeof(int)) == 0) return oidmap[i].fake;
    return -1;
}

/* Answer a sysctl read for FAKE[i]; returns 0 or an errno. */
static int fake_answer(int i, uint64_t oldp, uint64_t oldlenp)
{
    const struct fake_sysctl *f = &FAKE[i];
    if (!oldlenp) return 0;
    size_t *lenp = (size_t *)(uintptr_t)oldlenp;
    union { int32_t i; int64_t q; } v;
    const void *src;
    size_t n;
    if (f->type == 's') { src = f->sval; n = strlen(f->sval) + 1; }
    else if (f->type == 'q') { v.q = f->ival; src = &v.q; n = 8; }
    else if (f->type == 'n') { v.i = emu_ncpu; src = &v.i; n = 4; }
    else { v.i = (int32_t)f->ival; src = &v.i; n = 4; }
    if (!oldp) { *lenp = n; return 0; }
    if (f->type == 'q' && *lenp == 4) { v.i = (int32_t)f->ival; src = &v.i; n = 4; }
    if (*lenp < n) { *lenp = n; return ENOMEM; }
    memcpy((void *)(uintptr_t)oldp, src, n);
    *lenp = n;
    return 0;
}

/* mmap the Intel way (4 KB pages) on 16 KB pages; returns address or -errno */
static int64_t emu_mmap(uint64_t addr, uint64_t len, int prot, int flags, int fd, uint64_t off)
{
    if (len == 0) return -EINVAL;
    int hprot = prot & (PROT_READ | PROT_WRITE);
    if (prot & PROT_EXEC) hprot |= PROT_READ;
    uint64_t glen = UP(len, GPAGE);
    bool fixed = flags & MAP_FIXED;
    if (!fixed) {
        void *p;
        if (fd == -1 || (flags & MAP_ANON)) {
            p = mmap(addr ? (void *)(uintptr_t)addr : NULL, glen, hprot, flags & ~MAP_FIXED, fd, (off_t)off);
            if (p == MAP_FAILED) return -errno;
        } else if (off % HPAGE == 0) {
            p = mmap(NULL, glen, hprot, flags, fd, (off_t)off);
            if (p == MAP_FAILED) return -errno;
        } else {
            /* file offset not on a 16 KB page: copy it in */
            p = mmap(NULL, glen, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            if (p == MAP_FAILED) return -errno;
            ssize_t got = pread(fd, p, len, (off_t)off);
            if (got < 0) { int e = errno; munmap(p, glen); return -e; }
            mprotect(p, UP(glen, HPAGE), hprot);
        }
        uint64_t a = (uint64_t)(uintptr_t)p;
        owned_add(a, a + UP(glen, HPAGE));
        gprot_set(a, UP(glen, HPAGE), prot);
        uc_forget(a, a + UP(glen, HPAGE));
        return (int64_t)a;
    }
    if (addr % GPAGE) return -EINVAL;
    uint64_t end = addr + glen;
    if (!may_replace(addr, end)) {
        TRACE("refused MAP_FIXED over our own memory at %#llx-%#llx\n", (unsigned long long)addr, (unsigned long long)end);
        return -ENOMEM;
    }
    uint64_t hs = DOWN(addr, HPAGE), he = UP(end, HPAGE);
    bool aligned = addr == hs && end == he;
    bool file = !(fd == -1 || (flags & MAP_ANON));
    if (aligned && (!file || off % HPAGE == 0)) {
        void *p = mmap((void *)(uintptr_t)addr, glen, hprot, flags, fd, (off_t)off);
        if (p == MAP_FAILED) return -errno;
    } else if (file && (addr - off) % HPAGE == 0 && !(flags & MAP_SHARED)) {
        /* same position within a 16 KB page: map the whole host pages, keeping the edges' old contents */
        uint8_t head[0x4000], tail[0x4000];
        size_t hl = addr - hs, tl = he - end;
        bool keep_head = hl && host_prot_of(hs) > 0, keep_tail = tl && host_prot_of(end) > 0;
        if (keep_head) { mprotect((void *)(uintptr_t)hs, HPAGE, PROT_READ | PROT_WRITE); memcpy(head, (void *)(uintptr_t)hs, hl); }
        if (keep_tail) { mprotect((void *)(uintptr_t)DOWN(end, HPAGE), HPAGE, PROT_READ | PROT_WRITE); memcpy(tail, (void *)(uintptr_t)end, tl); }
        void *p = mmap((void *)(uintptr_t)hs, he - hs, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED, fd, (off_t)(off - hl));
        if (p == MAP_FAILED) return -errno;
        if (keep_head) memcpy((void *)(uintptr_t)hs, head, hl); else if (hl) memset((void *)(uintptr_t)hs, 0, hl);
        if (keep_tail) memcpy((void *)(uintptr_t)end, tail, tl); else if (tl) memset((void *)(uintptr_t)end, 0, tl);
    } else {
        /* anonymous memory for the host pages, keeping the edges, then copy the file in */
        for (uint64_t a = hs; a < he; a += HPAGE) {
            bool whole = a >= addr && a + HPAGE <= end;
            if (whole || host_prot_of(a) < 0) {
                void *p = mmap((void *)(uintptr_t)a, HPAGE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
                if (p == MAP_FAILED) return -errno;
            } else {
                mprotect((void *)(uintptr_t)a, HPAGE, PROT_READ | PROT_WRITE);
                uint64_t s = a < addr ? addr : a, e = a + HPAGE > end ? end : a + HPAGE;
                memset((void *)(uintptr_t)s, 0, e - s);
            }
        }
        if (file) {
            uint64_t done = 0;
            while (done < len) {
                ssize_t got = pread(fd, (void *)(uintptr_t)(addr + done), len - done, (off_t)(off + done));
                if (got < 0) return -errno;
                if (got == 0) break;
                done += (uint64_t)got;
            }
        }
    }
    owned_add(hs, he);
    gprot_set(addr, glen, in_win_host(addr) ? PROT_READ | PROT_WRITE : prot);
    if (in_win_host(addr)) uc_ctl_remove_cache(uc, unxl(addr), unxl(addr) + glen);
    for (uint64_t a = hs; a < he; a += HPAGE)
        mprotect((void *)(uintptr_t)a, HPAGE, union_prot(a));
    uc_forget(hs, he);
    return (int64_t)addr;
}

static int emu_munmap(uint64_t addr, uint64_t len)
{
    if (addr % GPAGE || len == 0) return EINVAL;
    if (in_win_host(addr)) return 0;            /* the window stays */
    uint64_t end = addr + UP(len, GPAGE);
    if (!may_replace(addr, end)) return EINVAL;
    uint64_t hs = UP(addr, HPAGE), he = DOWN(end, HPAGE);
    if (hs < he) {
        munmap((void *)(uintptr_t)hs, he - hs);
        owned_remove(hs, he);
    }
    gprot_set(addr, end - addr, 0);
    uc_forget(addr, end);
    return 0;
}

static int emu_mprotect(uint64_t addr, uint64_t len, int prot)
{
    if (addr % GPAGE) return EINVAL;
    if (in_win_host(addr)) return 0;            /* the window stays readable and writable */
    uint64_t end = addr + UP(len, GPAGE);
    gprot_set(addr, end - addr, prot);
    for (uint64_t a = DOWN(addr, HPAGE); a < end; a += HPAGE)
        if (mprotect((void *)(uintptr_t)a, HPAGE, union_prot(a)) && errno != ENOMEM) return errno;
    uc_forget(addr, end);
    return 0;
}

static const char *unix_name(int n);
static const char *mach_name(int n);

/* Handle one Intel `syscall` instruction. */
static void hook_syscall(uc_engine *u, void *user)
{
    (void)user;
    uint64_t rax, a[8], rsp;
    uc_reg_read(u, UC_X86_REG_RAX, &rax);
    uc_reg_read(u, UC_X86_REG_RDI, &a[0]);
    uc_reg_read(u, UC_X86_REG_RSI, &a[1]);
    uc_reg_read(u, UC_X86_REG_RDX, &a[2]);
    uc_reg_read(u, UC_X86_REG_R10, &a[3]);
    uc_reg_read(u, UC_X86_REG_R8, &a[4]);
    uc_reg_read(u, UC_X86_REG_R9, &a[5]);
    uc_reg_read(u, UC_X86_REG_RSP, &rsp);
    a[6] = rd64(rsp + 8);
    a[7] = rd64(rsp + 16);
    int cls = (int)(rax >> 24), num = (int)(rax & 0xffffff);
    uint64_t r0 = 0, r1 = 0;
    if (win_host) {
        /* addresses in the window, in any argument but file offsets */
        int off = -1;
        if (cls == SC_UNIX) {
            if (num == 153 || num == 154) off = 3;            /* pread, pwrite */
            else if (num == 199 || num == 200 || num == 201) off = 1;  /* lseek, truncate, ftruncate */
            else if (num == 197) off = 5;                       /* mmap */
        }
        for (int i = 0; i < 8; i++) if (i != off) a[i] = xl(a[i]);
        if (cls == SC_UNIX && (num == 120 || num == 121)) {   /* readv, writev: the iovecs too */
            uint64_t *iov = (uint64_t *)(uintptr_t)a[1];
            for (uint64_t i = 0; i < a[2] && i < 1024; i++) iov[2 * i] = xl(iov[2 * i]);
        }
    }
    bool err = false;
    bool handled = true;
    bool keep_regs = false;
    { uint64_t rip; uc_reg_read(uc, UC_X86_REG_RIP, &rip); ts->last_rip = rip; }

    if (cls == SC_MDEP) {
        if (num == 3) {                         /* thread_fast_set_cthread_self */
            uc_reg_write(u, UC_X86_REG_GS_BASE, &a[0]);
            r0 = 0x0f;                          /* a user-mode selector, as the kernel returns */
        } else {
            err = true; r0 = ENOTSUP;
        }
        TRACE("machdep %d(%#llx) = %#llx\n", num, (unsigned long long)a[0], (unsigned long long)r0);
    } else if (cls == SC_MACH) {
        switch (num) {
        case 89: {                              /* mach_timebase_info: Intel Macs count in ns */
            mach_timebase_info_data_t *tb = (void *)(uintptr_t)a[0];
            tb->numer = 1; tb->denom = 1;
            r0 = KERN_SUCCESS;
            break;
        }
        case 10: {                              /* mach_vm_allocate */
            struct hostret hr = host_call(-num, a);
            r0 = hr.x0;
            if (r0 == KERN_SUCCESS) {
                uint64_t at = *(uint64_t *)(uintptr_t)a[1];
                owned_add(at, at + UP(a[2], HPAGE));
                gprot_set(at, UP(a[2], HPAGE), PROT_READ | PROT_WRITE);
                uc_forget(at, at + UP(a[2], HPAGE));
            }
            break;
        }
        case 12:                                /* mach_vm_deallocate */
            if (a[0] == mach_task_self() && !may_replace(a[1], a[1] + a[2])) { r0 = KERN_INVALID_ADDRESS; break; }
            if (a[0] == mach_task_self() && a[2]) {
                /* only the whole 16 KB pages inside: the rest of a page it shares with memory still
                   in use (4 KB Intel pages) stays, just no longer the program's */
                uint64_t lo = UP(a[1], HPAGE), hi = DOWN(a[1] + a[2], HPAGE), b2[8];
                memcpy(b2, a, sizeof b2);
                b2[1] = lo; b2[2] = hi > lo ? hi - lo : 0;
                r0 = hi > lo ? host_call(-num, b2).x0 : KERN_SUCCESS;
                if (r0 == KERN_SUCCESS) {
                    owned_remove(lo, hi);
                    gprot_set(DOWN(a[1], GPAGE), UP(a[1] + a[2], GPAGE) - DOWN(a[1], GPAGE), 0);
                    uc_forget(a[1], a[1] + a[2]);
                }
                break;
            }
            r0 = host_call(-num, a).x0;
            break;
        case 14:                                /* mach_vm_protect(task, addr, size, set_max, prot) */
            if (a[0] == mach_task_self() && !a[3]) {
                int e = emu_mprotect(DOWN(a[1], GPAGE), UP(a[1] + a[2], GPAGE) - DOWN(a[1], GPAGE), (int)a[4] & 7);
                r0 = e ? KERN_PROTECTION_FAILURE : KERN_SUCCESS;
            } else {
                a[4] &= ~(uint64_t)VM_PROT_EXECUTE;
                r0 = host_call(-num, a).x0;
            }
            break;
        case 15: {                              /* mach_vm_map */
            int want = (int)a[5] & 7;
            a[5] &= ~(uint64_t)VM_PROT_EXECUTE;
            r0 = host_call(-num, a).x0;
            if (r0 == KERN_SUCCESS) {
                uint64_t at = *(uint64_t *)(uintptr_t)a[1];
                owned_add(at, at + UP(a[2], HPAGE));
                gprot_set(at, UP(a[2], HPAGE), want);
                uc_forget(at, at + UP(a[2], HPAGE));
            }
            break;
        }
        case 90:                                /* mach_wait_until(deadline) */
            a[0] = ns_to_ticks(a[0]);
            handled = false;
            break;
        case 93:                                /* mk_timer_arm(name, expire_time) */
            a[1] = ns_to_ticks(a[1]);
            handled = false;
            break;
        case 95:                                /* mk_timer_arm_leeway(name, flags, expire_time, leeway) */
            a[2] = ns_to_ticks(a[2]);
            a[3] = ns_to_ticks(a[3]);
            handled = false;
            break;
        case 94: {                              /* mk_timer_cancel(name, &result_time) */
            uint64_t *out = (uint64_t *)(uintptr_t)a[1];
            r0 = host_call(-num, a).x0;
            if (out && r0 == KERN_SUCCESS) *out = ticks_to_ns(*out);
            break;
        }
        case 47:                                /* mach_msg2(msg, options, bits|size, remote|local, voucher|id, ...) */
            if ((a[1] & 3) == 3 && (uint32_t)a[3] == mach_task_self() && (a[4] >> 32) == 8000) {
                /* task_restartable_ranges_register: the arm64 kernel won't take Intel ranges.
                   They only matter for code the kernel interrupts, which ours never is: say yes. */
                uint32_t *m = (uint32_t *)(uintptr_t)a[0];
                uint32_t local = (uint32_t)(a[3] >> 32);
                m[0] = 0x1200; m[1] = 36; m[2] = 0; m[3] = local; m[4] = 0; m[5] = 8100;
                m[6] = 0; m[7] = 0; m[8] = 0;               /* NDR, RetCode = KERN_SUCCESS */
                r0 = 0;
                TRACE("mach_msg2: answered task_restartable_ranges_register ourselves\n");
                break;
            }
            handled = false;
            break;
        default:
            handled = false;
        }
        if (!handled) {
            /* where a mach_msg receives, to adopt the memory it brings */
            uint64_t rcv = 0;
            if ((num == 31 || num == 32) && (a[1] & 2)) rcv = num == 32 && a[7] ? a[7] : a[0];
            else if (num == 47 && (a[1] & 2)) {
                if (a[1] & (1ULL << 32)) {                  /* MACH64_MSG_VECTOR: { data, rcv_addr, sizes } */
                    const uint64_t *v = (const uint64_t *)(uintptr_t)a[0];
                    rcv = v[1] ? v[1] : v[0];
                } else rcv = a[0];
            }
            gil_unlock(); r0 = host_call(-num, a).x0; gil_lock();
            if (rcv && r0 == 0) note_ool(rcv);
        }
        TRACE("mach %s(%#llx, %#llx, %#llx, %#llx) = %#llx\n", mach_name(num), (unsigned long long)a[0],
              (unsigned long long)a[1], (unsigned long long)a[2], (unsigned long long)a[3], (unsigned long long)r0);
    } else if (cls == SC_UNIX) {
        switch (num) {
        case 1:                                 /* exit */
            TRACE("exit(%d)\n", (int)a[0]);
            print_stats();
            fflush(stderr);
            _exit((int)a[0]);
        case 46: {                              /* sigaction: keep it to ourselves */
            int s = (int)a[0];
            if (s <= 0 || s >= 32) { err = true; r0 = EINVAL; break; }
            if (a[2]) {
                uint64_t *o = (uint64_t *)(uintptr_t)a[2];       /* struct sigaction: handler, mask|flags */
                o[0] = sigs[s].handler;
                *(uint32_t *)(o + 1) = (uint32_t)sigs[s].mask;
                *((uint32_t *)(o + 1) + 1) = (uint32_t)sigs[s].flags;
            }
            if (a[1]) {
                uint64_t *n = (uint64_t *)(uintptr_t)a[1];       /* struct __sigaction: handler, tramp, mask, flags */
                sigs[s].handler = n[0];
                sigs[s].tramp = n[1];
                sigs[s].mask = *(uint32_t *)(n + 2);
                sigs[s].flags = *((uint32_t *)(n + 2) + 1);
                /* What the program ignores is ignored for real; a signal it handles runs its
                   Intel handler (see deliver_signals).  A handler for SIGPIPE means the same as
                   ignoring it to us: write() then returns EPIPE. */
                if (s != SIGKILL && s != SIGSTOP) set_host_signal(s);
            }
            break;
        }
        case 184: {                             /* sigreturn: back from an Intel signal handler */
            int i = ts->nsigframes - 1;
            while (i >= 0 && ts->sigframes[i].uctx != a[0]) i--;
            if (a[0] == 0 || i < 0) break;      /* (libc's longjmp calls it with no context) */
            uint32_t mask = *(uint32_t *)(uintptr_t)(a[0] + 4);      /* ucontext: uc_sigmask */
            pthread_sigmask(SIG_SETMASK, (sigset_t *)&mask, NULL);
            for (int j = i + 1; j < ts->nsigframes; j++) uc_context_free(ts->sigframes[j].ctx);
            ts->sigreturn_to = ts->sigframes[i].ctx;
            ts->nsigframes = i;
            TRACE("sigreturn(%#llx)\n", (unsigned long long)a[0]);
            keep_regs = true;
            uc_emu_stop(u);                     /* run_guest puts the saved registers back */
            break;
        }
        case 53:                                /* sigaltstack */
            if (a[1]) memset((void *)(uintptr_t)a[1], 0, 24), ((uint32_t *)(uintptr_t)a[1])[4] = SS_DISABLE;
            break;
        case 73: { int e = emu_munmap(a[0], a[1]); if (e) { err = true; r0 = (uint64_t)e; } break; }
        case 74: { int e = emu_mprotect(a[0], a[1], (int)a[2]); if (e) { err = true; r0 = (uint64_t)e; } break; }
        case 197: {
            int64_t res = emu_mmap(a[0], a[1], (int)a[2], (int)a[3], (int)a[4], a[5]);
            if (res < 0) { err = true; r0 = (uint64_t)-res; } else r0 = unxl((uint64_t)res);
            break;
        }
        case 202: {                             /* sysctl(name, namelen, old, oldlenp, new, newlen) */
            int *mib = (int *)(uintptr_t)a[0];
            unsigned n = (unsigned)a[1];
            int f = fake_lookup_mib(mib, n);
            if (f >= 0) {
                int e = fake_answer(f, a[2], a[3]);
                if (e) { err = true; r0 = (uint64_t)e; }
                break;
            }
            if (n == 2 && mib[0] == 0 && mib[1] == 3 && a[4]) {     /* name2oid */
                char name[256];
                size_t nl = a[5] < sizeof name - 1 ? a[5] : sizeof name - 1;
                memcpy(name, (void *)(uintptr_t)a[4], nl);
                name[nl] = 0;
                int fi = fake_find(name);
                if (fi >= 0) {
                    struct hostret hr = host_call(num, a);
                    size_t *lenp = (size_t *)(uintptr_t)a[3];
                    int *oid = (int *)(uintptr_t)a[2];
                    if (!hr.err && noidmap < 64) {
                        oidmap[noidmap].len = (unsigned)(*lenp / sizeof(int));
                        memcpy(oidmap[noidmap].oid, oid, *lenp);
                        oidmap[noidmap].fake = fi;
                        noidmap++;
                    } else if (hr.err) {
                        oid[0] = FAKE_OID + fi;
                        *lenp = sizeof(int);
                    }
                    break;
                }
            }
            handled = false;
            break;
        }
        case 274: {                             /* sysctlbyname(name, namelen, old, oldlenp, new, newlen) */
            int fi = -1;
            if (a[0]) {
                char name[256];
                size_t nl = a[1] < sizeof name - 1 ? a[1] : sizeof name - 1;
                memcpy(name, (void *)(uintptr_t)a[0], nl);
                name[nl] = 0;
                fi = fake_find(name);
                if (strcmp(name, "kern.dyld_flags") == 0 && a[4]) break;   /* setting it: ignore */
            }
            if (fi >= 0) {
                int e = fake_answer(fi, a[2], a[3]);
                if (e) { err = true; r0 = (uint64_t)e; }
                break;
            }
            handled = false;
            break;
        }
        case 294:                               /* shared_region_check_np: no Intel cache is mapped for us */
            err = true; r0 = ENOMEM;
            break;
        case 536:                               /* shared_region_map_and_slide_2_np */
        case 550:                               /* map_with_linking_np */
            err = true; r0 = ENOTSUP;
            break;
        case 366:                               /* bsdthread_register */
            pthread_reg.threadstart = a[0];
            pthread_reg.wqthread = a[1];
            pthread_reg.pthsize = a[2];
            if (a[3] && a[4] >= 36) {           /* struct _pthread_registration_data (packed) */
                pthread_reg.tsd_offset = *(uint32_t *)(uintptr_t)(a[3] + 24);
                pthread_reg.mts_offset = *(uint32_t *)(uintptr_t)(a[3] + 32);
            }
            r0 = 0x400000df;                    /* features: QoS, kevent thread pool, workloops */
            break;
        case 367:                               /* workq_open */
            break;
        case 368:                               /* workq_kernreturn(op, item, affinity, prio) */
            switch (a[0]) {
            case 0x10: case 0x80: case 0x200: case 0x400:
                break;                          /* NEWSPISUPP, SET_EVENT_MANAGER_PRIORITY, SHOULD_NARROW (no), SETUP_DISPATCH */
            case 0x20: case 0x30:               /* QUEUE_REQTHREADS(2)(item, count, priority) */
                wq_request((int)a[2], a[3]);
                break;
            case 0x04: case 0x40: case 0x100:   /* THREAD_RETURN, THREAD_KEVENT_RETURN, THREAD_WORKLOOP_RETURN */
                if (ts->bridged) {              /* back to the kernel's (arm64) thread with the changes */
                    ts->br_list = a[1];
                    ts->br_n = a[0] == 0x04 ? 0 : a[2];
                    ts->br_done = true;
                    uc_emu_stop(uc);
                    keep_regs = true;
                    break;
                }
                if (!ts->worker) { err = true; r0 = EINVAL; break; }
                gil_unlock();
                {
                    uint64_t prio = wq_wait();
                    gil_lock();
                    /* back in at the pool's entry; the syscall instruction's length is added after us */
                    enter_thread(pthread_reg.wqthread - 2, ts->wq_self, ts->port, ts->wq_stack, 0,
                                 wq_flags(prio) | 0x00020000 /* REUSE */, 0,
                                 entry_rsp(pthread_reg.wqthread, ts->wq_self), ts->wq_self + pthread_reg.tsd_offset);
                }
                keep_regs = true;
                break;
            default:
                err = true; r0 = ENOTSUP;
            }
            break;
        case 360: {                             /* bsdthread_create */
            int64_t res = emu_bsdthread_create(a);
            if (res < 0) { err = true; r0 = (uint64_t)-res; } else r0 = (uint64_t)res;
            break;
        }
        case 361:                               /* bsdthread_terminate(stack, size, port, semaphore) */
            if (a[1] && may_replace(a[0], a[0] + a[1])) {
                /* only whole 16 KB pages: the 4 KB page after a joinable thread's stack holds its
                   pthread structure, which pthread_join still reads (freeing the page it shares
                   with the stack's end crashed every join) */
                uint64_t lo = UP(a[0], HPAGE), hi = DOWN(a[0] + a[1], HPAGE);
                if (hi > lo) mach_vm_deallocate(mach_task_self(), lo, hi - lo);
                owned_remove(lo, hi);
                gprot_set(a[0], a[1], 0);
                uc_forget(a[0], a[0] + a[1]);
            }
            if (a[2]) mach_port_deallocate(mach_task_self(), (mach_port_t)a[2]);
            if (a[3]) semaphore_signal((semaphore_t)a[3]);
            ts->exiting = true;
            uc_emu_stop(uc);
            keep_regs = true;
            break;
        case 336:                               /* proc_info: our own path is the Intel program's */
            if (a[0] == 2 && a[2] == 11 && ((int)a[1] == getpid() || (int)a[1] == 0) && a[4]) {   /* PIDINFO, PIDPATHINFO */
                size_t len = strlen(guest_exe);
                if (a[5] < len + 1) { err = true; r0 = ENOMEM; break; }
                memcpy((void *)(uintptr_t)a[4], guest_exe, len + 1);
                r0 = 0;
                break;
            }
            handled = false;
            break;
        case 2: case 66: {                      /* fork, vfork (a vfork is a fork here) */
            pid_t pid = fork();                 /* the C library's, so the Mac's own libraries stay sane */
            if (pid < 0) { err = true; r0 = (uint64_t)errno; break; }
            if (pid == 0) { after_fork_child(); r0 = 0; r1 = 1; }   /* Intel libc: rdx 1 means the child */
            else { r0 = (uint64_t)pid; r1 = 0; }
            TRACE("%s() = %d\n", unix_name(num), (int)pid);
            break;
        }
        case 59: case 244: {                    /* execve, posix_spawn */
            /* The kernel starts the program; an Intel-only one, with no Rosetta, starts in hpv1-x86. */
            int pi = num == 59 ? 0 : 1, ai = num == 59 ? 1 : 3, ei = num == 59 ? 2 : 4;
            uint64_t *av = xl_vec(a[ai]), *ev = xl_vec(a[ei]);
            uint64_t b[8];
            memcpy(b, a, sizeof b);
            b[ai] = (uint64_t)(uintptr_t)av; b[ei] = (uint64_t)(uintptr_t)ev;
            gil_unlock();
            struct hostret hr = host_call(num, b);
            gil_lock();
            if (hr.err && hr.x0 == EBADARCH && b[pi]) {
                static char self[PATH_MAX];
                uint32_t sz = sizeof self;
                size_t n = 0;
                while (av && av[n]) n++;
                uint64_t *nv = calloc(n + 5, sizeof *nv);
                if (nv && _NSGetExecutablePath(self, &sz) == 0) {
                    size_t k = 0;
                    nv[k++] = (uint64_t)(uintptr_t)"hpv1-x86";
                    nv[k++] = (uint64_t)(uintptr_t)"--argv0";
                    nv[k++] = n ? av[0] : b[pi];
                    nv[k++] = b[pi];
                    for (size_t i = 1; i < n; i++) nv[k++] = av[i];
                    nv[k] = 0;
                    b[pi] = (uint64_t)(uintptr_t)self;
                    b[ai] = (uint64_t)(uintptr_t)nv;
                    gil_unlock();
                    hr = host_call(num, b);
                    gil_lock();
                }
                free(nv);
            }
            free(av); free(ev);
            r0 = hr.x0; r1 = hr.x1; err = hr.err;
            TRACE("%s(\"%s\") = %s%#llx\n", unix_name(num), b[pi] ? (const char *)(uintptr_t)b[pi] : "",
                  err ? "error " : "", (unsigned long long)r0);
            break;
        }
        case 489:                               /* mremap_encrypted */
            err = true; r0 = ENOTSUP;
            break;
        default:
            handled = false;
        }
        if (!handled) {
            bool kev = num == 363 || num == 369 || num == 374 || num == 375;
            void *kcopy = kev ? kevent_times(num, a) : NULL;
            gil_unlock();
            struct hostret hr = host_call(num, a);
            gil_lock();
            free(kcopy);
            r0 = hr.x0; r1 = hr.x1; err = hr.err;
            /* gettimeofday's third argument gets mach_absolute_time (libdispatch reads its clock
               this way, through mach_get_times): the kernel's ticks, Intel code's ns */
            if (num == 116 && !err && a[2]) {
                uint64_t *mt = (uint64_t *)(uintptr_t)a[2];
                *mt = ticks_to_ns(*mt);
            }
            if (kev && num != 363 && !err && (int64_t)r0 > 0 && a[3])      /* (plain kevent has no ext[]) */
                note_kevent_ool((const uint8_t *)(uintptr_t)a[3], (int)r0, num == 369 ? 48 : 72, 8, num == 369 ? 32 : 40);
        }
        if (trace) {
            if (num == 463 || num == 464 || num == 466 || num == 469 || num == 470 || num == 476)   /* openat, fstatat, ... */
                TRACE("%s(%d, \"%s\", %#llx) = %s%#llx\n", unix_name(num), (int)a[0], (const char *)(uintptr_t)a[1],
                      (unsigned long long)a[2], err ? "error " : "", (unsigned long long)r0);
            else if (num == 5 || num == 33 || num == 338 || num == 340 || num == 398)  /* open, access, stat... */
                TRACE("%s(\"%s\", %#llx, %#llx) = %s%#llx\n", unix_name(num), (const char *)(uintptr_t)a[0],
                      (unsigned long long)a[1], (unsigned long long)a[2], err ? "error " : "", (unsigned long long)r0);
            else if (num == 274)
                TRACE("%s(\"%s\") = %s%#llx\n", unix_name(num), a[0] ? (const char *)(uintptr_t)a[0] : "",
                      err ? "error " : "", (unsigned long long)r0);
            else if (num == 381)
                TRACE("%s(\"%s\", %#llx, %#llx) = %s%#llx\n", unix_name(num), (const char *)(uintptr_t)a[0],
                      (unsigned long long)a[1], (unsigned long long)a[2], err ? "error " : "", (unsigned long long)r0);
            else
                TRACE("%s(%#llx, %#llx, %#llx, %#llx, %#llx, %#llx) = %s%#llx\n", unix_name(num),
                      (unsigned long long)a[0], (unsigned long long)a[1], (unsigned long long)a[2],
                      (unsigned long long)a[3], (unsigned long long)a[4], (unsigned long long)a[5],
                      err ? "error " : "", (unsigned long long)r0);
        }
    } else {
        fprintf(stderr, "hpv1-x86: unknown system call class %#llx\n", (unsigned long long)rax);
        err = true; r0 = ENOSYS;
    }
    (void)str_eq;
    if (ts->sigpend && !keep_regs) {
        /* a signal came: run its handler before the next Intel instruction.  A call the
           signal interrupted starts again afterwards if every pending handler asked for
           SA_RESTART, as the kernel would do. */
        bool restart = cls == SC_UNIX && err && r0 == EINTR;
        for (int sg = 1; sg < 32 && restart; sg++)
            if ((ts->sigpend & (1u << sg)) && !(sigs[sg].flags & SA_RESTART)) restart = false;
        if (restart) {
            uint64_t rip;
            uc_reg_read(u, UC_X86_REG_RIP, &rip);
            rip -= 2;                           /* the syscall instruction again, rax as it was */
            uc_reg_write(u, UC_X86_REG_RIP, &rip);
            keep_regs = true;
        }
        uc_emu_stop(u);
    }
    if (keep_regs) return;

    uint64_t rflags;
    uc_reg_read(u, UC_X86_REG_RFLAGS, &rflags);
    if (err) rflags |= 1; else rflags &= ~1ULL;
    uc_reg_write(u, UC_X86_REG_RFLAGS, &rflags);
    uc_reg_write(u, UC_X86_REG_RAX, &r0);
    if (cls == SC_UNIX) uc_reg_write(u, UC_X86_REG_RDX, &r1);
}

static const char *unix_name(int n)
{
    switch (n) {
    case 3: return "read"; case 4: return "write"; case 5: return "open"; case 6: return "close";
    case 20: return "getpid"; case 24: return "getuid"; case 33: return "access"; case 37: return "kill";
    case 48: return "sigprocmask"; case 54: return "ioctl"; case 73: return "munmap"; case 74: return "mprotect";
    case 75: return "madvise"; case 92: return "fcntl"; case 153: return "pread"; case 169: return "csops";
    case 170: return "csops_audittoken"; case 189: return "fstat"; case 197: return "mmap"; case 202: return "sysctl";
    case 274: return "sysctlbyname"; case 294: return "shared_region_check_np"; case 327: return "issetugid";
    case 328: return "__pthread_kill"; case 329: return "__pthread_sigmask"; case 336: return "proc_info";
    case 338: return "stat64"; case 339: return "fstat64"; case 340: return "lstat64"; case 360: return "bsdthread_create";
    case 366: return "bsdthread_register"; case 367: return "workq_open"; case 368: return "workq_kernreturn";
    case 372: return "thread_selfid"; case 381: return "__mac_syscall"; case 396: return "read_nocancel";
    case 397: return "write_nocancel"; case 398: return "open_nocancel"; case 399: return "close_nocancel";
    case 463: return "openat"; case 483: return "csrctl"; case 500: return "getentropy"; case 515: return "ulock_wait";
    case 516: return "ulock_wake"; case 521: return "abort_with_payload"; case 59: return "execve"; case 2: return "fork";
    case 66: return "vfork"; case 244: return "posix_spawn"; case 427: return "fsgetpath";
    default: { static char b[16]; snprintf(b, sizeof b, "unix%d", n); return b; }
    }
}

static const char *mach_name(int n)
{
    switch (n) {
    case 10: return "mach_vm_allocate"; case 12: return "mach_vm_deallocate"; case 14: return "mach_vm_protect";
    case 15: return "mach_vm_map"; case 16: return "mach_port_allocate"; case 18: return "mach_port_deallocate";
    case 19: return "mach_port_mod_refs"; case 24: return "mach_port_construct"; case 26: return "mach_reply_port";
    case 27: return "thread_self"; case 28: return "task_self"; case 29: return "host_self"; case 31: return "mach_msg";
    case 32: return "mach_msg_overwrite"; case 47: return "mach_msg2"; case 50: return "thread_get_special_reply_port";
    case 89: return "mach_timebase_info"; case 90: return "mach_wait_until";
    default: { static char b[16]; snprintf(b, sizeof b, "mach%d", n); return b; }
    }
}

/* ---------- start ---------- */

static uint64_t push_str(uint64_t *sp, const char *s)
{
    size_t n = strlen(s) + 1;
    *sp -= n;
    memcpy((void *)(uintptr_t)*sp, s, n);
    return *sp;
}

static void dump_state(const char *why)
{
    uint64_t r[17];
    int ids[17] = { UC_X86_REG_RIP, UC_X86_REG_RAX, UC_X86_REG_RBX, UC_X86_REG_RCX, UC_X86_REG_RDX,
                    UC_X86_REG_RSI, UC_X86_REG_RDI, UC_X86_REG_RBP, UC_X86_REG_RSP, UC_X86_REG_R8,
                    UC_X86_REG_R9, UC_X86_REG_R10, UC_X86_REG_R11, UC_X86_REG_R12, UC_X86_REG_R13,
                    UC_X86_REG_R14, UC_X86_REG_R15 };
    const char *names[17] = { "rip", "rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "rsp", "r8", "r9",
                              "r10", "r11", "r12", "r13", "r14", "r15" };
    for (int i = 0; i < 17; i++) uc_reg_read(uc, ids[i], &r[i]);
    fprintf(stderr, "hpv1-x86: %s\n", why);
    for (int i = 0; i < 17; i++)
        fprintf(stderr, "  %-3s %016llx%s", names[i], (unsigned long long)r[i], i % 4 == 0 ? "\n" : "");
    fputc('\n', stderr);
    uint8_t code[16] = { 0 };
    if (uc_mem_read(uc, r[0], code, sizeof code) == UC_ERR_OK) {
        fprintf(stderr, "  code:");
        for (int i = 0; i < 16; i++) fprintf(stderr, " %02x", code[i]);
        fputc('\n', stderr);
    }
    /* a few return addresses, following rbp */
    uint64_t bp = r[7], first_ret = 0;
    fprintf(stderr, "  frames:");
    for (int i = 0; i < 12 && bp && bp % 8 == 0; i++) {
        uint64_t next, ret;
        if (uc_mem_read(uc, bp, &next, 8) || uc_mem_read(uc, bp + 8, &ret, 8)) break;
        fprintf(stderr, " %#llx", (unsigned long long)ret);
        if (!first_ret) first_ret = ret;
        bp = next;
    }
    fputc('\n', stderr);
    /* stopped on a deliberate trap (ud1/ud2): show the whole function the last frame called,
       so the check that failed can be read from the log */
    uint8_t call[5], fn[320];
    if ((code[0] == 0x0f && (code[1] == 0xb9 || code[1] == 0x0b)) || (code[0] == 0x67 && code[1] == 0x0f)) {
        if (first_ret && uc_mem_read(uc, first_ret - 5, call, 5) == UC_ERR_OK && call[0] == 0xe8) {
            int32_t rel; memcpy(&rel, call + 1, 4);
            uint64_t target = first_ret + (int64_t)rel;
            if (uc_mem_read(uc, target, fn, sizeof fn) == UC_ERR_OK) {
                fprintf(stderr, "  called function %#llx:", (unsigned long long)target);
                for (size_t i = 0; i < sizeof fn; i++)
                    fprintf(stderr, "%s%02x", i % 32 ? " " : "\n   ", fn[i]);
                fputc('\n', stderr);
            }
        }
        uint8_t before[96];
        if (uc_mem_read(uc, r[0] - sizeof before, before, sizeof before) == UC_ERR_OK) {
            fprintf(stderr, "  before rip:");
            for (size_t i = 0; i < sizeof before; i++)
                fprintf(stderr, "%s%02x", i % 32 ? " " : "\n   ", before[i]);
            fputc('\n', stderr);
        }
    }
}

/* the run took too long: say where every thread is */
static void on_alarm(int sig)
{
    char b[256];
    int n = snprintf(b, sizeof b, "hpv1-x86: %s (signal %d); threads:\n", sig == SIGTERM ? "stopped" : "timed out", sig);
    write(2, b, (size_t)n);
    for (struct tstate *t = all_threads; t; t = t->next) {
        n = snprintf(b, sizeof b, "  thread %#x%s%s: %s %s %ld (%#llx, %#llx) from %#llx\n", t->port,
                     t->worker ? " pool" : "", t->bridged ? " kernel-pool" : "",
                     t->in_host ? "in" : "last", t->last_sc == 0 && t->in_host ? "waiting for work" :
                     t->last_sc < 0 ? "mach trap" : "system call", t->last_sc < 0 ? -t->last_sc : t->last_sc,
                     (unsigned long long)t->last_a0, (unsigned long long)t->last_a1, (unsigned long long)t->last_rip);
        write(2, b, (size_t)n);
    }
    n = snprintf(b, sizeof b, "  lock holder %p, waiting %d\n", (void *)gil_holder, (int)gil_waiting);
    write(2, b, (size_t)n);
    print_stats();
    if (sig == SIGTERM) {               /* cancelled (CUPS stops a job's filters so): end as a program would */
        signal(SIGTERM, SIG_DFL);
        sigset_t one; sigemptyset(&one); sigaddset(&one, SIGTERM);
        pthread_sigmask(SIG_UNBLOCK, &one, NULL);
        raise(SIGTERM);
    }
    _exit(142);
}

int main(int argc, char **argv)
{
    int argi = 1;
    const char *argv0 = NULL;     /* what the Intel program sees as argv[0] (CUPS passes the queue name) */
    for (;;) {
        if (argi < argc && strcmp(argv[argi], "-t") == 0) { trace = 1; argi++; }
        else if (argi + 1 < argc && strcmp(argv[argi], "--argv0") == 0) { argv0 = argv[argi + 1]; argi += 2; }
        else break;
    }
    if (getenv("HPV1_X86_TRACE")) trace = 1;
    if (trace && getenv("HPV1_X86_TRACE_FILE")) {
        tracef = fopen(getenv("HPV1_X86_TRACE_FILE"), "a");
        if (tracef) setvbuf(tracef, NULL, _IOLBF, 0);
    }
    if (getenv("HPV1_X86_STATS")) { stats = 1; st.t0 = stat_ns(); }
    if (argi >= argc) {
        fprintf(stderr, "usage: hpv1-x86 [-t] [--argv0 NAME] PROGRAM [ARG...]\n");
        return 2;
    }
    HPAGE = (uint64_t)getpagesize();
    if (getenv("HPV1_X86_NCPU")) {
        emu_ncpu = atoi(getenv("HPV1_X86_NCPU"));
        int host = 1;
        size_t hs = sizeof host;
        sysctlbyname("hw.logicalcpu", &host, &hs, NULL, 0);
        if (emu_ncpu < 1 || emu_ncpu > host) emu_ncpu = host;
        if (emu_ncpu > 255) emu_ncpu = 255;
    }
    char *exe = guest_exe;
    if (!realpath(argv[argi], exe)) die("%s: %s", argv[argi], strerror(errno));

    ts = calloc(1, sizeof *ts);
    ts->port = mach_thread_self();
    ts->pth = pthread_self();
    main_ts = ts;
    signal(SIGALRM, on_alarm);
    signal(SIGTERM, on_alarm);
    bridge_init();
    gil_lock();
    register_thread();
    new_engine();

    struct image main_im = load_image(exe, true);
    struct image dyld_im = load_image("/usr/lib/dyld", false);
    if (!dyld_im.entry) die("/usr/lib/dyld has no Intel entry point");
    make_commpage();

    /* the stack, laid out as the kernel lays it out for dyld */
    uint64_t stack_size = 8 << 20;
    void *stk = mmap(NULL, stack_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (stk == MAP_FAILED) die("no memory for the stack");
    uint64_t stack_lo = (uint64_t)(uintptr_t)stk, sp = stack_lo + stack_size;
    owned_add(stack_lo, sp);
    gprot_set(stack_lo, stack_size, PROT_READ | PROT_WRITE);

    int gargc = argc - argi;
    uint64_t gargv[gargc + 1];
    for (int i = gargc - 1; i >= 0; i--) gargv[i] = push_str(&sp, i == 0 ? (argv0 ? argv0 : argv[argi]) : argv[argi + i]);
    gargv[gargc] = 0;
    int nenv = 0;
    while (environ[nenv]) nenv++;
    uint64_t genv[nenv + 2];
    int ge = 0;
    for (int i = 0; i < nenv; i++) {
        if (strncmp(environ[i], "HPV1_X86_", 9) == 0) continue;
        if (strncmp(environ[i], "DYLD_SHARED_REGION=", 19) == 0) continue;
        genv[ge++] = push_str(&sp, environ[i]);
    }
    genv[ge++] = push_str(&sp, "DYLD_SHARED_REGION=private");
    genv[ge] = 0;
    char buf[PATH_MAX + 64];
    uint64_t gapple[8];
    int ga = 0;
    snprintf(buf, sizeof buf, "executable_path=%s", exe);
    gapple[ga++] = push_str(&sp, buf);
    uint64_t r[2];
    arc4random_buf(r, sizeof r);
    snprintf(buf, sizeof buf, "stack_guard=0x%llx", (unsigned long long)r[0]);
    gapple[ga++] = push_str(&sp, buf);
    snprintf(buf, sizeof buf, "malloc_entropy=0x%llx,0x%llx", (unsigned long long)r[0] ^ 0x5a5a, (unsigned long long)r[1]);
    gapple[ga++] = push_str(&sp, buf);
    snprintf(buf, sizeof buf, "ptr_munge=0x%llx", (unsigned long long)r[1]);
    gapple[ga++] = push_str(&sp, buf);
    snprintf(buf, sizeof buf, "main_stack=0x%llx,0x%llx,0x%llx,0x%llx", (unsigned long long)(stack_lo + stack_size),
             (unsigned long long)stack_size, (unsigned long long)stack_lo, 0ULL);
    gapple[ga++] = push_str(&sp, buf);
    gapple[ga] = 0;

    sp &= ~15ULL;
    size_t words = 1 + 1 + (size_t)(gargc + 1) + (size_t)(ge + 1) + (size_t)(ga + 1);
    if (words % 2) sp -= 8;             /* keep rsp 16-byte aligned at entry, as the kernel does */
    sp -= words * 8;
    uint64_t *w = (uint64_t *)(uintptr_t)sp;
    size_t k = 0;
    w[k++] = main_im.base;
    w[k++] = (uint64_t)gargc;
    for (int i = 0; i <= gargc; i++) w[k++] = gargv[i];
    for (int i = 0; i <= ge; i++) w[k++] = genv[i];
    for (int i = 0; i <= ga; i++) w[k++] = gapple[i];

    uc_reg_write(uc, UC_X86_REG_RSP, &sp);
    TRACE("starting dyld at %#llx, stack %#llx\n", (unsigned long long)dyld_im.entry, (unsigned long long)sp);
    run_guest(dyld_im.entry);
    return 126;
}

/* How the Mac treats signal s, from what the Intel program asked for. */
static void set_host_signal(int s)
{
    uint64_t h = sigs[s].handler;
    if (s == SIGKILL || s == SIGSTOP) return;
    if (h == 1 || (s == SIGPIPE && h > 1)) { signal(s, SIG_IGN); return; }
    if (h == 0) { signal(s, s == SIGTERM || s == SIGALRM ? on_alarm : SIG_DFL); return; }
    /* faults in Intel code are the emulator's to report; a host fault is our own bug */
    if (s == SIGSEGV || s == SIGBUS || s == SIGILL || s == SIGFPE || s == SIGTRAP || s == SIGSYS) return;
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_guest_signal;
    sa.sa_flags = SA_SIGINFO;           /* never SA_RESTART: hook_syscall restarts calls itself */
    sigfillset(&sa.sa_mask);
    sigaction(s, &sa, NULL);
}

/* A signal for an Intel handler: note it for a thread that will run Intel code soon. */
static void on_guest_signal(int s, siginfo_t *si, void *ctx)
{
    (void)ctx;
    struct tstate *t = ts;
    if (si) {
        siginfo_last[s].code = si->si_code; siginfo_last[s].pid = si->si_pid;
        siginfo_last[s].uid = (int)si->si_uid; siginfo_last[s].addr = (uint64_t)(uintptr_t)si->si_addr;
    }
    bool soon = t && (t->running_ || (t->in_host && t->last_sc != 0));
    if (!soon && main_ts && t != main_ts) {
        pthread_kill(main_ts->pth, s);  /* an idle thread caught it: the main thread takes it */
        return;
    }
    if (!t) return;
    __atomic_or_fetch(&t->sigpend, 1u << s, __ATOMIC_SEQ_CST);
    if (t->running_) uc_emu_stop(t->uc_);
}

/* Run the Intel handlers of this thread's pending signals: build the frame the kernel would
   (siginfo, ucontext, mcontext on the Intel stack) and enter the program's trampoline, which
   calls the handler and then sigreturn (hook_syscall). */
static void deliver_signals(uint64_t *pc)
{
    uint32_t p = __atomic_exchange_n(&ts->sigpend, 0, __ATOMIC_SEQ_CST);
    for (int s = 31; s >= 1; s--) {
        if (!(p & (1u << s))) continue;
        struct sig *g = &sigs[s];
        if (g->handler == 1) continue;
        if (g->handler == 0 || !g->tramp) {     /* the default now: what the Mac does by default */
            signal(s, SIG_DFL);
            sigset_t one; sigemptyset(&one); sigaddset(&one, s);
            pthread_sigmask(SIG_UNBLOCK, &one, NULL);
            raise(s);
            continue;
        }
        if (ts->nsigframes == 16) {             /* handlers that never returned (longjmp) */
            uc_context_free(ts->sigframes[0].ctx);
            memmove(&ts->sigframes[0], &ts->sigframes[1], 15 * sizeof ts->sigframes[0]);
            ts->nsigframes--;
        }
        uc_context *ctx = NULL;
        if (uc_context_alloc(uc, &ctx) != UC_ERR_OK) die("no memory for a signal");
        uc_reg_write(uc, UC_X86_REG_RIP, pc);
        uc_context_save(uc, ctx);

        static const int regs[] = { UC_X86_REG_RAX, UC_X86_REG_RBX, UC_X86_REG_RCX, UC_X86_REG_RDX,
            UC_X86_REG_RDI, UC_X86_REG_RSI, UC_X86_REG_RBP, UC_X86_REG_RSP, UC_X86_REG_R8, UC_X86_REG_R9,
            UC_X86_REG_R10, UC_X86_REG_R11, UC_X86_REG_R12, UC_X86_REG_R13, UC_X86_REG_R14, UC_X86_REG_R15,
            UC_X86_REG_RIP, UC_X86_REG_RFLAGS };
        uint64_t ss[21] = { 0 };
        for (int i = 0; i < 18; i++) uc_reg_read(uc, regs[i], &ss[i]);
        ss[18] = 0x2b;                          /* cs, as the kernel reports it */
        uint64_t sp = ss[7] - 128;              /* below the red zone */
        sp &= ~15ULL;
        sp -= 712; uint64_t mctx = sp;          /* __darwin_mcontext64: es (16), ss (168), fs (524) */
        sp -= 56;  uint64_t uctx = sp;          /* __darwin_ucontext */
        sp -= 104; uint64_t sinfo = sp;         /* __siginfo */
        sp &= ~15ULL;
        sp -= 8;                                /* a return address, as after a call */
        memset((void *)(uintptr_t)xl(sp), 0, (size_t)(ss[7] - 128 - sp));
        memcpy((void *)(uintptr_t)xl(mctx + 16), ss, sizeof ss);
        uint32_t old = 0;
        pthread_sigmask(SIG_BLOCK, NULL, (sigset_t *)&old);
        uint8_t *u8 = (uint8_t *)(uintptr_t)xl(uctx);
        *(uint32_t *)(u8 + 4) = old;            /* uc_sigmask */
        *(uint32_t *)(u8 + 24) = SS_DISABLE;    /* uc_stack.ss_flags */
        *(uint64_t *)(u8 + 40) = 712;           /* uc_mcsize */
        *(uint64_t *)(u8 + 48) = mctx;          /* uc_mcontext */
        int32_t *si = (int32_t *)(uintptr_t)xl(sinfo);
        si[0] = s; si[2] = siginfo_last[s].code; si[3] = siginfo_last[s].pid; si[4] = siginfo_last[s].uid;
        *(uint64_t *)(si + 6) = siginfo_last[s].addr;

        uint32_t blk = old | (uint32_t)g->mask | ((g->flags & SA_NODEFER) ? 0 : 1u << (s - 1));
        pthread_sigmask(SIG_SETMASK, (sigset_t *)&blk, NULL);
        ts->sigframes[ts->nsigframes].uctx = uctx;
        ts->sigframes[ts->nsigframes].ctx = ctx;
        ts->sigframes[ts->nsigframes].mask = old;
        ts->nsigframes++;
        if (g->flags & SA_RESETHAND) { g->handler = 0; set_host_signal(s); }

        uint64_t style = (g->flags & SA_SIGINFO) ? 30 : 1;      /* UC_FLAVOR, UC_TRAD */
        uint64_t zero = 0, sig64 = (uint64_t)s, fl = ss[17] & ~((1ULL << 10) | (1ULL << 8));   /* no DF, no TF */
        uc_reg_write(uc, UC_X86_REG_RDI, &g->handler);
        uc_reg_write(uc, UC_X86_REG_RSI, &style);
        uc_reg_write(uc, UC_X86_REG_RDX, &sig64);
        uc_reg_write(uc, UC_X86_REG_RCX, &sinfo);
        uc_reg_write(uc, UC_X86_REG_R8, &uctx);
        uc_reg_write(uc, UC_X86_REG_R9, &zero);
        uc_reg_write(uc, UC_X86_REG_RSP, &sp);
        uc_reg_write(uc, UC_X86_REG_RFLAGS, &fl);
        TRACE("signal %d to handler %#llx (from %#llx)\n", s, (unsigned long long)g->handler, (unsigned long long)*pc);
        *pc = g->tramp;
    }
}

/* run this thread's Intel code until it ends; a fault ends the whole program */
static void run_guest(uint64_t pc)
{
    uc_err err;
    for (;;) {
        for (int i = 0; i < npending; i++) uc_forget_now(pending[i].start, pending[i].end);
        npending = 0;
        if (ts->sigpend) deliver_signals(&pc);
        running = true;
        uint64_t e0 = stats ? stat_ns() : 0;
        err = uc_emu_start(uc, pc, 0, 0, 0);
        if (stats) { st.emu_ns += stat_ns() - e0; st.starts++; }
        running = false;
        uc_reg_read(uc, UC_X86_REG_RIP, &pc);
        bool had_pending = npending > 0;
        for (int i = 0; i < npending; i++) uc_forget_now(pending[i].start, pending[i].end);
        npending = 0;
        if (ts->exiting) {
            TRACE("thread %#x ends\n", ts->port);
            unregister_thread();
            uc_engine *e = uc;
            gil_unlock();
            uc_close(e);
            mach_port_deallocate(mach_task_self(), ts->port);
            free(ts);
            pthread_exit(NULL);
        }
        if (ts->preempt) {
            ts->preempt = false;
            if (stats) st.preempts++;
            gil_unlock();
            sched_yield();
            gil_lock();
        }
        if (ts->br_done) { ts->br_done = false; return; }
        if (ts->sigreturn_to) {                 /* back from a signal handler */
            uc_context_restore(uc, ts->sigreturn_to);
            uc_context_free(ts->sigreturn_to);
            ts->sigreturn_to = NULL;
            uc_reg_read(uc, UC_X86_REG_RIP, &pc);
            retry_addr = 1;
            continue;
        }
        if (err == UC_ERR_OK) { retry_addr = 1; continue; }
        if (had_pending && retry_addr != 1) continue;
        break;
    }
    char why[128];
    snprintf(why, sizeof why, "the Intel code stopped: %s", uc_strerror(err));
    dump_state(why);
    print_stats();
    fflush(stderr);
    /* end the way the program would have on a Mac: killed by the signal (CUPS reports it as a crash) */
    int sig = 0;
    if (err == UC_ERR_READ_UNMAPPED || err == UC_ERR_WRITE_UNMAPPED || err == UC_ERR_FETCH_UNMAPPED ||
        err == UC_ERR_READ_PROT || err == UC_ERR_WRITE_PROT || err == UC_ERR_FETCH_PROT) sig = SIGSEGV;
    else if (err == UC_ERR_INSN_INVALID) sig = SIGILL;
    else if (err == UC_ERR_READ_UNALIGNED || err == UC_ERR_WRITE_UNALIGNED || err == UC_ERR_FETCH_UNALIGNED) sig = SIGBUS;
    if (sig && !getenv("HPV1_X86_NO_SIGNAL")) {
        signal(sig, SIG_DFL);
        struct rlimit rl = { 0, 0 };
        setrlimit(RLIMIT_CORE, &rl);            /* no core file of the emulator */
        raise(sig);
    }
    _exit(126);
}

