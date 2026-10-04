/* Class-body bridge: public CRuby APIs except the optional, pinned lookup guard. */
static VALUE class_executor, class_safe = Qnil, class_support = Qnil;
static VALUE class_safe_entries[2];
static ID class_safe_id, class_initialize_id;
static unsigned long class_fused_count, class_fallback_count;
static int (*class_public_constant)(VALUE, ID);

static int class_find_public_constant(struct dl_phdr_info *info, size_t size, void *data) {
    (void)size; (void)data;
    uintptr_t base = info->dlpi_addr;
    /* The lookup adapter has already checked this ELF's exact build ID. */
    if (!tumbler_lookup || base + TUMBLER_LOOKUP_OFFSET != (uintptr_t)tumbler_lookup) return 0;
    for (int i = 0; i < info->dlpi_phnum; i++) {
        const ElfW(Phdr) *header = &info->dlpi_phdr[i];
        if (TUMBLER_PUBLIC_CONST_OFFSET && header->p_type == PT_LOAD && (header->p_flags & PF_X) &&
            TUMBLER_PUBLIC_CONST_OFFSET >= header->p_vaddr &&
            TUMBLER_PUBLIC_CONST_OFFSET - header->p_vaddr < header->p_memsz)
            class_public_constant = (int (*)(VALUE, ID))(base + TUMBLER_PUBLIC_CONST_OFFSET);
    }
    return 1;
}

static void class_prepare_executor(void) {
    ID bind_call = rb_intern("bind_call");
    if (!rb_method_basic_definition_p(rb_cUnboundMethod, bind_call) ||
        !rb_method_basic_definition_p(rb_cModule, rb_intern("instance_method")) ||
        !rb_method_basic_definition_p(rb_cBasicObject, rb_intern("instance_exec")))
        rb_raise(rb_eRuntimeError, "class bridge requires unchanged core binding primitives at load");
    VALUE unbound = rb_funcall(rb_cBasicObject, rb_intern("instance_method"), 1, ID2SYM(rb_intern("instance_exec")));
    class_executor = rb_obj_method(unbound, ID2SYM(bind_call));
    rb_gc_register_address(&class_executor);
    RB_GC_GUARD(unbound);
}

VALUE class_ivar_get(VALUE self, int index) { return rb_ivar_get(self, class_ids[index]); }
VALUE class_ivar_set(VALUE self, int index, VALUE value) { rb_ivar_set(self, class_ids[index], value); return value; }
VALUE class_symbol(int index) { return ID2SYM(class_ids[index]); }

VALUE class_bridge(VALUE self, int site, VALUE *slots, int count, const int *indices) {
    VALUE values[17];
    values[0] = self;
    for (int i = 0; i < count; i++) values[i + 1] = slots[indices[i]];
    /* Invoke a captured core Method directly: application overrides of instance_exec
       or UnboundMethod#bind_call cannot alter this internal context bridge. */
    return rb_method_call_with_block_kw(count + 1, values, class_executor, class_sites[site], RB_NO_KEYWORDS);
}

static void class_prepare_safe(VALUE safe_class) {
    if (NIL_P(safe_class) || !TUMBLER_LOOKUP_ENABLED) return;
    dl_iterate_phdr(tumbler_find_lookup, NULL);
    if (!tumbler_lookup) return;
    dl_iterate_phdr(class_find_public_constant, NULL);
    if (!class_public_constant) return;
    class_safe = safe_class;
    class_support = rb_const_get_at(rb_cObject, rb_intern("ActiveSupport"));
    class_safe_id = rb_intern("html_safe");
    class_initialize_id = rb_intern("initialize");
    class_safe_entries[0] = (VALUE)tumbler_lookup(rb_cString, class_safe_id);
    class_safe_entries[1] = (VALUE)tumbler_lookup(class_safe, class_initialize_id);
    rb_gc_register_address(&class_safe);
    rb_gc_register_address(&class_support);
    rb_gc_register_address(&class_safe_entries[0]);
    rb_gc_register_address(&class_safe_entries[1]);
}

static int class_safe_valid(void) {
    if (NIL_P(class_safe) || !tumbler_lookup || !class_public_constant) return 0;
    ID support = rb_intern("ActiveSupport"), safe = rb_intern("SafeBuffer");
    /* html_safe's lexical String scope can shadow the top-level constant,
       including through a newly included/prepended module or an autoload.
       Never execute an autoload or const_missing while testing a guard. */
    VALUE ancestors = rb_mod_ancestors(rb_cString);
    for (long i = 0; i < RARRAY_LEN(ancestors); i++) {
        VALUE scope = rb_ary_entry(ancestors, i);
        if (scope == rb_cObject) break;
        if (rb_const_defined_at(scope, support)) return 0;
    }
    if (!rb_const_defined_at(rb_cObject, support) || !NIL_P(rb_autoload_p(rb_cObject, support)) ||
        rb_const_get_at(rb_cObject, support) != class_support ||
        !rb_const_defined_at(class_support, safe) || !class_public_constant(class_support, safe) ||
        !NIL_P(rb_autoload_p(class_support, safe)) ||
        rb_const_get_at(class_support, safe) != class_safe) return 0;
    if ((VALUE)tumbler_lookup(rb_cString, class_safe_id) != class_safe_entries[0] ||
        (VALUE)tumbler_lookup(class_safe, class_initialize_id) != class_safe_entries[1]) return 0;
    return rb_method_boundp(rb_cString, class_safe_id, 3) &&
           rb_method_boundp(CLASS_OF(class_safe), rb_intern("new"), 3) &&
           rb_method_basic_definition_p(CLASS_OF(class_safe), rb_intern("new")) &&
           rb_method_basic_definition_p(rb_cString, class_initialize_id) &&
           rb_get_alloc_func(class_safe) == rb_get_alloc_func(rb_cString);
}

VALUE class_safe_interpolate(VALUE self, int site, VALUE *slots, int count, const int *indices) {
    /* Every interpolation conversion has already executed in original order. */
    if (class_safe_valid()) {
        long capacity = 1;
        for (int i = 0; i < count; i++) {
            long length = RSTRING_LEN(slots[indices[i]]);
            if (length > LONG_MAX - capacity) rb_raise(rb_eArgError, "string size too big");
            capacity += length;
        }
        volatile VALUE result = rb_obj_alloc(class_safe);
        rb_str_modify_expand(result, capacity);
        rb_enc_set_index(result, rb_enc_get_index(slots[indices[0]]));
        /* rb_str_buf_append preserves CRuby's interpolation encoding checks. */
        int ascii = rb_usascii_encindex();
        for (int i = 0; i < count; i++) {
            VALUE part = slots[indices[i]];
            int encoding = rb_enc_get_index(part);
            rb_str_buf_append(result, part);
            if (encoding != ascii && rb_enc_get_index(result) == ascii) rb_enc_set_index(result, encoding);
        }
        class_fused_count++;
        RB_GC_GUARD(result);
        return result;
    }
    class_fallback_count++;
    volatile VALUE result = tumbler_interpolate(slots, count, indices);
    VALUE local[] = {result};
    const int position[] = {0};
    VALUE output = class_bridge(self, site, local, 1, position);
    RB_GC_GUARD(result);
    return output;
}
