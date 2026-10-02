#include <ruby.h>
#include <limits.h>
#include <stdint.h>

/* This bridge is intentionally pinned to CRuby 4.0.7 and a 64-bit VALUE ABI. */
_Static_assert(sizeof(VALUE) == 8 && sizeof(long) == 8, "64-bit Ruby ABI required");
static ID operators[8];

static void tumbler_init_operators(void) {
    const char *names[] = {"+", "-", "*", "<", "<=", ">", ">=", "=="};
    for (int i = 0; i < 8; ++i) operators[i] = rb_intern(names[i]);
}

VALUE tumbler_integer(int64_t number) { return LL2NUM(number); }
VALUE tumbler_nil(void) { return Qnil; }
VALUE tumbler_boolean(int truth) { return truth ? Qtrue : Qfalse; }
int tumbler_truthy(VALUE value) { return RTEST(value); }
void tumbler_safepoint(void) { rb_thread_check_ints(); }

int tumbler_fast_eligible(int argc, const VALUE *argv, unsigned mask) {
    for (int i = 0; i < argc; ++i) if (!RB_FIXNUM_P(argv[i])) return 0;
    for (int op = 0; op < 8; ++op) {
        if ((mask & (1u << op)) &&
            (!rb_method_basic_definition_p(rb_cInteger, operators[op]) ||
             !rb_method_boundp(rb_cInteger, operators[op], 3))) return 0;
    }
    return 1;
}

/* Called only with a proven immediate result; this cannot allocate or call Ruby. */
VALUE tumbler_immediate(int64_t number, int kind) {
    if (kind == 1) return Qnil;
    if (kind == 2) return number ? Qtrue : Qfalse;
    return LONG2FIX((long)number);
}

VALUE tumbler_send(VALUE receiver, VALUE argument, int operator) {
    /* Recheck on every operation: Ruby callbacks/interrupts can change methods. */
    if (RB_FIXNUM_P(receiver) && RB_FIXNUM_P(argument) &&
        rb_method_basic_definition_p(rb_cInteger, operators[operator]) &&
        /* CRuby's boundp flags 3 exclude private and protected definitions. */
        rb_method_boundp(rb_cInteger, operators[operator], 3)) {
        long left = FIX2LONG(receiver), right = FIX2LONG(argument), result;
        int overflow = 0;
        switch (operator) {
            case 0: overflow = __builtin_add_overflow(left, right, &result); break;
            case 1: overflow = __builtin_sub_overflow(left, right, &result); break;
            case 2: overflow = __builtin_mul_overflow(left, right, &result); break;
            case 3: return left < right ? Qtrue : Qfalse;
            case 4: return left <= right ? Qtrue : Qfalse;
            case 5: return left > right ? Qtrue : Qfalse;
            case 6: return left >= right ? Qtrue : Qfalse;
            case 7: return left == right ? Qtrue : Qfalse;
        }
        /* LONG2NUM also boxes results that exceed Ruby's narrower Fixnum range. */
        if (!overflow) return LONG2NUM(result);
    }
    VALUE result = rb_funcallv_public(receiver, operators[operator], 1, &argument);
    RB_GC_GUARD(receiver);
    RB_GC_GUARD(argument);
    return result;
}

struct tumbler_frame {
    VALUE *slots;
    size_t count;
    size_t registered;
    VALUE *argv;
    int argc;
    const size_t *param_slots;
    VALUE (*body)(VALUE *slots);
};

static VALUE tumbler_execute(VALUE pointer) {
    struct tumbler_frame *frame = (struct tumbler_frame *)pointer;
    for (size_t i = 0; i < frame->count; ++i) {
        rb_gc_register_address(&frame->slots[i]);
        frame->registered++;
    }
    for (int i = 0; i < frame->argc; ++i) frame->slots[frame->param_slots[i]] = frame->argv[i];
    return frame->body(frame->slots);
}

static VALUE tumbler_cleanup(VALUE pointer) {
    struct tumbler_frame *frame = (struct tumbler_frame *)pointer;
    for (size_t i = 0; i < frame->registered; ++i) rb_gc_unregister_address(&frame->slots[i]);
    return Qnil;
}
