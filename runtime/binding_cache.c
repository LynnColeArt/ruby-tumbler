/* Optional original-body binding reuse. The ancestor search and WeakMap type identity
   are private: their exact ELF and containing segments are checked before use. All binding,
   invocation, WeakMap storage and GC operations use public CRuby APIs. */
static const rb_data_type_t *class_weakmap_type;
static VALUE (*class_search_ancestor)(VALUE, VALUE);
static VALUE class_binding_class, class_binding_owner, class_binding_get, class_binding_set;
static VALUE class_original_binders[TUMBLER_METHOD_COUNT];
static unsigned long class_binding_hits, class_binding_misses;
static int class_binding_enabled;

struct class_binding_payload {
    VALUE receiver, klass, ancestor;
    VALUE methods[TUMBLER_METHOD_COUNT];
};

static void class_binding_mark(void *pointer) {
    struct class_binding_payload *payload = pointer;
    rb_gc_mark(payload->receiver);
    rb_gc_mark(payload->klass);
    rb_gc_mark(payload->ancestor);
    for (int i = 0; i < TUMBLER_METHOD_COUNT; i++) rb_gc_mark(payload->methods[i]);
}

static size_t class_binding_size(const void *pointer) {
    (void)pointer;
    return sizeof(struct class_binding_payload);
}

static const rb_data_type_t class_binding_type = {
    .wrap_struct_name = "Tumbler/weak-original-bindings",
    .function = {.dmark = class_binding_mark, .dfree = RUBY_TYPED_DEFAULT_FREE, .dsize = class_binding_size},
    /* WB-unprotected and pinned references: the collector revisits mutations. */
    .flags = 0
};

static int class_find_ancestor(struct dl_phdr_info *info, size_t size, void *data) {
    (void)size; (void)data;
    uintptr_t base = info->dlpi_addr;
    if (!tumbler_lookup || base + TUMBLER_LOOKUP_ANCHOR != (uintptr_t)rb_method_boundp ||
        !TUMBLER_ANCESTOR_OFFSET) return 0;
    for (int i = 0; i < info->dlpi_phnum; i++) {
        const ElfW(Phdr) *header = &info->dlpi_phdr[i];
        if (header->p_type == PT_LOAD && (header->p_flags & PF_X) &&
            TUMBLER_ANCESTOR_OFFSET >= header->p_vaddr &&
            TUMBLER_ANCESTOR_OFFSET - header->p_vaddr < header->p_memsz) {
            class_search_ancestor = (VALUE (*)(VALUE, VALUE))(base + TUMBLER_ANCESTOR_OFFSET);
        }
        uintptr_t offset = TUMBLER_WEAKMAP_TYPE_OFFSET;
        if (offset && header->p_type == PT_LOAD && (header->p_flags & PF_R) &&
            offset >= header->p_vaddr && offset - header->p_vaddr <= header->p_memsz &&
            sizeof(rb_data_type_t) <= header->p_memsz - (offset - header->p_vaddr) &&
            (base + offset) % _Alignof(rb_data_type_t) == 0)
            class_weakmap_type = (const rb_data_type_t *)(base + offset);
    }
    return 1;
}

