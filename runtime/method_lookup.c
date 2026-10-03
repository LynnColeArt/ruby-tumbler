/* Experimental CRuby adapter. The internal symbol is resolved only after the
 * loaded ELF's linker build ID and exported anchor match the build manifest.
 * No Ruby/VM object layout is read here. A mismatch disables fusion. */
#include <link.h>

typedef const void *(*tumbler_lookup_function)(VALUE, ID);
static tumbler_lookup_function tumbler_lookup;
static VALUE tumbler_call_owner = Qnil;
static VALUE tumbler_expected_methods[TUMBLER_METHOD_COUNT];
static int tumbler_capture_enabled;

static int tumbler_find_lookup(struct dl_phdr_info *info, size_t size, void *data) {
    (void)size;
    (void)data;
    uintptr_t base = info->dlpi_addr;
    if (base + TUMBLER_LOOKUP_ANCHOR != (uintptr_t)rb_method_boundp) return 0;
    int executable = 0, identified = 0;
    for (int i = 0; i < info->dlpi_phnum; ++i) {
        const ElfW(Phdr) *header = &info->dlpi_phdr[i];
        if (header->p_type == PT_LOAD && (header->p_flags & PF_X) &&
            TUMBLER_LOOKUP_OFFSET >= header->p_vaddr &&
            TUMBLER_LOOKUP_OFFSET - header->p_vaddr < header->p_memsz)
            executable = 1;
        if (header->p_type != PT_NOTE) continue;
        const unsigned char *note = (const unsigned char *)(base + header->p_vaddr);
        size_t remaining = header->p_memsz;
        while (remaining >= sizeof(ElfW(Nhdr))) {
            ElfW(Nhdr) item;
            memcpy(&item, note, sizeof(item));
            size_t namesize = ((size_t)item.n_namesz + 3) & ~(size_t)3;
            size_t descsize = ((size_t)item.n_descsz + 3) & ~(size_t)3;
            if (namesize > remaining - sizeof(item) ||
                descsize > remaining - sizeof(item) - namesize) break;
            const unsigned char *name = note + sizeof(item);
            const unsigned char *description = name + namesize;
            if (item.n_type == NT_GNU_BUILD_ID && item.n_namesz == 4 &&
                memcmp(name, "GNU", 4) == 0 &&
                item.n_descsz == sizeof(tumbler_expected_build_id) &&
                memcmp(description, tumbler_expected_build_id, item.n_descsz) == 0)
                identified = 1;
            size_t consumed = sizeof(item) + namesize + descsize;
            note += consumed;
            remaining -= consumed;
        }
    }
    if (executable && identified)
        tumbler_lookup = (tumbler_lookup_function)(base + TUMBLER_LOOKUP_OFFSET);
    return 1;
}

static void tumbler_init_lookup(VALUE owner) {
    if (!TUMBLER_LOOKUP_ENABLED) return;
    dl_iterate_phdr(tumbler_find_lookup, NULL);
    if (!tumbler_lookup) return;
    /* rb_define_singleton_method invokes this hook. A custom hook could replace
     * a definition before we capture it, so it disables specialization. */
    if (!rb_method_basic_definition_p(CLASS_OF(owner), rb_intern("singleton_method_added"))) return;
    tumbler_capture_enabled = 1;
    tumbler_call_owner = owner;
    rb_gc_register_address(&tumbler_call_owner);
    for (int i = 0; i < TUMBLER_METHOD_COUNT; ++i) {
        tumbler_expected_methods[i] = Qnil;
        rb_gc_register_address(&tumbler_expected_methods[i]);
    }
}

static void tumbler_capture_method(VALUE owner, int index) {
    if (!tumbler_capture_enabled) return;
    /* Method entries are VM-managed objects. Registered roots keep snapshots
     * alive/pinned; an old entry must not be freed/reused after replacement. */
    const void *entry = tumbler_lookup(CLASS_OF(owner), tumbler_method_ids[index]);
    if (entry) tumbler_expected_methods[index] = (VALUE)entry;
}

static int tumbler_same_method(VALUE receiver, int index) {
    if (!tumbler_capture_enabled || receiver != tumbler_call_owner) return 0;
    const void *current = tumbler_lookup(CLASS_OF(receiver), tumbler_method_ids[index]);
    return current && (VALUE)current == tumbler_expected_methods[index];
}
