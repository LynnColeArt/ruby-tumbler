/* Whole-loop reduction over a proven byte window. The caller bounds the scan
 * at 65,536 bytes; sum and index fit Ruby's immediate Integer domain. No Ruby
 * call or allocation occurs here, so LLVM can vectorize the reduction. */
static uint64_t tumbler_sum_bytes(const unsigned char *bytes, long count) {
    /* The proven maximum is 65,536 * 255 < 2^24: narrow lanes are safe. */
    uint32_t sum = 0;
#if !TUMBLER_VIEW_VECTORIZE
#pragma clang loop vectorize(disable) interleave(disable)
#endif
    for (long i = 0; i < count; ++i) sum += bytes[i];
    return sum;
}

static int tumbler_byte_dependencies(unsigned mask) {
    ID ids[] = {string_byteslice, string_bytesize, string_getbyte};
    for (int i = 0; i < 3; ++i)
        if ((mask & (1u << i)) && (!rb_method_basic_definition_p(rb_cString, ids[i]) ||
                                 !rb_method_boundp(rb_cString, ids[i], 3))) return 0;
    return 1;
}

static VALUE tumbler_copy_byte_view(VALUE input, long start, long count) {
    volatile VALUE pinned = input;
#if TUMBLER_VIEW_MATERIALIZE
    /* A/B control: retain CRuby's ordinary slice sharing/copying policy. */
    VALUE output = rb_str_subseq(pinned, start, count);
    /* This API inherits character-substring metadata. A byte window can split
     * a code point, so its validity must be derived from its own bytes. */
    RB_ENC_CODERANGE_SET(output, RUBY_ENC_CODERANGE_UNKNOWN);
#else
    /* Escaping derived windows own their bytes, avoiding source retention. */
    VALUE output = rb_enc_str_new(NULL, count, rb_enc_get(pinned));
    memcpy(RSTRING_PTR(output), RSTRING_PTR(pinned) + start, (size_t)count);
#endif
    RB_GC_GUARD(pinned);
    return output;
}
