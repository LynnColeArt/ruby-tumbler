#include <ruby.h>
#include <ruby/encoding.h>
#include <limits.h>
#include <stdint.h>
#include <string.h>

/* This bridge is intentionally pinned to CRuby 4.0.7 and a 64-bit VALUE ABI. */
_Static_assert(sizeof(VALUE) == 8 && sizeof(long) == 8, "64-bit Ruby ABI required");
static ID operators[8];
static ID string_bytesize;
static ID string_byteslice;
static ID string_getbyte;
static ID integer_to_s;
static ID tumbler_method_ids[TUMBLER_CALL_COUNT];

/* The rooted literal pool is frozen. Byte length, encoding, and code range are
 * initialized once; class checks and mutable method dependencies stay dynamic. */
struct tumbler_literal_metadata {
    long length;
    int range, dummy;
    rb_encoding *encoding;
};
static struct tumbler_literal_metadata literal_metadata[TUMBLER_LITERAL_COUNT];

static void tumbler_init_operators(void) {
    const char *names[] = {"+", "-", "*", "<", "<=", ">", ">=", "=="};
    for (int i = 0; i < 8; ++i) operators[i] = rb_intern(names[i]);
    string_bytesize = rb_intern("bytesize");
    string_byteslice = rb_intern("byteslice");
    string_getbyte = rb_intern("getbyte");
    integer_to_s = rb_intern("to_s");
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

VALUE tumbler_byteslice(VALUE receiver, VALUE offset, VALUE count) {
    VALUE arguments[] = {offset, count};
    VALUE result = rb_funcallv_public(receiver, string_byteslice, 2, arguments);
    RB_GC_GUARD(receiver);
    return result;
}

VALUE tumbler_getbyte(VALUE receiver, VALUE position) {
    VALUE result = rb_funcallv_public(receiver, string_getbyte, 1, &position);
    RB_GC_GUARD(receiver);
    return result;
}

VALUE tumbler_call(VALUE receiver, int method, VALUE *slots, int count, const int *indices) {
    VALUE arguments[16];
    for (int i = 0; i < count; ++i) arguments[i] = slots[indices[i]];
    /* Implicit and literal-self sends allow private/protected methods in Ruby.
     * Re-dispatch every call; conversion in an earlier call may replace a later
     * method. Receiver/arguments stay rooted in the caller's registered slots. */
    VALUE result = rb_funcallv(receiver, tumbler_method_ids[method], count, arguments);
    RB_GC_GUARD(receiver);
    return result;
}

VALUE tumbler_array(VALUE *slots, int count, const int *indices) {
    VALUE values[16];
    for (int i = 0; i < count; ++i) values[i] = slots[indices[i]];
    return rb_ary_new_from_values(count, values);
}

VALUE tumbler_hash(VALUE *slots, int count, const int *indices) {
    volatile VALUE hash = rb_hash_new();
    for (int i = 0; i < count; i += 2)
        rb_hash_aset(hash, slots[indices[i]], slots[indices[i + 1]]);
    RB_GC_GUARD(hash);
    return hash;
}

VALUE tumbler_to_s(VALUE receiver) {
    VALUE result = rb_funcallv_public(receiver, integer_to_s, 0, NULL);
    RB_GC_GUARD(receiver);
    return result;
}

static int tumbler_builtin_decimal(void) {
    return rb_method_basic_definition_p(rb_cInteger, integer_to_s) &&
           rb_method_boundp(rb_cInteger, integer_to_s, 3);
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

/* Allocation-free validation shared by String and scalar consumers. Callers
 * retain/pin the VALUEs if a later operation can allocate. */
static int tumbler_check_strings(int atom_count, const VALUE *atoms,
        int check_count, const struct tumbler_string_check *checks,
        const int *literal_indices, int uses_plus, int uses_bytesize, long *lengths, int *ranges,
        rb_encoding **output_encoding) {
    if (uses_bytesize && (!rb_method_basic_definition_p(rb_cString, string_bytesize) ||
        !rb_method_boundp(rb_cString, string_bytesize, 3))) return 0;
    if (uses_plus && (!rb_method_basic_definition_p(rb_cString, operators[0]) ||
        !rb_method_boundp(rb_cString, operators[0], 3))) return 0;
    rb_encoding *encoding = NULL;
    for (int i = 0; i < atom_count; ++i) {
        VALUE part = atoms[i];
        if (!RB_TYPE_P(part, T_STRING) || CLASS_OF(part) != rb_cString) return 0;
        int literal = literal_indices[i];
        rb_encoding *current;
        int dummy;
        if (literal >= 0) {
            const struct tumbler_literal_metadata *metadata = &literal_metadata[literal];
            current = metadata->encoding;
            dummy = metadata->dummy;
            ranges[i] = metadata->range;
            lengths[i] = metadata->length;
        } else {
            current = rb_enc_get(part);
            dummy = rb_enc_dummy_p(current);
            ranges[i] = rb_enc_str_coderange(part);
            lengths[i] = RSTRING_LEN(part);
        }
        if (dummy || (encoding && encoding != current)) return 0;
        encoding = current;
        if (ranges[i] != RUBY_ENC_CODERANGE_7BIT && ranges[i] != RUBY_ENC_CODERANGE_VALID)
            return 0;
    }
    /* A failing original intermediate must not disappear just because its
     * result is dead. Bail out BEFORE effects; the generic body raises in order. */
    for (int i = 0; i < check_count; ++i) {
        long total = checks[i].reserve;
        for (int j = 0; j < checks[i].count; ++j) {
            long length = lengths[checks[i].pieces[j]];
            if (length > LONG_MAX - total) return 0;
            total += length;
        }
    }
    *output_encoding = encoding;
    return 1;
}

static VALUE tumbler_materialize_checked(int output_count, const unsigned char *output_pieces,
        const volatile VALUE *pinned, const long *lengths, const int *ranges, rb_encoding *encoding) {
    long total = 0;
    enum ruby_coderange_type coderange = RUBY_ENC_CODERANGE_7BIT;
    for (int i = 0; i < output_count; ++i) {
        int atom = output_pieces[i];
        /* The original construction checkpoint has already checked this sum. */
        total += lengths[atom];
        coderange = RB_ENC_CODERANGE_AND(coderange, ranges[atom]);
    }
    VALUE output = rb_enc_str_new(NULL, total, encoding);
    char *destination = RSTRING_PTR(output);
    for (int i = 0; i < output_count; ++i) {
        int atom = output_pieces[i];
        memcpy(destination, RSTRING_PTR(pinned[atom]), (size_t)lengths[atom]);
        destination += lengths[atom];
    }
    RB_ENC_CODERANGE_SET(output, coderange);
    return output;
}

VALUE tumbler_materialize_strings(int atom_count, const VALUE *atoms,
        int check_count, const struct tumbler_string_check *checks,
        int output_count, const unsigned char *output_pieces,
        const int *literal_indices, int uses_plus, int bytesize_only) {
    volatile VALUE pinned[64];
    long lengths[64];
    int ranges[64];
    rb_encoding *encoding;
    for (int i = 0; i < atom_count; ++i) pinned[i] = atoms[i];
    if (!tumbler_check_strings(atom_count, atoms, check_count, checks,
            literal_indices, uses_plus, bytesize_only, lengths, ranges, &encoding)) return Qundef;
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

/* Commit-only primitive shared by guarded consumers. Its caller has checked
 * classes, lookup, encoding, aliasing, original constructions, and lengths. */
static VALUE tumbler_append_checked(VALUE destination, int atom_count,
        const volatile VALUE *pinned, const long *lengths, int output_count,
        const unsigned char *output_pieces, long total, int coderange) {
    volatile VALUE buffer = destination;
    long previous = RSTRING_LEN(buffer);
    /* Match amortized buffer growth rather than reallocating exact capacity on
     * every row. The public capacity API accounts for shared/embedded storage.
     * Both preparation calls can allocate/raise and mark the commit boundary. */
    long needed = previous + total;
    long capacity = (long)rb_str_capacity(buffer);
    if (capacity < needed) {
        capacity = capacity <= (LONG_MAX - 1) / 2 ? 2 * capacity + 1 : needed;
        if (capacity < needed) capacity = needed;
        rb_str_modify_expand(buffer, capacity - previous);
    } else {
        rb_str_modify(buffer);
    }
    char *target = RSTRING_PTR(buffer) + previous;
    for (int i = 0; i < output_count; ++i) {
        int atom = output_pieces[i];
        memcpy(target, RSTRING_PTR(pinned[atom]), (size_t)lengths[atom]);
        target += lengths[atom];
    }
    rb_str_set_len(buffer, previous + total);
    RB_ENC_CODERANGE_SET(buffer, coderange);
    for (int i = 0; i < atom_count; ++i) RB_GC_GUARD(pinned[i]);
    RB_GC_GUARD(buffer);
    return buffer;
}

/* Terminal plain-String sink. Every speculative rejection precedes expansion.
 * Expansion may allocate/raise: once it starts, never return Qundef or replay.
 * Obtain all byte pointers afterward; copying and publishing contain no GC or
 * Ruby callbacks. Aliases of the destination use the generic snapshot path. */
VALUE tumbler_append_strings(int atom_count, const VALUE *atoms,
        int check_count, const struct tumbler_string_check *checks,
        int output_count, const unsigned char *output_pieces,
        const int *literal_indices, int uses_plus, VALUE destination) {
    volatile VALUE buffer = destination, pinned[64];
    long lengths[64], total = 0;
    int ranges[64];
    rb_encoding *encoding;
    ID append = rb_intern("<<");
    if (!RB_TYPE_P(buffer, T_STRING) || CLASS_OF(buffer) != rb_cString ||
        RB_OBJ_FROZEN(buffer) || !rb_method_basic_definition_p(rb_cString, append) ||
        !rb_method_boundp(rb_cString, append, 3)) return Qundef;
    for (int i = 0; i < atom_count; ++i) {
        pinned[i] = atoms[i];
        if (atoms[i] == buffer) return Qundef;
    }
    if (!tumbler_check_strings(atom_count, atoms, check_count, checks,
            literal_indices, uses_plus, 0, lengths, ranges, &encoding)) return Qundef;
    if (rb_enc_get(buffer) != encoding) return Qundef;
    int coderange = rb_enc_str_coderange(buffer);
    if (coderange != RUBY_ENC_CODERANGE_7BIT && coderange != RUBY_ENC_CODERANGE_VALID)
        return Qundef;
    long previous = RSTRING_LEN(buffer);
    for (int i = 0; i < output_count; ++i) {
        int atom = output_pieces[i];
        if (lengths[atom] >= LONG_MAX - previous - total) return Qundef;
        total += lengths[atom];
        coderange = RB_ENC_CODERANGE_AND(coderange, ranges[atom]);
    }
    return tumbler_append_checked(buffer, atom_count, pinned, lengths,
        output_count, output_pieces, total, coderange);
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
    VALUE (*body)(VALUE *slots, VALUE self);
    VALUE self;
};

static VALUE tumbler_execute(VALUE pointer) {
    struct tumbler_frame *frame = (struct tumbler_frame *)pointer;
    for (size_t i = 0; i < frame->count; ++i) {
        rb_gc_register_address(&frame->slots[i]);
        frame->registered++;
    }
    for (int i = 0; i < frame->argc; ++i) frame->slots[frame->param_slots[i]] = frame->argv[i];
    return frame->body(frame->slots, frame->self);
}

static VALUE tumbler_cleanup(VALUE pointer) {
    struct tumbler_frame *frame = (struct tumbler_frame *)pointer;
    for (size_t i = 0; i < frame->registered; ++i) rb_gc_unregister_address(&frame->slots[i]);
    return Qnil;
}
