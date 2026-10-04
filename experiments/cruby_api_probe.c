/* Diagnostic boundary kernels. No compiler/runtime behavior is changed. */
#include <ruby.h>

static VALUE run(VALUE module, VALUE receiver, VALUE symbol, VALUE kind, VALUE iterations) {
    (void)module;
    ID method = SYM2ID(symbol), operation = SYM2ID(kind);
    long count = NUM2LONG(iterations);
    volatile VALUE result = Qnil;
    if (operation == rb_intern("public_kw")) {
        for (long i = 0; i < count; i++) result = rb_funcallv_public_kw(receiver, method, 0, NULL, RB_NO_KEYWORDS);
    } else if (operation == rb_intern("public")) {
        for (long i = 0; i < count; i++) result = rb_funcallv_public(receiver, method, 0, NULL);
    } else if (operation == rb_intern("guarded_public_kw")) {
        for (long i = 0; i < count; i++) {
            if (rb_method_boundp(CLASS_OF(receiver), method, 3) != 1) rb_raise(rb_eRuntimeError, "expected public method");
            result = rb_funcallv_public_kw(receiver, method, 0, NULL, RB_NO_KEYWORDS);
        }
    } else if (operation == rb_intern("guarded_public")) {
        for (long i = 0; i < count; i++) {
            if (rb_method_boundp(CLASS_OF(receiver), method, 3) != 1) rb_raise(rb_eRuntimeError, "expected public method");
            result = rb_funcallv_public(receiver, method, 0, NULL);
        }
    } else if (operation == rb_intern("fcall_kw")) {
        for (long i = 0; i < count; i++) result = rb_funcallv_kw(receiver, method, 0, NULL, RB_NO_KEYWORDS);
    } else if (operation == rb_intern("fcall")) {
        for (long i = 0; i < count; i++) result = rb_funcallv(receiver, method, 0, NULL);
    } else if (operation == rb_intern("proc")) {
        for (long i = 0; i < count; i++) result = rb_proc_call_with_block(receiver, 0, NULL, Qnil);
    } else if (operation == rb_intern("ancestors")) {
        for (long i = 0; i < count; i++) result = rb_mod_ancestors(receiver);
    } else if (operation == rb_intern("shadow")) {
        for (long i = 0; i < count; i++) result = rb_const_defined_from(receiver, method) ? Qtrue : Qfalse;
    } else if (operation == rb_intern("shadow_array")) {
        for (long i = 0; i < count; i++) {
            volatile VALUE ancestors = rb_mod_ancestors(receiver);
            result = Qfalse;
            for (long j = 0; j < RARRAY_LEN(ancestors); j++) {
                VALUE scope = rb_ary_entry(ancestors, j);
                if (scope == rb_cObject) break;
                if (rb_const_defined_at(scope, method)) { result = Qtrue; break; }
            }
            RB_GC_GUARD(ancestors);
        }
    } else {
        rb_raise(rb_eArgError, "unknown boundary operation");
    }
    RB_GC_GUARD(result);
    return result;
}

void Init_cruby_api_probe(void) {
    VALUE module = rb_define_module("TumblerCRubyAPIProbe");
    rb_define_singleton_method(module, "run", run, 4);
}
