// Experimental: answer "not a virtual machine" to Apple's account services.
//
// XNU's kern.hv_vmm_present sysctl reports whether macOS runs in a VM. The
// account, App Store and activation daemons read it and refuse or divert
// sign-in when it is 1. With the per-VM option on, this changes the answer to
// 0 for the processes named below and leaves it truthful for every other
// caller (display, Bluetooth, software update and the rest).
//
// Nothing on the guest disk changes. The running kernel's sysctl handler gets
// one instruction replaced by a branch to a short routine placed in the unused
// zero padding at the end of the kernel's __TEXT_EXEC segment, so the next
// boot without the option is stock. If anything is not exactly as expected
// (handler shape, key string, a single match, enough padding), nothing is
// written and the guest boots normally.
//
// The handler was read from Apple's macOS 13.2.1 and 27.2 kernels, where its
// 26 instructions are identical apart from the three addresses.

enum {
    kVMMFlagHandlerWords = 26,
    kVMMFlagKeyADRP = 7,     // adrp/add of "vmm-present"
    kVMMFlagKeyADD = 8,
    kVMMFlagCall = 11,       // bl
    kVMMFlagAnswer = 14,     // cset w8, ne
};

static const uint32_t kVMMFlagHandler[kVMMFlagHandlerWords] = {
    0xd503237f, 0xd100c3ff, 0xa9014ff4, 0xa9027bfd, 0x910083fd, 0xaa0303f3,
    0xb9000fff, 0 /* adrp */, 0 /* add */, 0x910033e1, 0x52800082, 0 /* bl */,
    0xb9400fe8, 0x7100011f, 0x1a9f07e8, 0xb9000fe8, 0xf9401668, 0x910033e1,
    0xaa1303e0, 0x52800082, 0xd28d04f1, 0xd73f0911, 0xa9427bfd, 0xa9414ff4,
    0x9100c3ff, 0xd65f0fff,
};

// Runs in the guest kernel in place of `cset w8, ne`. x19 holds the sysctl_req,
// whose first field is the calling proc. x9-x17 are free there: the preceding
// call already clobbered them and nothing reads them before they are set.
// p_comm's offset in struct proc moves between releases (0x5bc-0x5cc on macOS
// 15-27), so the routine looks for a listed name over a small window instead of
// relying on one offset. Names are p_comm's 16-character form.
extern const uint32_t vmm_flag_stub_start[] __asm__("_vmm_flag_stub_start");
extern const uint32_t vmm_flag_stub_back[] __asm__("_vmm_flag_stub_back");
extern const uint32_t vmm_flag_stub_end[] __asm__("_vmm_flag_stub_end");
__asm__(
"    .text\n"
"    .p2align 2\n"
"    .private_extern _vmm_flag_stub_start\n"
"    .private_extern _vmm_flag_stub_back\n"
"    .private_extern _vmm_flag_stub_end\n"
"_vmm_flag_stub_start:\n"
"    cset w8, ne\n"
"    cbz  w8, 8f\n"
"    ldr  x9, [x19]\n"
"    cbz  x9, 8f\n"
"    mov  w10, #0x540\n"
"1:  add  x11, x9, x10\n"            // candidate p_comm
"    adr  x12, 9f\n"
"2:  ldrb w13, [x12]\n"              // next name; empty ends the list
"    cbz  w13, 6f\n"
"    mov  x14, #0\n"
"3:  ldrb w15, [x12, x14]\n"
"    ldrb w16, [x11, x14]\n"
"    cmp  w15, w16\n"
"    b.ne 4f\n"
"    cbz  w15, 7f\n"                 // both ended: whole name matched
"    add  x14, x14, #1\n"
"    b    3b\n"
"4:  ldrb w15, [x12], #1\n"          // skip to the following name
"    cbnz w15, 4b\n"
"    b    2b\n"
"6:  add  w10, w10, #4\n"
"    cmp  w10, #0x600\n"
"    b.ls 1b\n"
"    b    8f\n"
"7:  mov  w8, #0\n"
"_vmm_flag_stub_back:\n"
"8:\n"
"    b    .\n"                       // rewritten to return to the handler
"9:\n"
// Sign-in and account state
"    .asciz \"akd\"\n"
"    .asciz \"adid\"\n"
"    .asciz \"accountsd\"\n"
"    .asciz \"appleaccountd\"\n"
"    .asciz \"amsaccountsd\"\n"
"    .asciz \"AppleIDSettings\"\n"
"    .asciz \"System Settings\"\n"
"    .asciz \"AppSSODaemon\"\n"
"    .asciz \"identityservices\"\n"  // identityservicesd
"    .asciz \"apsd\"\n"
// Device activation
"    .asciz \"mobileactivation\"\n"  // mobileactivationd
"    .asciz \"fairplaydeviceid\"\n"  // fairplaydeviceidentityd
// App Store
"    .asciz \"App Store\"\n"
"    .asciz \"appstoreagent\"\n"
"    .asciz \"appstored\"\n"
"    .asciz \"storeaccountd\"\n"
"    .asciz \"storekitagent\"\n"
"    .asciz \"storedownloadd\"\n"
"    .asciz \"storeassetd\"\n"
"    .asciz \"storeuid\"\n"
"    .asciz \"commerce\"\n"
// iCloud data and its key chain
"    .asciz \"cloudd\"\n"
"    .asciz \"bird\"\n"
"    .asciz \"cdpd\"\n"
"    .asciz \"secd\"\n"
"    .asciz \"CloudKeychainPro\"\n"  // CloudKeychainProxy
"    .asciz \"TrustedPeersHelp\"\n"  // TrustedPeersHelper
"    .byte 0\n"
"    .p2align 2\n"
"_vmm_flag_stub_end:\n");

