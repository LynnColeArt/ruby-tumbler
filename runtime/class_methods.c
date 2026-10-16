/* Class-body bridge: public CRuby APIs except the optional, pinned lookup guard. */
static VALUE class_executor, class_safe = Qnil, class_support = Qnil;
static VALUE class_block_sender = Qnil;
static unsigned long class_block_public_calls, class_block_private_calls;
static const rb_event_flag_t *class_trace_history;
static VALUE class_safe_entries[2];
static ID class_safe_id, class_initialize_id;
static unsigned long class_fused_count, class_fallback_count;
static unsigned long class_direct_count, class_context_count;
static unsigned long class_literal_count;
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
static VALUE class_original_binding[TUMBLER_METHOD_COUNT];
static int class_capture_enabled;
static VALUE class_expected_methods[TUMBLER_METHOD_COUNT];
static int (*class_public_constant)(VALUE, ID);
static VALUE class_tag_owner, class_tag_output = Qnil;
static VALUE class_tag_dependencies[3];
static unsigned long class_tag_sink_attempts, class_tag_sink_commits;
static unsigned long class_tag_sink_fallbacks, class_tag_entry_fallbacks;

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
    VALUE keeper_class = rb_class_new(rb_cObject);
    rb_undef_alloc_func(keeper_class);
    class_root_keeper = rb_data_typed_object_wrap(keeper_class, &class_roots, &class_root_type);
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
#if TUMBLER_PRIVATE_BLOCK_DISPATCH
    /* Capture a fixed internal dispatch primitive, never a target application
       method. BasicObject owns __send__; it cannot expose an inherited body
       when removed. Ruby alias/redefinition clears its basic-definition flag. */
    if (rb_method_basic_definition_p(rb_cBasicObject, rb_intern("__send__")) &&
        rb_method_basic_definition_p(CLASS_OF(rb_cBasicObject), rb_intern("instance_method"))) {
        rb_gc_register_address(&class_block_sender);
        volatile VALUE sender = rb_funcall(rb_cBasicObject, rb_intern("instance_method"), 1, ID2SYM(rb_intern("__send__")));
        class_block_sender = rb_obj_method(sender, ID2SYM(bind_call));
        RB_GC_GUARD(sender);
    }
#endif
}

VALUE class_ivar_get(VALUE self, int index) { return rb_ivar_get(self, class_ids[index]); }
VALUE class_ivar_set(VALUE self, int index, VALUE value) { rb_ivar_set(self, class_ids[index], value); return value; }
VALUE class_symbol(int index) { return ID2SYM(class_ids[index]); }

