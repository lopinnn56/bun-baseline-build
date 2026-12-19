// LD_PRELOAD shim that forces an IR-PGO profile flush in a bun binary.
//
// Why this exists
// ---------------
// Clang's instrumentation (-fprofile-generate) links compiler-rt's profile
// runtime, which writes the .profraw from an `atexit` handler. bun never runs
// atexit handlers: it finishes through `quick_exit()` (see
// -Wl,--wrap=quick_exit in scripts/build/flags.ts and
// src/jsc/bindings/workaround-missing-symbols.cpp), and quick_exit only walks
// the `at_quick_exit` list. Reproduced on a stock bun 1.5.0 build:
//
//   $ LD_PRELOAD=atexit_probe.so bun -e '1'
//   ctor ran          <- a constructor in the preload lib runs
//                     <- ...but its atexit handler never does
//
// So an instrumented bun runs fine and leaves /work/pgo completely empty,
// which is exactly how run 50561319173 died ("*.profraw: No such file or
// directory"). No build flag can fix that: the profile has to be flushed from
// inside the process, before quick_exit tears it down.
//
// What it does
// ------------
// Interposes quick_exit()/_exit() and, before forwarding to libc, calls
// compiler-rt's `__llvm_profile_write_file()`.
//
// That symbol is `GLOBAL HIDDEN` in libclang_rt.profile (checked with
// `readelf -s`), so it is absent from .dynsym and invisible to dlsym(). It is,
// however, in the unstripped binary's .symtab — so this file locates its own
// executable, walks .symtab/.strtab and computes the address from the load bias
// read out of /proc/self/maps.
//
// Build:  cc -shared -fPIC -O2 -o pgo-flush.so ci/pgo-flush.c -ldl
// Use:    LD_PRELOAD=.../pgo-flush.so LLVM_PROFILE_FILE=/work/pgo/%p-%m.profraw
//           build/pgo-gen/bun ci/pgo-train.mjs
//
// Failure is deliberately non-fatal for the training run itself: if the symbols
// or the ELF cannot be found, the shim says so on stderr and lets the process
// exit normally. ci/build-arch.sh turns "no .profraw after training" into a hard
// error with diagnostics.

#define _GNU_SOURCE

#include <dlfcn.h>
#include <elf.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define SHIM_TAG "[pgo-flush] "

/* 1 = one line per flush, 0 = silent. Set with PGO_FLUSH_VERBOSE=0. */
static int verbose = 1;

static const char *exe_path(void)
{
    static char buf[PATH_MAX];
    static int done;
    if (!done) {
        ssize_t n = readlink("/proc/self/exe", buf, sizeof buf - 1);
        if (n <= 0) {
            buf[0] = 0;
        } else {
            buf[n] = 0;
        }
        done = 1;
    }
    return buf;
}

/* Start address of the executable's first mapping: 0 for ET_EXEC, the load bias
 * for a PIE/ET_DYN. Symbols in .symtab are relative to this. */
static void *load_bias(void)
{
    const char *exe = exe_path();
    if (!exe[0]) return NULL;
    FILE *f = fopen("/proc/self/maps", "r");
    if (!f) return NULL;
    char line[4096];
    void *base = NULL;
    while (fgets(line, sizeof line, f)) {
        if (!strstr(line, exe)) continue;
        /* "<start>-<end> <perms> <offset> <dev> <inode> <path>" — the first
         * mapping of the file (offset 0) begins at the load bias. */
        unsigned long start, end, offset;
        char perms[8], dev[16];
        if (sscanf(line, "%lx-%lx %7s %lx %15s", &start, &end, perms, &offset, dev) == 5 && offset == 0) {
            base = (void *)(uintptr_t)start;
            break;
        }
    }
    fclose(f);
    return base;
}