static void class_prepare_binding_cache(VALUE owner, VALUE originals) {
    if (!TUMBLER_BINDING_CACHE || !RB_TYPE_P(owner, T_MODULE) ||
        !class_trace_history || *class_trace_history) return;
    dl_iterate_phdr(class_find_ancestor, NULL);
    if (!class_search_ancestor || !class_weakmap_type ||
        !rb_method_basic_definition_p(rb_cUnboundMethod, rb_intern("bind"))) return;
    if (!rb_const_defined_at(rb_cObject, rb_intern("ObjectSpace"))) return;
    VALUE space = rb_const_get_at(rb_cObject, rb_intern("ObjectSpace"));
    if (!RB_TYPE_P(space, T_MODULE) && !RB_TYPE_P(space, T_CLASS)) return;
    if (!rb_const_defined_at(space, rb_intern("WeakMap"))) return;
    VALUE weak_class = rb_const_get_at(space, rb_intern("WeakMap"));
    if (!RB_TYPE_P(weak_class, T_CLASS) ||
        !rb_method_basic_definition_p(weak_class, rb_intern("[]")) ||
        !rb_method_basic_definition_p(weak_class, rb_intern("[]=")) ||
        !rb_method_basic_definition_p(weak_class, rb_intern("initialize"))) return;
    volatile VALUE map = rb_class_new_instance(0, NULL, weak_class);
    if (!rb_typeddata_is_kind_of(map, class_weakmap_type)) return;
    /* Register destinations before subsequent allocations can collect the
       newly captured Method objects during installation itself. */
    rb_gc_register_address(&class_binding_class);
    rb_gc_register_address(&class_binding_get);
    rb_gc_register_address(&class_binding_set);
    rb_gc_register_address(&class_binding_owner);
    class_binding_get = rb_obj_method(map, ID2SYM(rb_intern("[]")));
    class_binding_set = rb_obj_method(map, ID2SYM(rb_intern("[]=")));
    class_binding_owner = owner;
    /* Object#dup copies the builtin object kind. A TypedData instance must
       have a class with a compatible allocator; forbid copying this opaque
       cache payload rather than allowing a plain Object allocation. */
    class_binding_class = rb_class_new(rb_cObject);
    rb_undef_alloc_func(class_binding_class);
    for (int i = 0; i < TUMBLER_METHOD_COUNT; i++) {
        class_original_binders[i] = rb_obj_method(rb_ary_entry(originals, i), ID2SYM(rb_intern("bind")));
        rb_gc_register_address(&class_original_binders[i]);
    }
    class_binding_enabled = 1;
    RB_GC_GUARD(map);
}

static VALUE class_cached_original(VALUE self, int argc, VALUE *argv, int index, int keywords) {
    if (!class_binding_enabled || !class_trace_history || *class_trace_history) return Qundef;
    VALUE klass = CLASS_OF(self);
    VALUE ancestor = class_search_ancestor(klass, class_binding_owner);
    /* Module UnboundMethods also bind to unrelated receivers. Leave that case
       to bind_call, including its synthetic include-class context. */
    if (!ancestor) return Qundef;
    volatile VALUE object = rb_method_call_with_block(1, &self, class_binding_get, Qnil);
    struct class_binding_payload *payload = NULL;
    if (rb_typeddata_is_kind_of(object, &class_binding_type)) {
        TypedData_Get_Struct(object, struct class_binding_payload, &class_binding_type, payload);
        /* WeakMap is discoverable/mutable. A foreign value, another unit's
           payload, another receiver or an old ancestry context is a miss. */
        if (payload->receiver != self || payload->klass != klass || payload->ancestor != ancestor) payload = NULL;
    }
    if (!payload) {
        object = TypedData_Make_Struct(class_binding_class, struct class_binding_payload, &class_binding_type, payload);
        payload->receiver = self;
        payload->klass = klass;
        payload->ancestor = ancestor;
        for (int i = 0; i < TUMBLER_METHOD_COUNT; i++) payload->methods[i] = Qnil;
    }
    if (NIL_P(payload->methods[index])) {
        class_binding_misses++;
        payload->methods[index] = rb_method_call_with_block(1, &self, class_original_binders[index], Qnil);
        VALUE pair[] = {self, object};
        rb_method_call_with_block(2, pair, class_binding_set, Qnil);
    } else {
        class_binding_hits++;
    }
    volatile VALUE method = payload->methods[index];
    volatile VALUE block = rb_block_given_p() ? rb_block_proc() : Qnil;
    VALUE result = rb_method_call_with_block_kw(argc, argv, method, block, keywords);
    RB_GC_GUARD(block);
    RB_GC_GUARD(method);
    RB_GC_GUARD(object);
    return result;
}