static void class_prepare_originals(VALUE originals) {
    Check_Type(originals, T_ARRAY);
    if (RARRAY_LEN(originals) != TUMBLER_METHOD_COUNT) rb_raise(rb_eArgError, "original count mismatch");
#if TUMBLER_RUBY_ENTRIES
    if (!rb_method_basic_definition_p(rb_cUnboundMethod, rb_intern("bind")))
        rb_raise(rb_eRuntimeError, "Ruby signature entries require unchanged UnboundMethod#bind at load");
#endif
    for (int i = 0; i < TUMBLER_METHOD_COUNT; ++i) {
        /* class_prepare_executor already verifies unchanged core bind_call. */
        class_original_entries[i] = rb_obj_method(rb_ary_entry(originals, i), ID2SYM(rb_intern("bind_call")));
        rb_gc_register_address(&class_original_entries[i]);
#if TUMBLER_RUBY_ENTRIES
        rb_gc_register_address(&class_original_binding[i]);
        class_original_binding[i] = rb_obj_method(rb_ary_entry(originals, i), ID2SYM(rb_intern("bind")));
#endif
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
    if (class_literal_sites[site]) {
        class_literal_count++;
        return rb_proc_call_with_block(class_sites[site], 0, NULL, Qnil);
    }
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
    /* The pinned public rb_check_frozen inline uses these same String flags.
       A chilled mutation can warn: retain the source-mapped Ruby call frame,
       including when a conversion callback enables warnings during the send. */
    int chilled = RB_TYPE_P(self, T_STRING) && RB_FL_TEST_RAW(self, RUBY_FL_USER2 | RUBY_FL_USER3);
    for (int i = 0; i < count && !chilled; i++) {
        VALUE value = slots[indices[i]];
        chilled = RB_TYPE_P(value, T_STRING) && RB_FL_TEST_RAW(value, RUBY_FL_USER2 | RUBY_FL_USER3);
    }
    volatile VALUE passed_block = Qnil;
    int block_eligible = !send->forwarded_block;
#if TUMBLER_BLOCK_DISPATCH
    if (send->forwarded_block && class_trace_history && !*class_trace_history) {
        passed_block = slots[indices[count - 1]];
        /* Do not execute a to_proc callback here, or redo it in a bailout.
           Proc subclasses are accepted by the VM's public Proc predicate. */
        block_eligible = NIL_P(passed_block) || RTEST(rb_obj_is_proc(passed_block));
    }
#endif
    if (send->method >= 0 && !chilled && block_eligible) {
        int offset = send->explicit_receiver;
        VALUE receiver = offset ? slots[indices[0]] : self;
        ID method = class_ids[send->method];
        /* Missing calls retain the Ruby call-site flags. Protected explicit sends
           need its real caller context. No Ruby respond_to? hook is executed. */
        int visibility = offset ? 3 : 0;
        int private_sender = send->forwarded_block && !offset && TUMBLER_PRIVATE_BLOCK_DISPATCH &&
          !NIL_P(class_block_sender) && (NIL_P(passed_block) || CLASS_OF(passed_block) == rb_cProc);
        if (send->forwarded_block && !offset && !private_sender) visibility = 3;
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
            /* GC during keyword allocation may attach a singleton class to
               the Proc. bind_call would then normalize it; recheck at the
               last allocation checkpoint and retain public/context dispatch. */
            if (send->forwarded_block && !offset) {
                private_sender = private_sender && (NIL_P(passed_block) || CLASS_OF(passed_block) == rb_cProc);
                if (!private_sender) visibility = 3;
            }
            /* A keyword Hash allocation can run GC: check visibility again
               after the last allocation before dispatch. Never cache a target. */
            if ((!send->keywords || rb_method_boundp(CLASS_OF(receiver), method, visibility) == 1) &&
                (!send->forwarded_block || (class_trace_history && !*class_trace_history))) {
                class_direct_count++;
                VALUE result;
                if (send->forwarded_block) {
                    if (private_sender) {
                        VALUE arguments[19];
                        arguments[0] = receiver;
                        arguments[1] = ID2SYM(method);
                        for (int i = 0; i < argc; i++) arguments[i + 2] = argv[i];
                        class_block_private_calls++;
                        result = rb_method_call_with_block_kw(argc + 2, arguments, class_block_sender, passed_block,
                          send->keywords ? RB_PASS_KEYWORDS : RB_NO_KEYWORDS);
                    } else {
                        class_block_public_calls++;
                        result = rb_funcall_with_block_kw(receiver, method, argc, argv, passed_block,
                          send->keywords ? RB_PASS_KEYWORDS : RB_NO_KEYWORDS);
                    }
                } else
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
                RB_GC_GUARD(passed_block);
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
    /* The reviewed Ruby initializer calls super. An included module can
     * intercept that call while leaving SafeBuffer's own entry unchanged.
     * This public accessor includes ICLASS nodes; inspect lookup from the
     * actual next node, rather than Ruby's superclass view which skips them. */
    VALUE initialize_super = RCLASS_SUPER(class_safe);
    if (!initialize_super || NIL_P(initialize_super) ||
        !rb_method_basic_definition_p(initialize_super, class_initialize_id)) return 0;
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

static void class_prepare_tag_sink(VALUE owner, VALUE output) {
    class_tag_owner = owner;
    rb_gc_register_address(&class_tag_owner);
    if (NIL_P(output) || NIL_P(class_safe) || !tumbler_lookup) return;
    class_tag_output = output;
    rb_gc_register_address(&class_tag_output);
    class_tag_dependencies[0] = (VALUE)tumbler_lookup(output, rb_intern("<<"));
    class_tag_dependencies[1] = (VALUE)tumbler_lookup(class_safe, rb_intern("to_s"));
    class_tag_dependencies[2] = (VALUE)tumbler_lookup(class_safe, rb_intern("html_safe?"));
    for (int i = 0; i < 3; ++i) rb_gc_register_address(&class_tag_dependencies[i]);
}

static int class_tag_sink_valid(VALUE output) {
    if (NIL_P(class_tag_output) || CLASS_OF(output) != class_tag_output || !tumbler_lookup) return 0;
    VALUE classes[] = {class_tag_output, class_safe, class_safe};
    ID names[] = {rb_intern("<<"), rb_intern("to_s"), rb_intern("html_safe?")};
    for (int i = 0; i < 3; ++i) {
        if ((VALUE)tumbler_lookup(classes[i], names[i]) != class_tag_dependencies[i] ||
            !rb_method_boundp(classes[i], names[i], 3)) return 0;
    }
    /* The newly constructed SafeBuffer has no @html_unsafe ivar. Its reviewed
     * safety predicate calls nil? on nil; OutputBuffer first calls value.nil?. */
    ID nil_p = rb_intern("nil?");
    return rb_method_basic_definition_p(rb_cNilClass, nil_p) && rb_method_boundp(rb_cNilClass, nil_p, 3) &&
        rb_method_basic_definition_p(class_safe, nil_p) && rb_method_boundp(class_safe, nil_p, 3);
}

static VALUE class_erb_append = Qnil;

static VALUE class_try_tag_sink(VALUE output, VALUE *slots, int count, const int *indices, ID consumer) {
    if (!TUMBLER_TAG_SINK_FUSION || count < 1 || count > 16 ||
        !class_safe_valid() || !class_tag_sink_valid(output)) return Qundef;
    if (consumer != rb_intern("<<") && (consumer != rb_intern("append=") || NIL_P(class_erb_append) ||
        (VALUE)tumbler_lookup(CLASS_OF(output), consumer) != class_erb_append ||
        !rb_method_boundp(CLASS_OF(output), consumer, 3))) return Qundef;
    volatile VALUE buffer = rb_ivar_get(output, rb_intern("@raw_buffer")), pinned[16];
    ID append = rb_intern("<<");
    if (!RB_TYPE_P(buffer, T_STRING) || CLASS_OF(buffer) != rb_cString || RB_OBJ_FROZEN(buffer) ||
        !rb_method_basic_definition_p(rb_cString, append) || !rb_method_boundp(rb_cString, append, 3) ||
        rb_enc_get_index(buffer) != rb_utf8_encindex()) return Qundef;
    int coderange = rb_enc_str_coderange(buffer);
    if (coderange != RUBY_ENC_CODERANGE_7BIT && coderange != RUBY_ENC_CODERANGE_VALID) return Qundef;
    long lengths[16], total = 0, previous = RSTRING_LEN(buffer);
    unsigned char pieces[16];
    for (int i = 0; i < count; ++i) {
        VALUE part = slots[indices[i]];
        pinned[i] = part;
        if (!RB_TYPE_P(part, T_STRING) || (CLASS_OF(part) != rb_cString && CLASS_OF(part) != class_safe) || part == buffer)
            return Qundef;
        int encoding = rb_enc_get_index(part), range = rb_enc_str_coderange(part);
        /* The reviewed producer starts with a UTF-8 '<'. US-ASCII pieces only
         * contain ASCII, so the complete interpolation retains UTF-8. */
        if ((encoding != rb_utf8_encindex() && encoding != rb_usascii_encindex()) ||
            (range != RUBY_ENC_CODERANGE_7BIT && range != RUBY_ENC_CODERANGE_VALID) ||
            (encoding == rb_usascii_encindex() && range != RUBY_ENC_CODERANGE_7BIT)) return Qundef;
        lengths[i] = RSTRING_LEN(part);
        if (lengths[i] >= LONG_MAX - previous - total - 1) return Qundef;
        total += lengths[i];
        coderange = RB_ENC_CODERANGE_AND(coderange, range);
        pieces[i] = (unsigned char)i;
    }
    tumbler_append_checked(buffer, count, pinned, lengths, count, pieces, total, coderange);
    class_tag_sink_commits++;
    RB_GC_GUARD(buffer);
    return output;
}

VALUE class_tag_sink_interpolate(VALUE self, int site, VALUE *slots, int count, const int *indices, VALUE output, VALUE consumer_symbol) {
    ID consumer = SYM2ID(consumer_symbol);
    class_tag_sink_attempts++;
    VALUE appended = class_try_tag_sink(output, slots, count, indices, consumer);
    if (appended != Qundef) return appended;
    class_tag_sink_fallbacks++;
    volatile VALUE result = class_safe_interpolate(self, site, slots, count, indices);
    appended = rb_funcallv_public(output, consumer, 1, (const VALUE *)&result);
    RB_GC_GUARD(result);
    return appended;
}

/* Reviewed Ruby helper prefixes keep their implicit sends and lexical scope.
 * Check each callee immediately before entering it; no guard survives effects. */
static VALUE class_template_entries[2] = {Qnil, Qnil};
static VALUE class_template_prefixes[5];
static VALUE class_template_prefix_entries[5];
static ID class_template_prefix_names[5];
static int class_template_installed;
static int class_template_producer_installed;
static unsigned long class_template_links, class_template_link_fallbacks;
static unsigned long class_template_contents, class_template_content_fallbacks;
static unsigned long class_template_producers;

static VALUE class_install_template(VALUE mod, VALUE url, VALUE tag, VALUE output, VALUE prefixes, VALUE prefix_classes) {
    (void)mod;
    Check_Type(prefixes, T_ARRAY);
    long count = RARRAY_LEN(prefixes);
    if (count != 4 && count != 5) rb_raise(rb_eArgError, "four or five template prefixes required");
    if (count == 5) {
        Check_Type(prefix_classes, T_ARRAY);
        if (RARRAY_LEN(prefix_classes) != 5) rb_raise(rb_eArgError, "five prefix classes required");
    }
    VALUE owners[] = {url, tag};
    ID names[] = {rb_intern("link_to"), rb_intern("content_tag")};
    for (int i = 0; i < 2; ++i) {
        class_template_entries[i] = !NIL_P(owners[i]) && tumbler_lookup ? (VALUE)tumbler_lookup(owners[i], names[i]) : Qnil;
        rb_gc_register_address(&class_template_entries[i]);
    }
    class_erb_append = !NIL_P(output) && tumbler_lookup ? (VALUE)tumbler_lookup(output, rb_intern("append=")) : Qnil;
    rb_gc_register_address(&class_erb_append);
    const char *prefix_names[] = {"tumbler_link_to", "tumbler_content_tag", "tumbler_link_fallback", "tumbler_content_fallback", "tumbler_tag_producer"};
    for (int i = 0; i < count; ++i) {
        VALUE prefix = rb_ary_entry(prefixes, i);
        if (!rb_obj_is_kind_of(prefix, rb_cUnboundMethod)) rb_raise(rb_eTypeError, "expected prefix method");
        class_template_prefixes[i] = rb_obj_method(prefix, ID2SYM(rb_intern("bind_call")));
        rb_gc_register_address(&class_template_prefixes[i]);
        class_template_prefix_names[i] = rb_intern(prefix_names[i]);
        VALUE prefix_class = count == 5 ? rb_ary_entry(prefix_classes, i) : prefix_classes;
        class_template_prefix_entries[i] = !NIL_P(prefix_class) && tumbler_lookup ? (VALUE)tumbler_lookup(prefix_class, class_template_prefix_names[i]) : Qnil;
        rb_gc_register_address(&class_template_prefix_entries[i]);
    }
    class_template_installed = 1;
    class_template_producer_installed = count == 5;
    return Qnil;
}

static VALUE class_template_invoke(int index, int argc, VALUE *argv) {
    if (!class_template_installed) rb_raise(rb_eRuntimeError, "template prefixes not installed");
    VALUE view = argv[0];
    if (index == 4) class_template_producers++;
    if (tumbler_lookup && !NIL_P(class_template_prefix_entries[index]) &&
        (VALUE)tumbler_lookup(CLASS_OF(view), class_template_prefix_names[index]) == class_template_prefix_entries[index]) {
        return rb_funcallv(view, class_template_prefix_names[index], argc - 1, argv + 1);
    }
    return rb_method_call_with_block(argc, argv, class_template_prefixes[index], Qnil);
}

static int class_template_same(VALUE receiver, int index, ID name) {
    return tumbler_lookup && !NIL_P(class_template_entries[index]) &&
        (VALUE)tumbler_lookup(CLASS_OF(receiver), name) == class_template_entries[index];
}

static VALUE class_append_link(VALUE mod, VALUE output, VALUE view, VALUE name, VALUE options) {
    (void)mod;
    int same = class_template_same(view, 0, rb_intern("link_to"));
    if (same) class_template_links++; else class_template_link_fallbacks++;
    VALUE args[] = {view, output, name, options};
    return class_template_invoke(same ? 0 : 2, 4, args);
}

static VALUE class_append_content_tag(VALUE mod, VALUE output, VALUE view, VALUE name, VALUE content, VALUE options) {
    (void)mod;
    int same = class_template_same(view, 1, rb_intern("content_tag"));
    if (same) class_template_contents++; else class_template_content_fallbacks++;
    VALUE args[] = {view, output, name, content, options};
    return class_template_invoke(same ? 1 : 3, 5, args);
}

static void class_define_template_api(VALUE mod) {
    rb_define_singleton_method(mod, "install_template", class_install_template, 5);
    rb_define_singleton_method(mod, "append_link", class_append_link, 4);
    rb_define_singleton_method(mod, "append_content_tag", class_append_content_tag, 5);
}

static void class_template_stats(VALUE result) {
    rb_hash_aset(result, ID2SYM(rb_intern("template_producers")), ULONG2NUM(class_template_producers));
    rb_hash_aset(result, ID2SYM(rb_intern("template_links")), ULONG2NUM(class_template_links));
    rb_hash_aset(result, ID2SYM(rb_intern("template_link_fallbacks")), ULONG2NUM(class_template_link_fallbacks));
    rb_hash_aset(result, ID2SYM(rb_intern("template_contents")), ULONG2NUM(class_template_contents));
    rb_hash_aset(result, ID2SYM(rb_intern("template_content_fallbacks")), ULONG2NUM(class_template_content_fallbacks));
}
