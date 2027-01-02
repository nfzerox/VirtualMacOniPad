// Checks guest_vmm_flag.inc against real kernels: cc this file and pass kernel
// Mach-Os (raw images or file sets). Applies the patch to an in-memory copy,
// verifies exactly which bytes changed, then runs the injected routine.
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <mach-o/loader.h>
#include <mach/machine.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct { uint8_t *address; uint64_t ipa; size_t size; uint64_t flags; } vmm_guest_mapping_t;
typedef struct { unsigned pageBits, indexBits, startLevel; uint64_t pageMask; } guest_policy_translation_t;
static void logf_(const char *f, ...) { va_list a; va_start(a, f); vprintf(f, a); va_end(a); puts(""); }
static uint64_t guest_policy_decode_adrp(uint64_t pc, uint32_t i) {
    int64_t v = (((i >> 5) & 0x7ffff) << 2) | ((i >> 29) & 3);
    if (v >> 20) v -= 1 << 21;
    return (pc & ~UINT64_C(0xfff)) + (uint64_t)(v * 4096);
}
// Mappings are virtual here. Pages are deliberately looked up one at a time.
static uint8_t *guest_policy_translate_virtual(const vmm_guest_mapping_t *m, size_t n,
    const guest_policy_translation_t *t, uint64_t ttbr, uint64_t va) {
    (void)t; (void)ttbr;
    for (size_t i = 0; i < n; i++) if (va >= m[i].ipa && va < m[i].ipa + m[i].size) return m[i].address + (va - m[i].ipa);
    return NULL;
}
static bool guest_policy_read_virtual(const vmm_guest_mapping_t *m, size_t n,
    const guest_policy_translation_t *t, uint64_t ttbr, uint64_t va, void *out, size_t size) {
    for (uint8_t *o = out; size;) {
        size_t c = MIN(size, 0x4000 - (size_t)(va & 0x3fff));
        uint8_t *p = guest_policy_translate_virtual(m, n, t, ttbr, va);
        if (!p) return false;
        memcpy(o, p, c); o += c; va += c; size -= c;
    }
    return true;
}
#include "../../vz/host/guest_vmm_flag.inc"
#define CHECK(x) do { if (!(x)) { printf("FAIL line %d: %s\n", __LINE__, #x); exit(1); } } while (0)

