/* All entry guards precede effects. After entry, callbacks continue this loop
   rather than restart the method. Never hold an Array buffer across a callback. */
static unsigned long class_array_predicate_count;
static unsigned long class_original_predicate_count;
static unsigned long class_predicate_builtin_items, class_predicate_dynamic_items;
static unsigned long class_signature_arity_fallbacks;

static VALUE class_original_body(VALUE self, int argc, VALUE *argv, int index) {
    int keywords = rb_keyword_given_p() ? RB_PASS_KEYWORDS : RB_NO_KEYWORDS;
    VALUE cached = class_cached_original(self, argc, argv, index, keywords);
    if (cached != Qundef) return cached;
    VALUE arguments[argc + 1];
    arguments[0] = self;
    for (int i = 0; i < argc; i++) arguments[i + 1] = argv[i];
    volatile VALUE block = rb_block_given_p() ? rb_block_proc() : Qnil;
    VALUE result = rb_method_call_with_block_kw(argc + 1, arguments, class_original_entries[index], block, keywords);
    RB_GC_GUARD(block);
    return result;
}

static VALUE class_original_predicate(VALUE self, int argc, VALUE *argv, int index) {
    class_original_predicate_count++;
    return class_original_body(self, argc, argv, index);
}

static VALUE class_original_normalized(VALUE self, VALUE *values, int positional, int keywords,
                                      int block_index, int index, const char **names) {
    class_original_predicate_count++;
    VALUE arguments[positional + 1];
    for (int i = 0; i < positional; i++) arguments[i] = values[i];
    volatile VALUE hash = Qnil;
    if (keywords) {
        hash = rb_hash_new();
        for (int i = 0; i < keywords; i++) rb_hash_aset(hash, ID2SYM(rb_intern(names[i])), values[positional + i]);
        arguments[positional] = hash;
    }
    /* bind_call reifies an incoming Proc subclass as a base Proc. Bind without
       a block, then use the C Method API to pass the original object directly. */
    volatile VALUE bound = rb_method_call_with_block(1, &self, class_original_binding[index], Qnil);
    VALUE result = rb_method_call_with_block_kw(positional + (keywords != 0), arguments, bound,
      values[block_index], keywords ? RB_PASS_KEYWORDS : RB_NO_KEYWORDS);
    RB_GC_GUARD(hash);
    RB_GC_GUARD(bound);
    return result;
}

static VALUE class_array_predicate(VALUE self, VALUE array, int kind, int constant_site, int predicate_site) {
    static const char *names[] = {"reject", "detect"};
    ID method = TUMBLER_PREDICATE_IDS ? class_predicate_ids[kind] : rb_intern(names[kind]);
    ID predicate = TUMBLER_PREDICATE_IDS ? class_predicate_ids[2] : rb_intern("is_a?");
    if (!class_trace_history || *class_trace_history ||
        !RB_TYPE_P(array, T_ARRAY) || CLASS_OF(array) != rb_cArray ||
        !class_predicate_public_builtin(rb_cArray, method, kind) ||
        (TUMBLER_PREDICATE_EACH_GUARD && kind == 1 &&
         !(TUMBLER_PREDICATE_GUARDS ? class_predicate_builtin(rb_cArray, TUMBLER_PREDICATE_IDS ? class_predicate_ids[3] : rb_intern("each"), 3, 0) :
           (rb_method_basic_definition_p(rb_cArray, TUMBLER_PREDICATE_IDS ? class_predicate_ids[3] : rb_intern("each")) && rb_method_boundp(rb_cArray, TUMBLER_PREDICATE_IDS ? class_predicate_ids[3] : rb_intern("each"), 0))))) return Qundef;

    class_array_predicate_count++;
    volatile VALUE source = array;
    volatile VALUE result = kind == 1 ? Qnil : rb_ary_new();
    for (long i = 0; i < RARRAY_LEN(source); i++) {
        /* Match the builtin's fetch before yielding, including an autoload or
           const_missing that mutates the source before is_a? dispatch. */
        volatile VALUE item = rb_ary_entry(source, i);
        volatile VALUE target = class_bridge(self, constant_site, NULL, 0, NULL);
        VALUE matches;
        if (!*class_trace_history && class_predicate_public_builtin(CLASS_OF(item), predicate, 2)) {
            class_predicate_builtin_items++;
            matches = rb_obj_is_kind_of(item, target);
        } else {
            VALUE values[] = {item, target};
            static const int indices[] = {0, 1};
            class_predicate_dynamic_items++;
            matches = class_bridge(self, predicate_site, values, 2, indices);
        }
        if (kind == 1 && RTEST(matches)) {
            result = item;
            break;
        }
        if (kind == 0 && !RTEST(matches)) {
            rb_ary_push(result, item);
        }
        RB_GC_GUARD(item);
        RB_GC_GUARD(target);
    }
    RB_GC_GUARD(source);
    return result;
}
