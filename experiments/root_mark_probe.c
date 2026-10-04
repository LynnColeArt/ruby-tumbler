/* Untimed LD_PRELOAD diagnostic only; never loaded in benchmark processes.
   Verify that actual GC calls mark through the compiled unit's typed owner,
   rather than allowing conservative C-stack scanning to mask a dead dmark. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static void (*real_mark)(uintptr_t);
static unsigned long native_marks;
__attribute__((constructor)) static void prepare(void) {
    real_mark = (void (*)(uintptr_t))dlsym(RTLD_NEXT, "rb_gc_mark");
    if (!real_mark) abort();
}
void rb_gc_mark(uintptr_t value) {
    Dl_info info;
    if (dladdr(__builtin_return_address(0), &info) && info.dli_fname) {
        const char *name = strrchr(info.dli_fname, '/');
        if (strcmp(name ? name + 1 : info.dli_fname, "tumbler_class.so") == 0) native_marks++;
    }
    real_mark(value);
}
__attribute__((destructor)) static void finish(void) {
    fprintf(stderr, "TUMBLER_ROOT_PROBE {\"native_mark_calls\":%lu}\n", native_marks);
}
