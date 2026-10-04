/* Class-body bridge: public CRuby APIs except the optional, pinned lookup guard. */
static VALUE class_executor, class_safe = Qnil, class_support = Qnil;
static VALUE class_safe_entries[2];
static ID class_safe_id, class_initialize_id;
static unsigned long class_fused_count, class_fallback_count;
static unsigned long class_direct_count, class_context_count;
static unsigned long class_lexical_count;
static unsigned long class_ordinary_count, class_keyword_api_count;
static unsigned long class_ancestor_count, class_shadow_count;
static unsigned long class_typed_count, class_integer_count;
static unsigned long class_continuation_attempts, class_continuation_typed;
static unsigned long class_continuation_integer, class_continuation_fallbacks;
static unsigned long class_continuation_strings;
static unsigned long class_continuation_materialized, class_continuation_appended;
static unsigned long class_string_appends, class_string_append_fallbacks;
static unsigned long class_original_append_bodies;
static VALUE class_original_entries[TUMBLER_METHOD_COUNT];
static int class_capture_enabled;
static VALUE class_expected_methods[TUMBLER_METHOD_COUNT];
static int (*class_public_constant)(VALUE, ID);

/* Qundef is internal failure, distinct from every legal immediate result. */
int class_region_succeeded(VALUE result) { return result != Qundef; }

/* Instance receivers may be subclasses or have singleton classes. Compare the
   actual receiver's live lookup against the installed callee, without reading
   VM object layouts or executing Ruby during the guard. */
static void class_prepare_capture(VALUE owner) {
    if (!TUMBLER_LOOKUP_ENABLED) return;
    dl_iterate_phdr(tumbler_find_lookup, NULL);
    if (!tumbler_lookup ||
        !rb_method_basic_definition_p(CLASS_OF(owner), rb_intern("method_added"))) return;
    class_capture_enabled = 1;
    for (int i = 0; i < TUMBLER_METHOD_COUNT; ++i) {
        class_expected_methods[i] = Qnil;
        rb_gc_register_address(&class_expected_methods[i]);
    }
}

static void class_capture_method(VALUE owner, int index) {
    if (!class_capture_enabled) return;
    const void *entry = tumbler_lookup(owner, tumbler_method_ids[index]);
    if (entry) class_expected_methods[index] = (VALUE)entry;
}

static int class_same_method(VALUE self, int index) {
    if (!class_capture_enabled || NIL_P(class_expected_methods[index])) return 0;
    const void *entry = tumbler_lookup(CLASS_OF(self), tumbler_method_ids[index]);
    return entry && (VALUE)entry == class_expected_methods[index];
}

/* One GC-visible owner per unit, with stack-resident frames. Ruby threads may
   suspend inside calls and resume out of order: this is an intrusive list,
   not a global LIFO stack. Mutations occur with the GVL held. */
struct class_root_frame {
    struct tumbler_frame *frame;
    struct class_root_frame *previous, *next;
    int linked;
};
struct class_root_state { struct class_root_frame *head; };
static struct class_root_state class_roots;
static VALUE class_root_keeper;
static unsigned long class_root_entries, class_active_frames, class_peak_frames;

static void class_mark_frames(void *pointer) {
    struct class_root_state *state = pointer;
    for (struct class_root_frame *node = state->head; node; node = node->next) {
        struct tumbler_frame *frame = node->frame;
        rb_gc_mark(frame->self);
        for (size_t i = 0; i < frame->count; i++) rb_gc_mark(frame->slots[i]);
    }
}

static size_t class_root_size(const void *pointer) { (void)pointer; return sizeof(class_roots); }
static const rb_data_type_t class_root_type = {
    .wrap_struct_name = "Tumbler/class-native-roots",
    .function = {.dmark = class_mark_frames, .dsize = class_root_size},
    /* Deliberately WB-unprotected: LLVM mutates slots without write barriers.
       rb_gc_mark pins their referents; no movable-mark/compaction callback. */
    .flags = 0
};

static void class_prepare_roots(void) {
#if TUMBLER_FRAME_ROOTS
    class_root_keeper = rb_data_typed_object_wrap(rb_cObject, &class_roots, &class_root_type);
    rb_gc_register_address(&class_root_keeper);
#endif
}

static VALUE class_root_execute(VALUE pointer) {
    struct class_root_frame *node = (struct class_root_frame *)pointer;
    struct tumbler_frame *frame = node->frame;
    node->previous = NULL;
    node->next = class_roots.head;
    if (node->next) node->next->previous = node;
    class_roots.head = node;
    node->linked = 1;
    class_root_entries++;
    class_active_frames++;
    if (class_active_frames > class_peak_frames) class_peak_frames = class_active_frames;
    for (int i = 0; i < frame->argc; i++) frame->slots[frame->param_slots[i]] = frame->argv[i];
    return frame->body(frame->slots, frame->self);
}

static VALUE class_root_cleanup(VALUE pointer) {
    struct class_root_frame *node = (struct class_root_frame *)pointer;
    if (node->linked) {
        if (node->previous) node->previous->next = node->next;
        else class_roots.head = node->next;
        if (node->next) node->next->previous = node->previous;
        node->linked = 0;
        class_active_frames--;
    }
    return Qnil;
}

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