static bool vmm_flag_matches(const uint32_t *code) {
    for (unsigned i = 0; i < kVMMFlagHandlerWords; ++i)
        if (kVMMFlagHandler[i] && code[i] != kVMMFlagHandler[i]) return false;
    return (code[kVMMFlagKeyADRP] & 0x9f00001f) == 0x90000000 &&
           (code[kVMMFlagKeyADD] & 0xffc003ff) == 0x91000000 &&
           (code[kVMMFlagCall] & 0xfc000000) == 0x94000000;
}

// b <target> at pc, or 0 when out of range.
static uint32_t vmm_flag_branch(uint64_t pc, uint64_t target) {
    int64_t delta = (int64_t)(target - pc);
    if ((delta & 3) || delta < -(INT64_C(1) << 27) || delta >= (INT64_C(1) << 27))
        return 0;
    return 0x14000000u | (uint32_t)(((uint64_t)delta >> 2) & 0x3ffffff);
}

typedef struct {
    const vmm_guest_mapping_t *mappings;
    size_t count;
    guest_policy_translation_t translation;
    uint64_t ttbr1;
} vmm_flag_guest_t;

static bool vmm_flag_read(const vmm_flag_guest_t *guest, uint64_t address,
                          void *output, size_t size) {
    return guest_policy_read_virtual(guest->mappings, guest->count,
        &guest->translation, guest->ttbr1, address, output, size);
}

// Write guest code through the host mapping and drop stale instruction-cache
// lines. Every page is resolved first so a failure cannot leave half a write.
static bool vmm_flag_write(const vmm_flag_guest_t *guest, uint64_t address,
                           const void *input, size_t size) {
    size_t pageSize = (size_t)1 << guest->translation.pageBits;
    for (int pass = 0; pass < 2; ++pass) {
        for (size_t done = 0; done < size;) {
            uint64_t at = address + done;
            size_t chunk = MIN(size - done, pageSize - (size_t)(at & (pageSize - 1)));
            uint8_t *host = guest_policy_translate_virtual(guest->mappings,
                guest->count, &guest->translation, guest->ttbr1, at);
            if (!host) return false;
            if (pass) {
                if (chunk == 4)
                    __atomic_store_n((uint32_t *)host, *(const uint32_t *)
                        ((const uint8_t *)input + done), __ATOMIC_RELEASE);
                else
                    memcpy(host, (const uint8_t *)input + done, chunk);
                sys_icache_invalidate(host, chunk);
            }
            done += chunk;
        }
    }
    return true;
}

