/* One current VM callable-entry lookup supplies both builtin identity and
   visibility. The private flag meanings belong to the exact pinned CRuby ELF;
   dispatch is rechecked every time against rooted, off-table body snapshots.
   No existing VM metadata is written. */
static tumbler_lookup_function class_predicate_lookup;
static const void *(*class_predicate_clone)(const void *);
static ID class_predicate_ids[4];
static VALUE class_predicate_expected[3];
static unsigned long class_predicate_guard_lookups;

static int class_find_callable(struct dl_phdr_info *info, size_t size, void *data) {
    (void)size; (void)data;
    uintptr_t base = info->dlpi_addr;
    if (!tumbler_lookup || base + TUMBLER_LOOKUP_ANCHOR != (uintptr_t)rb_method_boundp) return 0;
    for (int i = 0; i < info->dlpi_phnum; i++) {
        const ElfW(Phdr) *header = &info->dlpi_phdr[i];
        if (TUMBLER_CALLABLE_OFFSET && header->p_type == PT_LOAD && (header->p_flags & PF_X) &&
            TUMBLER_CALLABLE_OFFSET >= header->p_vaddr &&
            TUMBLER_CALLABLE_OFFSET - header->p_vaddr < header->p_memsz) {
            class_predicate_lookup = (tumbler_lookup_function)(base + TUMBLER_CALLABLE_OFFSET);
        }
        if (TUMBLER_ENTRY_CLONE_OFFSET && header->p_type == PT_LOAD && (header->p_flags & PF_X) &&
            TUMBLER_ENTRY_CLONE_OFFSET >= header->p_vaddr &&
            TUMBLER_ENTRY_CLONE_OFFSET - header->p_vaddr < header->p_memsz)
            class_predicate_clone = (const void *(*)(const void *))(base + TUMBLER_ENTRY_CLONE_OFFSET);
    }
    return 1;
}

/* Pinned method.h gives VALUE flags, VALUE defined_class, definition*, ID,
   VALUE owner. Read only the first word, definition and owner; rooted expected
   off-table clones retain their definition even if the installed entry is
   rewritten for a refinement or replaced. */
static VALUE class_predicate_word(const void *entry, int word) {
    VALUE value;
    memcpy(&value, (const unsigned char *)entry + word * sizeof(VALUE), sizeof(value));
    return value;
}

static int class_predicate_entry_builtin(const void *entry, int proof, int public_only) {
    if (!entry) return 0;
    VALUE flags = class_predicate_word(entry, 0);
    VALUE mask = RUBY_FL_USER6 | RUBY_FL_USER9;
    VALUE expected = RUBY_FL_USER6;
    if (public_only) { mask |= RUBY_FL_USER4 | RUBY_FL_USER5; expected |= RUBY_FL_USER4; }
    if ((flags & mask) != expected) return 0;
    /* each is an unused conservative dependency, so this control mirrors
       the public basic/bound check even for VM builtin wrappers. */
    if (proof == 3) return 1;
    return class_predicate_expected[proof] &&
        class_predicate_word(entry, 2) == class_predicate_word((const void *)class_predicate_expected[proof], 2);
}

static int class_predicate_builtin(VALUE klass, ID method, int proof, int public_only) {
    if (!TUMBLER_PREDICATE_GUARDS) {
        if (!tumbler_lookup || !rb_method_basic_definition_p(klass, method) ||
            !rb_method_boundp(klass, method, public_only ? 3 : 0)) return 0;
        return class_predicate_entry_builtin(tumbler_lookup(klass, method), proof, public_only);
    }
    if (!class_predicate_lookup) return 0;
    class_predicate_guard_lookups++;
    return class_predicate_entry_builtin(class_predicate_lookup(klass, method), proof, public_only);
}

static int class_predicate_public_builtin(VALUE klass, ID method, int proof) {
    return class_predicate_builtin(klass, method, proof, 1);
}

static int class_predicate_cfunc(const void *entry) {
    uint32_t header;
    /* Exact-library allowlist also pins the x86-64 definition header:
       method.h's first four bits are type, VM_METHOD_TYPE_CFUNC == 1. */
    memcpy(&header, (const void *)class_predicate_word(entry, 2), sizeof(header));
    return (header & 15) == 1;
}

static void class_prepare_predicate_guards(void) {
    static const char *names[] = {"reject", "detect", "is_a?", "each"};
    for (int i = 0; i < 4; i++) class_predicate_ids[i] = rb_intern(names[i]);
    if (!tumbler_lookup || !class_trace_history || *class_trace_history) return;
    dl_iterate_phdr(class_find_callable, NULL);
    if (!class_predicate_clone) { class_predicate_lookup = NULL; return; }
    for (int i = 0; i < 3; i++) rb_gc_register_address(&class_predicate_expected[i]);
    for (int i = 0; i < 3; i++) {
        VALUE owner = i == 2 ? rb_mKernel : rb_cArray;
        const void *entry = tumbler_lookup(owner, class_predicate_ids[i]);
        if (entry && class_predicate_word(entry, 4) == owner &&
            (class_predicate_word(entry, 0) & RUBY_FL_USER6) && class_predicate_cfunc(entry)) {
            class_predicate_expected[i] = (VALUE)entry;
            class_predicate_expected[i] = (VALUE)class_predicate_clone(entry);
        }
    }
    if (!TUMBLER_PREDICATE_GUARDS) return;
    if (!class_predicate_lookup) return;
    VALUE classes[] = {rb_cArray, rb_cObject, rb_cNilClass, rb_cFalseClass,
                       rb_cInteger, rb_cSymbol, rb_cString, rb_cHash};
    /* Exact-build pinning is primary. Cross-check the header interpretation
       against public APIs on startup, including absent/overridden methods. */
    for (size_t c = 0; c < sizeof(classes) / sizeof(classes[0]); c++) {
        for (int i = 0; i < 4; i++) {
            int expected = rb_method_basic_definition_p(classes[c], class_predicate_ids[i]) &&
                           rb_method_boundp(classes[c], class_predicate_ids[i], 3);
            const void *entry = class_predicate_lookup(classes[c], class_predicate_ids[i]);
            VALUE mask = RUBY_FL_USER4 | RUBY_FL_USER5 | RUBY_FL_USER6 | RUBY_FL_USER9;
            int observed = entry && (class_predicate_word(entry, 0) & mask) == (RUBY_FL_USER4 | RUBY_FL_USER6);
            if (observed != expected) {
                class_predicate_lookup = NULL;
                return;
            }
        }
    }
}