static void class_prepare_originals(VALUE originals) {
    Check_Type(originals, T_ARRAY);
    if (RARRAY_LEN(originals) != TUMBLER_METHOD_COUNT) rb_raise(rb_eArgError, "original count mismatch");
    for (int i = 0; i < TUMBLER_METHOD_COUNT; ++i) {
        /* class_prepare_executor already verifies unchanged core bind_call. */
        class_original_entries[i] = rb_obj_method(rb_ary_entry(originals, i), ID2SYM(rb_intern("bind_call")));
        rb_gc_register_address(&class_original_entries[i]);
    }
}

static VALUE class_original_append(VALUE self, VALUE value, int index) {
    VALUE arguments[] = {self, value};
    class_original_append_bodies++;
    return rb_method_call_with_block(2, arguments, class_original_entries[index], Qnil);
}

static VALUE class_string_append(VALUE self, VALUE value, int ivar) {
    volatile VALUE raw = rb_ivar_get(self, class_ids[ivar]);
    volatile VALUE part = value;
    ID append = rb_intern("<<");
    if (!RB_TYPE_P(raw, T_STRING) || CLASS_OF(raw) != rb_cString || RB_OBJ_FROZEN(raw) ||
        !RB_TYPE_P(part, T_STRING) || CLASS_OF(part) != rb_cString ||
        !rb_method_basic_definition_p(rb_cString, append) ||
        !rb_method_boundp(rb_cString, append, 3)) {
        class_string_append_fallbacks++;
        return Qundef;
    }
    /* All guards precede the visible write. Use the same CRuby primitive as
       String#<<, preserving encoding, self-aliasing, freezing, and exceptions.
       Its allocation is the commit point: never return Qundef after this call. */
    rb_str_concat(raw, part);
    class_string_appends++;
    RB_GC_GUARD(raw);
    RB_GC_GUARD(part);
    return self;
}

VALUE class_bridge(VALUE self, int site, VALUE *slots, int count, const int *indices) {
#if TUMBLER_LEXICAL_CONSTANTS
    if (class_lexical_sites[site]) {
        /* Proven syntax contains only constant names/paths. Keep the captured
           lexical CREF and let CRuby perform live lookup, warnings, autoload,
           and const_missing; no instance self or local argument is referenced. */
        class_lexical_count++;
        return rb_proc_call_with_block(class_sites[site], 0, NULL, Qnil);
    }
#endif
#if TUMBLER_DIRECT_CALLS
    const struct class_send_site *send = &class_sends[site];
    if (send->method >= 0) {
        int offset = send->explicit_receiver;
        VALUE receiver = offset ? slots[indices[0]] : self;
        ID method = class_ids[send->method];
        /* Missing calls retain the Ruby call-site flags. Protected explicit sends
           need its real caller context. No Ruby respond_to? hook is executed. */
        int visibility = offset ? 3 : 0;
        if (rb_method_boundp(CLASS_OF(receiver), method, visibility) == 1) {
            VALUE argv[17];
            int argc = send->positional;
            for (int i = 0; i < argc; i++) argv[i] = slots[indices[offset + i]];
            volatile VALUE keywords = Qnil;
            if (send->keywords) {
                keywords = rb_hash_new();
                for (int i = 0; i < send->keywords; i++)
                    rb_hash_aset(keywords, ID2SYM(class_ids[send->keys[i]]), slots[indices[offset + argc + i]]);
                argv[argc++] = keywords;
            }
            /* A keyword Hash allocation can run GC: check visibility again
               after the last allocation before dispatch. Never cache a target. */
            if (!send->keywords || rb_method_boundp(CLASS_OF(receiver), method, visibility) == 1) {
                class_direct_count++;
                VALUE result;
#if TUMBLER_ORDINARY_CALLS
                if (!send->keywords) {
                    class_ordinary_count++;
                    result = offset ? rb_funcallv_public(receiver, method, argc, argv)
                                    : rb_funcallv(receiver, method, argc, argv);
                } else
#endif
                {
                    class_keyword_api_count++;
                    result = offset ? rb_funcallv_public_kw(receiver, method, argc, argv, send->keywords ? RB_PASS_KEYWORDS : RB_NO_KEYWORDS)
                                    : rb_funcallv_kw(receiver, method, argc, argv, send->keywords ? RB_PASS_KEYWORDS : RB_NO_KEYWORDS);
                }
                RB_GC_GUARD(keywords);
                return result;
            }
            RB_GC_GUARD(keywords);
        }
    }
#endif
    class_context_count++;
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
#if TUMBLER_DIRECT_SHADOW
    /* Excluding Object is equivalent to our explicit stop only with a valid
       Object binding. Reject missing/replaced/autoload roots first, then retain
       the full dependency checks below after the ancestry predicate. */
    if (!rb_const_defined_at(rb_cObject, support) || !NIL_P(rb_autoload_p(rb_cObject, support)) ||
        rb_const_get_at(rb_cObject, support) != class_support) return 0;
    class_shadow_count++;
    if (rb_const_defined_from(rb_cString, support)) return 0;
#else
    class_ancestor_count++;
    VALUE ancestors = rb_mod_ancestors(rb_cString);
    for (long i = 0; i < RARRAY_LEN(ancestors); i++) {
        VALUE scope = rb_ary_entry(ancestors, i);
        if (scope == rb_cObject) break;
        if (rb_const_defined_at(scope, support)) return 0;
    }
#endif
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
