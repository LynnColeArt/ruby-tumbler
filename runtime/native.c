#include <ruby.h>
#include <ruby/encoding.h>
#include <limits.h>
#include <stdint.h>
#include <string.h>

/* This bridge is intentionally pinned to CRuby 4.0.7 and a 64-bit VALUE ABI. */
_Static_assert(sizeof(VALUE) == 8 && sizeof(long) == 8, "64-bit Ruby ABI required");
static ID operators[8];
static ID string_bytesize;

static void tumbler_init_operators(void) {
    const char *names[] = {"+", "-", "*", "<", "<=", ">", ">=", "=="};
    for (int i = 0; i < 8; ++i) operators[i] = rb_intern(names[i]);
    string_bytesize = rb_intern("bytesize");
}

VALUE tumbler_integer(int64_t number) { return LL2NUM(number); }
VALUE tumbler_nil(void) { return Qnil; }
VALUE tumbler_boolean(int truth) { return truth ? Qtrue : Qfalse; }
int tumbler_truthy(VALUE value) { return RTEST(value); }
void tumbler_safepoint(void) { rb_thread_check_ints(); }

VALUE tumbler_literal(int index, int mutable) {
    VALUE value = literal_values[index];
    return mutable ? rb_str_dup(value) : value;
}

VALUE tumbler_stringify(VALUE value) {
    VALUE result = rb_obj_as_string(value);
    RB_GC_GUARD(value);
    return result;
}

/* Preserve arbitrary receiver dispatch, visibility, method_missing, and effects
 * in the generic body. A length shortcut belongs only in a proven region. */
VALUE tumbler_bytesize(VALUE receiver) {
    VALUE result = rb_funcallv_public(receiver, string_bytesize, 0, NULL);
    RB_GC_GUARD(receiver);
    return result;
}

VALUE tumbler_interpolate(VALUE *slots, int count, const int *indices) {
    volatile VALUE pinned[64];
    long capacity = 1;
    for (int i = 0; i < count; ++i) {
        pinned[i] = slots[indices[i]];
        long length = RSTRING_LEN(pinned[i]);
        if (length > LONG_MAX - capacity) rb_raise(rb_eArgError, "string size too big");
        capacity += length;
    }
    /* Match CRuby concatstrings: convert every piece first, then append in order.
     * Use its encoding-aware buffer API, including US-ASCII encoding promotion. */
    volatile VALUE output = rb_str_buf_new(capacity);
    rb_enc_set_index(output, rb_enc_get_index(pinned[0]));
    int ascii = rb_usascii_encindex();
    for (int i = 0; i < count; ++i) {
        int encoding = rb_enc_get_index(pinned[i]);
        rb_str_buf_append(output, pinned[i]);
        if (encoding != ascii && rb_enc_get_index(output) == ascii)
            rb_enc_set_index(output, encoding);
    }
    for (int i = 0; i < count; ++i) RB_GC_GUARD(pinned[i]);
    RB_GC_GUARD(output);
    return output;
}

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

VALUE tumbler_concat_parts(int count, const VALUE *parts, int uses_plus) {
    if (count < 3 || count > 16) return Qundef;
    /* Explicit stack stores pin input aliases during compacting collection. */
    volatile VALUE pinned[16];
    for (int i = 0; i < count; ++i) pinned[i] = parts[i];
    if (uses_plus && (!rb_method_basic_definition_p(rb_cString, operators[0]) ||
        !rb_method_boundp(rb_cString, operators[0], 3))) return Qundef;
    rb_encoding *encoding = NULL;
    long total = 0;
    enum ruby_coderange_type coderange = RUBY_ENC_CODERANGE_7BIT;
    for (int i = 0; i < count; ++i) {
        VALUE part = pinned[i];
        /* CLASS_OF rejects subclasses and singleton-class overrides. */
        if (!RB_TYPE_P(part, T_STRING) || CLASS_OF(part) != rb_cString) return Qundef;
        rb_encoding *current = rb_enc_get(part);
        if (rb_enc_dummy_p(current) || (encoding && encoding != current)) return Qundef;
        encoding = current;
        int range = rb_enc_str_coderange(part);
        if (range != RUBY_ENC_CODERANGE_7BIT && range != RUBY_ENC_CODERANGE_VALID) return Qundef;
        coderange = RB_ENC_CODERANGE_AND(coderange, range);
        long length = RSTRING_LEN(part);
        if (length > LONG_MAX - total) return Qundef;
        total += length;
    }
    /* No raw input pointers survive allocation: compaction may move embedded data. */
    VALUE output = rb_enc_str_new(NULL, total, encoding);
    char *destination = RSTRING_PTR(output);
    for (int i = 0; i < count; ++i) {
        long length = RSTRING_LEN(pinned[i]);
        memcpy(destination, RSTRING_PTR(pinned[i]), (size_t)length);
        destination += length;
    }
    RB_ENC_CODERANGE_SET(output, coderange);
    /* Keep every input visible to conservative stack scanning across allocation. */
    for (int i = 0; i < count; ++i) {
        RB_GC_GUARD(pinned[i]);
    }
    RB_GC_GUARD(output);
    return output;
}

