/* Untimed API counts, restricted to callers inside actual Tumbler units.
   dladdr and symbol interposition perturb execution: never use this in timings. */
#define _GNU_SOURCE 1
#include <ruby.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

static unsigned long ancestors, basic, proc, fcall_kw, public_kw;
static VALUE (*real_ancestors)(VALUE);
static int (*real_basic)(VALUE, ID);
static VALUE (*real_proc)(VALUE, int, const VALUE *, VALUE);
static VALUE (*real_fcall_kw)(VALUE, ID, int, const VALUE *, int);
static VALUE (*real_public_kw)(VALUE, ID, int, const VALUE *, int);

__attribute__((constructor)) static void prepare(void) {
    real_ancestors = dlsym(RTLD_NEXT, "rb_mod_ancestors");
    real_basic = dlsym(RTLD_NEXT, "rb_method_basic_definition_p");
    real_proc = dlsym(RTLD_NEXT, "rb_proc_call_with_block");
    real_fcall_kw = dlsym(RTLD_NEXT, "rb_funcallv_kw");
    real_public_kw = dlsym(RTLD_NEXT, "rb_funcallv_public_kw");
    if (!real_ancestors || !real_basic || !real_proc || !real_fcall_kw || !real_public_kw) abort();
}

static int native_caller(void *address) {
    Dl_info info;
    return dladdr(address, &info) && info.dli_fname && strstr(info.dli_fname, "/tumbler_class.so");
}

VALUE rb_mod_ancestors(VALUE receiver) {
    if (native_caller(__builtin_return_address(0))) ancestors++;
    return real_ancestors(receiver);
}
/* Do not interpose rb_method_boundp: its exact address anchors the existing
   ELF lookup proof, so replacing it would correctly disable tag fusion. */
int rb_method_basic_definition_p(VALUE receiver, ID method) {
    if (native_caller(__builtin_return_address(0))) basic++;
    return real_basic(receiver, method);
}
VALUE rb_proc_call_with_block(VALUE receiver, int argc, const VALUE *argv, VALUE block) {
    if (native_caller(__builtin_return_address(0))) proc++;
    return real_proc(receiver, argc, argv, block);
}
VALUE rb_funcallv_kw(VALUE receiver, ID method, int argc, const VALUE *argv, int kw) {
    if (native_caller(__builtin_return_address(0))) fcall_kw++;
    return real_fcall_kw(receiver, method, argc, argv, kw);
}
VALUE rb_funcallv_public_kw(VALUE receiver, ID method, int argc, const VALUE *argv, int kw) {
    if (native_caller(__builtin_return_address(0))) public_kw++;
    return real_public_kw(receiver, method, argc, argv, kw);
}

static VALUE reset(VALUE module) {
    (void)module;
    ancestors = basic = proc = fcall_kw = public_kw = 0;
    return Qnil;
}
static VALUE snapshot(VALUE module) {
    (void)module;
    VALUE hash = rb_hash_new();
#define FIELD(name, value) rb_hash_aset(hash, ID2SYM(rb_intern(name)), ULONG2NUM(value))
    FIELD("ancestors", ancestors);
    FIELD("method_basic", basic); FIELD("proc", proc);
    FIELD("fcall_kw", fcall_kw); FIELD("public_kw", public_kw);
#undef FIELD
    return hash;
}
void Init_cruby_call_probe(void) {
    VALUE module = rb_define_module("TumblerCRubyCallProbe");
    rb_define_singleton_method(module, "reset", reset, 0);
    rb_define_singleton_method(module, "snapshot", snapshot, 0);
}