/* Address of a symbol in our own (unstripped) executable, or NULL. */
static void *own_symbol(const char *want)
{
    void *bias = load_bias();
    int fd = open("/proc/self/exe", O_RDONLY);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < (off_t)sizeof(Elf64_Ehdr)) {
        close(fd);
        return NULL;
    }
    void *map = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (map == MAP_FAILED) return NULL;

    void *result = NULL;
    const char *base = map;
    const Elf64_Ehdr *eh = (const Elf64_Ehdr *)base;
    if (memcmp(eh->e_ident, ELFMAG, SELFMAG) == 0 && eh->e_ident[EI_CLASS] == ELFCLASS64 &&
        eh->e_shoff && (off_t)(eh->e_shoff + (off_t)eh->e_shnum * (off_t)eh->e_shentsize) <= st.st_size) {
        const Elf64_Shdr *sh = (const Elf64_Shdr *)(base + eh->e_shoff);
        for (int i = 0; i < eh->e_shnum && !result; i++) {
            /* .symtab is where a bun-profile keeps everything; .dynsym is the
             * fallback for a binary that exported the runtime. */
            if ((sh[i].sh_type != SHT_SYMTAB && sh[i].sh_type != SHT_DYNSYM) || !sh[i].sh_link) continue;
            const Elf64_Sym *sym = (const Elf64_Sym *)(base + sh[i].sh_offset);
            const char *str = base + sh[sh[i].sh_link].sh_offset;
            size_t count = sh[i].sh_size / sizeof *sym;
            for (size_t j = 0; j < count; j++) {
                if (!sym[j].st_name || sym[j].st_shndx == SHN_UNDEF) continue;
                if (strcmp(str + sym[j].st_name, want) != 0) continue;
                uint64_t value = sym[j].st_value;
                result = (void *)(uintptr_t)(eh->e_type == ET_EXEC ? value : (uint64_t)(uintptr_t)bias + value);
                break;
            }
        }
    }
    munmap(map, (size_t)st.st_size);
    return result;
}

/* compiler-rt writes every counter into the file named by LLVM_PROFILE_FILE.
 * Idempotent-guarded so that a flush triggered from quick_exit() cannot recurse
 * if the runtime itself bails out through quick_exit(). */
static void flush_profiles(void)
{
    /* A second flush from the same process would rewrite the same
     * LLVM_PROFILE_FILE and truncate the counters already written. */
    static int flushed;
    static int in_flush;
    if (flushed || in_flush) return;
    in_flush = 1;

    const char *env = getenv("PGO_FLUSH_VERBOSE");
    if (env && env[0] == '0') verbose = 0;

    void *write_file = own_symbol("__llvm_profile_write_file");
    if (!write_file) {
        void *dump = own_symbol("__llvm_profile_dump");
        if (!dump) {
            if (verbose) fputs(SHIM_TAG "no __llvm_profile_write_file in .symtab; binary is not instrumented\n", stderr);
            in_flush = 0;
            return;
        }
        write_file = dump;
    }

    int ret = ((int (*)(void))write_file)();
    if (verbose) fprintf(stderr, SHIM_TAG "flushed profile (write_file=%p ret=%d)\n", write_file, ret);
    if (ret == 0) flushed = 1;
    in_flush = 0;
}

__attribute__((constructor)) static void shim_init(void)
{
    static int announced;
    if (announced) return;
    announced = 1;
    if (verbose) fprintf(stderr, SHIM_TAG "loaded for %s\n", exe_path());
}

void quick_exit(int code)
{
    static void (*real)(int);
    if (!real) real = (void (*)(int))dlsym(RTLD_NEXT, "quick_exit");
    flush_profiles();
    if (real) {
        real(code);
    }
    _exit(code);
    __builtin_unreachable();
}

void _exit(int code)
{
    static void (*real)(int);
    if (!real) real = (void (*)(int))dlsym(RTLD_NEXT, "_exit");
    flush_profiles();
    if (real) {
        real(code);
    }
    /* Fallback: raw exit_group. */
    __asm__ volatile("syscall" ::"a"(231), "D"(code) : "rcx", "r11", "memory");
    __builtin_unreachable();
}

/* bun also wraps quick_exit internally (__wrap_quick_exit -> dlsym(RTLD_NEXT)).
 * Covers builds where that wrapper is absent or fails to resolve. */
void _Exit(int code)
{
    quick_exit(code);
}
