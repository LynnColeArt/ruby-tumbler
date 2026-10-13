/* This optional region uses public rb_str_times. Its tracing guard is a pinned
   ELF data-symbol adapter; an unknown build/layout always uses the VM factory. */
static const rb_event_flag_t *class_trace_history;
static unsigned long class_literal_repeat_count;

static int class_find_trace_history(struct dl_phdr_info *info, size_t size, void *data) {
    (void)size; (void)data;
    uintptr_t base = info->dlpi_addr;
    if (!tumbler_lookup || base + TUMBLER_LOOKUP_ANCHOR != (uintptr_t)rb_method_boundp ||
        !TUMBLER_TRACE_HISTORY_OFFSET) return 0;
    for (int i = 0; i < info->dlpi_phnum; i++) {
        const ElfW(Phdr) *header = &info->dlpi_phdr[i];
        uintptr_t offset = TUMBLER_TRACE_HISTORY_OFFSET;
        if (header->p_type == PT_LOAD && (header->p_flags & (PF_R | PF_W)) == (PF_R | PF_W) &&
            offset >= header->p_vaddr && offset - header->p_vaddr <= header->p_memsz &&
            sizeof(rb_event_flag_t) <= header->p_memsz - (offset - header->p_vaddr) &&
            (base + offset) % _Alignof(rb_event_flag_t) == 0) {
            class_trace_history = (const rb_event_flag_t *)(base + offset);
            return 1;
        }
    }
    return 1;
}

static VALUE class_literal_repeat(int literal, VALUE count) {
    /* The VM's history mask only grows, including across Ractors. Once tracing
       has ever been enabled, keep actual receivers and sends in the generic
       path. No proof or target is cached across an application callback. */
    if (!class_trace_history || *class_trace_history || !FIXNUM_P(count) ||
        FIX2LONG(count) < 0 ||
        !rb_method_basic_definition_p(rb_cString, operators[2]) ||
        !rb_method_boundp(rb_cString, operators[2], 3)) return Qundef;
    return rb_str_times(literal_values[literal], count);
}