typedef uint32_t (*answer_fn)(void *req, uint32_t vmm);
static answer_fn build_stub(void) {
    size_t words = (size_t)(vmm_flag_stub_end - vmm_flag_stub_start);
    size_t back = (size_t)(vmm_flag_stub_back - vmm_flag_stub_start);
    uint32_t *p = mmap(NULL, 0x4000, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
    CHECK(p != MAP_FAILED);
    pthread_jit_write_protect_np(0);
    // str x19,[sp,#-16]!; mov x19,x0; cmp w1,#0; b stub; | mov w0,w8; ldr x19,[sp],#16; ret
    uint32_t pre[] = {0xf81f0ff3, 0xaa0003f3, 0x7100003f, 0x14000004, 0x2a0803e0, 0xf84107f3, 0xd65f03c0};
    memcpy(p, pre, sizeof pre);
    memcpy(p + 7, vmm_flag_stub_start, words * 4);
    p[7 + back] = vmm_flag_branch((uint64_t)(p + 7 + back), (uint64_t)(p + 4));
    pthread_jit_write_protect_np(1);
    sys_icache_invalidate(p, 0x4000);
    return (answer_fn)p;
}
static uint32_t ask(answer_fn f, const char *name, size_t offset, uint32_t vmm) {
    uint8_t *proc = malloc(0x800); memset(proc, 0x61, 0x800);   // stale bytes after the NUL
    strlcpy((char *)proc + offset, name, 17);
    strlcpy((char *)proc + offset + 17, name, 33);
    void *req[2] = {proc, NULL};
    uint32_t r = f(req, vmm); free(proc); return r;
}

int main(int argc, char **argv) {
    answer_fn f = build_stub();
    const char *yes[] = {"akd", "adid", "App Store", "System Settings", "mobileactivationd",
        "fairplaydeviceidentityd", "CloudKeychainProxy", "TrustedPeersHelper", "identityservicesd", "appstoreagent", "storeuid"};
    const char *no[] = {"sysctl", "ak", "akdx", "xakd", "WindowServer", "bluetoothd", "softwareupdated", "launchd", "App Stor", "App Store Helper", "kernel_task", "Safari"};
    size_t offsets[] = {0x540, 0x5bc, 0x5cc, 0x5e0};
    for (size_t o = 0; o < 4; o++) {
        for (size_t i = 0; i < sizeof yes / sizeof *yes; i++) { CHECK(ask(f, yes[i], offsets[o], 1) == 0); CHECK(ask(f, yes[i], offsets[o], 0) == 0); }
        for (size_t i = 0; i < sizeof no / sizeof *no; i++) { CHECK(ask(f, no[i], offsets[o], 1) == 1); CHECK(ask(f, no[i], offsets[o], 0) == 0); }
    }
    void *noProc[2] = {0}; CHECK(f(noProc, 1) == 1);
    printf("routine: names, non-names, offsets, null proc OK (%zu bytes)\n", (size_t)(vmm_flag_stub_end - vmm_flag_stub_start) * 4);

    for (int a = 1; a < argc; a++) {
        int fd = open(argv[a], O_RDONLY); struct stat st; CHECK(fd >= 0 && !fstat(fd, &st));
        uint8_t *file = mmap(NULL, st.st_size, PROT_READ, MAP_PRIVATE, fd, 0); CHECK(file != MAP_FAILED);
        struct mach_header_64 *h = (void *)file; CHECK(h->magic == MH_MAGIC_64);
        vmm_guest_mapping_t m[64]; size_t n = 0; uint64_t pc = 0;
        uint64_t kernelOff = 0;
        uint8_t *p = (uint8_t *)(h + 1);
        for (uint32_t i = 0; i < h->ncmds; i++, p += ((struct load_command *)p)->cmdsize) {
            struct load_command *lc = (void *)p;
            if (lc->cmd == LC_SEGMENT_64) {
                struct segment_command_64 *s = (void *)p;
                if (!s->vmsize || n == 64) continue;
                uint8_t *mem = calloc(1, s->vmsize); memcpy(mem, file + s->fileoff, MIN(s->filesize, s->vmsize));
                m[n++] = (vmm_guest_mapping_t){mem, s->vmaddr, s->vmsize, 0};
                if (!strcmp(s->segname, "__TEXT_EXEC")) pc = s->vmaddr + 0x8000;
            } else if (lc->cmd == LC_FILESET_ENTRY) {
                struct fileset_entry_command *e = (void *)p;
                if (!strcmp((char *)p + e->entry_id.offset, "com.apple.kernel")) { kernelOff = e->fileoff; pc = e->vmaddr + 0x200000; }
            }
        }
        size_t total = 0; for (size_t i = 0; i < n; i++) total += m[i].size;
        uint8_t *before = malloc(total); size_t o = 0;
        for (size_t i = 0; i < n; i++) { memcpy(before + o, m[i].address, m[i].size); o += m[i].size; }
        vmm_flag_guest_t g = {.mappings = m, .count = n, .translation = {.pageBits = 14}};
        printf("%s fileset=%d\n", strrchr(argv[a], '/') + 1, kernelOff != 0);
        CHECK(vmm_flag_apply(&g, pc) == kVMMFlagApplied);
        // Only one handler word, plus formerly zero words, may differ.
        size_t code = 0, pad = 0; o = 0; uint64_t site = 0;
        for (size_t i = 0; i < n; i++) { for (size_t w = 0; w < m[i].size / 4; w++) {
            uint32_t was = ((uint32_t *)(before + o))[w], now = ((uint32_t *)m[i].address)[w];
            if (was == now) continue;
            if (was) { code++; CHECK(was == 0x1a9f07e8); site = m[i].ipa + 4 * w; } else pad++; }
            o += m[i].size; }
        CHECK(code == 1); CHECK(pad <= (size_t)(vmm_flag_stub_end - vmm_flag_stub_start));
        uint32_t in; CHECK(vmm_flag_read(&g, site, &in, 4));
        uint64_t stub = site + ((int64_t)((int32_t)(in << 6) >> 6)) * 4; uint32_t first, out;
        CHECK(vmm_flag_read(&g, stub, &first, 4) && first == 0x1a9f07e8);
        uint64_t backAt = stub + 4 * (uint64_t)(vmm_flag_stub_back - vmm_flag_stub_start);
        CHECK(vmm_flag_read(&g, backAt, &out, 4));
        CHECK(backAt + ((int64_t)((int32_t)(out << 6) >> 6)) * 4 == site + 4);
        printf("  1 instruction replaced, %zu padding words used, branches land correctly\n", pad);
        CHECK(vmm_flag_apply(&g, pc) == kVMMFlagUnsupported);   // second run changes nothing
        vmm_flag_guest_t none = {.mappings = m, .count = 0, .translation = {.pageBits = 14}};
        CHECK(vmm_flag_apply(&none, pc) == kVMMFlagNotReady);
    }
    puts("PASS"); return 0;
}