/* Compiler-only descriptions of original construction points. These are static
 * data, not allocated Ruby objects. Even discarded constructions need guards. */
struct tumbler_string_check {
    unsigned char count;
    unsigned char reserve;
    unsigned char pieces[16];
};

VALUE tumbler_materialize_strings(int atom_count, const VALUE *atoms,
        int check_count, const struct tumbler_string_check *checks,
        int output_count, const unsigned char *output_pieces, int uses_plus, int bytesize_only) {
    volatile VALUE pinned[64];
    long lengths[64];
    int ranges[64];
    for (int i = 0; i < atom_count; ++i) pinned[i] = atoms[i];
    if (bytesize_only && (!rb_method_basic_definition_p(rb_cString, string_bytesize) ||
        !rb_method_boundp(rb_cString, string_bytesize, 3))) return Qundef;
    if (uses_plus && (!rb_method_basic_definition_p(rb_cString, operators[0]) ||
        !rb_method_boundp(rb_cString, operators[0], 3))) return Qundef;
    rb_encoding *encoding = NULL;
    for (int i = 0; i < atom_count; ++i) {
        VALUE part = pinned[i];
        if (!RB_TYPE_P(part, T_STRING) || CLASS_OF(part) != rb_cString) return Qundef;
        rb_encoding *current = rb_enc_get(part);
        if (rb_enc_dummy_p(current) || (encoding && encoding != current)) return Qundef;
        encoding = current;
        ranges[i] = rb_enc_str_coderange(part);
        if (ranges[i] != RUBY_ENC_CODERANGE_7BIT && ranges[i] != RUBY_ENC_CODERANGE_VALID)
            return Qundef;
        lengths[i] = RSTRING_LEN(part);
    }
    /* A failing original intermediate must not disappear just because its
     * result is dead. Bail out BEFORE effects; the generic body raises in order. */
    for (int i = 0; i < check_count; ++i) {
        long total = checks[i].reserve;
        for (int j = 0; j < checks[i].count; ++j) {
            long length = lengths[checks[i].pieces[j]];
            if (length > LONG_MAX - total) return Qundef;
            total += length;
        }
    }
    long total = 0;
    enum ruby_coderange_type coderange = RUBY_ENC_CODERANGE_7BIT;
    for (int i = 0; i < output_count; ++i) {
        int atom = output_pieces[i];
        if (lengths[atom] > LONG_MAX - total) return Qundef;
        total += lengths[atom];
        coderange = RB_ENC_CODERANGE_AND(coderange, ranges[atom]);
    }
    if (bytesize_only) {
        /* No String or byte buffer. LONG2NUM preserves heap Integer results too. */
        VALUE result = LONG2NUM(total);
        for (int i = 0; i < atom_count; ++i) RB_GC_GUARD(pinned[i]);
        return result;
    }
    VALUE output = rb_enc_str_new(NULL, total, encoding);
    char *destination = RSTRING_PTR(output);
    for (int i = 0; i < output_count; ++i) {
        int atom = output_pieces[i];
        memcpy(destination, RSTRING_PTR(pinned[atom]), (size_t)lengths[atom]);
        destination += lengths[atom];
    }
    RB_ENC_CODERANGE_SET(output, coderange);
    for (int i = 0; i < atom_count; ++i) RB_GC_GUARD(pinned[i]);
    RB_GC_GUARD(output);
    return output;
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