// The running kernel's __TEXT_EXEC, from the first Mach-O header below pc.
static bool vmm_flag_find_text(const vmm_flag_guest_t *guest, uint64_t pc,
                               uint64_t *start, uint64_t *size) {
    uint64_t pageSize = UINT64_C(1) << guest->translation.pageBits;
    uint64_t at = pc & ~(pageSize - 1);
    for (uint64_t n = 0; n < UINT64_C(128) * 1024 * 1024 / pageSize;
         ++n, at -= pageSize) {
        struct mach_header_64 header;
        if (!vmm_flag_read(guest, at, &header, sizeof(header)) ||
            header.magic != MH_MAGIC_64 || header.cputype != CPU_TYPE_ARM64 ||
            (header.filetype != MH_EXECUTE && header.filetype != MH_FILESET) ||
            !header.ncmds || header.ncmds >= 1000 ||
            header.sizeofcmds > 1024 * 1024)
            continue;
        uint8_t *commands = malloc(header.sizeofcmds);
        if (!commands) return false;
        uint64_t text = 0, execute = 0, executeSize = 0;
        if (vmm_flag_read(guest, at + sizeof(header), commands,
                          header.sizeofcmds)) {
            size_t offset = 0;
            for (uint32_t i = 0; i < header.ncmds; ++i) {
                if (header.sizeofcmds - offset < sizeof(struct load_command)) break;
                const struct load_command *command =
                    (const void *)(commands + offset);
                if (command->cmdsize < sizeof(*command) ||
                    command->cmdsize > header.sizeofcmds - offset) break;
                if (command->cmd == LC_SEGMENT_64 &&
                    command->cmdsize >= sizeof(struct segment_command_64)) {
                    const struct segment_command_64 *segment =
                        (const void *)command;
                    if (!strncmp(segment->segname, "__TEXT", 16))
                        text = segment->vmaddr;
                    else if (!strncmp(segment->segname, "__TEXT_EXEC", 16)) {
                        execute = segment->vmaddr;
                        executeSize = segment->vmsize;
                    }
                }
                offset += command->cmdsize;
            }
        }
        free(commands);
        if (!text || !execute) continue;
        *start = execute + (at - text);
        *size = executeSize & ~UINT64_C(3);
        return *size >= 4096 && *size <= UINT64_C(64) * 1024 * 1024;
    }
    return false;
}

typedef enum {
    kVMMFlagNotReady,      // kernel pages not resolvable yet; worth retrying
    kVMMFlagUnsupported,   // kernel found, but not as expected; left alone
    kVMMFlagApplied,
} vmm_flag_result_t;

static vmm_flag_result_t vmm_flag_apply(const vmm_flag_guest_t *guest,
                                        uint64_t pc) {
    uint64_t start = 0, size = 0;
    if (!vmm_flag_find_text(guest, pc, &start, &size)) return kVMMFlagNotReady;
    uint8_t *text = malloc((size_t)size);
    if (!text) return kVMMFlagUnsupported;
    if (!vmm_flag_read(guest, start, text, (size_t)size)) {
        free(text);
        return kVMMFlagNotReady;
    }
    const uint32_t *words = (const uint32_t *)text;
    size_t count = (size_t)size / 4, match = 0;
    unsigned matches = 0;
    for (size_t i = 0; i + kVMMFlagHandlerWords <= count; ++i) {
        if (words[i] != kVMMFlagHandler[0] || !vmm_flag_matches(words + i))
            continue;
        uint32_t add = words[i + kVMMFlagKeyADD];
        uint64_t key = guest_policy_decode_adrp(
            start + 4 * (i + kVMMFlagKeyADRP), words[i + kVMMFlagKeyADRP]) +
            ((add >> 10) & 0xfff);
        char name[sizeof("vmm-present")];
        if (!vmm_flag_read(guest, key, name, sizeof(name)) ||
            memcmp(name, "vmm-present", sizeof(name)))
            continue;
        match = i;
        ++matches;
    }
    size_t zeros = 0;
    while (zeros < count && !words[count - 1 - zeros]) ++zeros;
    free(text);

    size_t stubWords = (size_t)(vmm_flag_stub_end - vmm_flag_stub_start);
    // Leave a gap after the last real instruction: a zero word can belong to
    // the data that ends the section.
    if (matches != 1 || zeros < stubWords + 32) {
        logf_("[AccountCompat] not applied: handler matches=%u padding=%zu needed=%zu",
              matches, zeros * 4, (stubWords + 32) * 4);
        return kVMMFlagUnsupported;
    }
    uint64_t answer = start + 4 * (match + kVMMFlagAnswer);
    uint64_t stub = start + 4 * (count - stubWords);
    size_t back = (size_t)(vmm_flag_stub_back - vmm_flag_stub_start);
    uint32_t enter = vmm_flag_branch(answer, stub);
    uint32_t leave = vmm_flag_branch(stub + 4 * back, answer + 4);
    uint32_t *code = malloc(stubWords * 4);
    bool ok = code && enter && leave;
    if (ok) {
        memcpy(code, vmm_flag_stub_start, stubWords * 4);
        code[back] = leave;
        // The routine must be complete before the branch makes it reachable.
        ok = vmm_flag_write(guest, stub, code, stubWords * 4);
        __sync_synchronize();
        ok = ok && vmm_flag_write(guest, answer, &enter, sizeof(enter));
    }
    free(code);
    logf_("[AccountCompat] %s handler=0x%llx routine=0x%llx",
          ok ? "applied" : "not applied: kernel text is not writable",
          (unsigned long long)answer, (unsigned long long)stub);
    return ok ? kVMMFlagApplied : kVMMFlagUnsupported;
}
