#ifndef TUMBLER_OWNED_RUNTIME_H
#define TUMBLER_OWNED_RUNTIME_H
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <signal.h>

/* This ABI belongs to Tumbler. It contains no CRuby VALUE or VM layout. */
typedef uintptr_t RTValue;
#define RT_NIL ((RTValue)2)
#define RT_FALSE ((RTValue)4)
#define RT_TRUE ((RTValue)6)
#define RT_SELF ((RTValue)10)
#define RT_MIN_INT (-INT64_C(4611686018427387904))
#define RT_MAX_INT INT64_C(4611686018427387903)
static inline int rt_small(RTValue value) { return (value & 1) != 0; }
static inline int64_t rt_unbox(RTValue value) { return (int64_t)value >> 1; }
static inline RTValue rt_box(int64_t value) { return ((uint64_t)value << 1) | 1; }
static inline int rt_truth(RTValue value) { return value != RT_NIL && value != RT_FALSE; }

enum { RT_STRING=1, RT_BIGINT, RT_CALLBACK, RT_ARRAY, RT_HASH, RT_CELL, RT_CLOSURE, RT_HOST_CALLBACK, RT_BORROWED_CELL, RT_BORROWED_CLOSURE, RT_INSTANCE, RT_IO };
enum { RT_INT, RT_LITERAL, RT_MOVE, RT_BOOL, RT_LOAD_NIL, RT_LOAD_SELF,
       RT_OPERATOR, RT_BYTESIZE, RT_CALL, RT_CALLBACK_CALL, RT_JUMP, RT_BRANCH, RT_RETURN,
       RT_ARRAY_NEW, RT_HASH_NEW, RT_BUILTIN, RT_CELL_GET, RT_CELL_SET, RT_CLOSURE_NEW,
       RT_PROTECT, RT_UNPROTECT, RT_RESCUE, RT_PROPAGATE, RT_ENSURE_ENTER, RT_ENSURE_EXIT, RT_RAISE, RT_LOCAL_ENTER, RT_LOCAL_EXIT,
       RT_CALL_BLOCK, RT_LOAD_BLOCK, RT_BLOCK_GIVEN, RT_YIELD, RT_EACH, RT_EACH_START, RT_EACH_NEXT, RT_BIND_GET, RT_BIND_SET, RT_CALL_BORROW, RT_RECEIVER, RT_CLASS_VALUE, RT_IVAR_GET, RT_IVAR_SET, RT_SEND, RT_OBJECT_OPERATOR, RT_SEND_BORROW, RT_BLOCK_PROC, RT_OP_COUNT };
enum { RT_ADD, RT_SUB, RT_MUL, RT_LT, RT_LE, RT_GT, RT_GE, RT_EQ, RT_STRING_ADD, RT_STRING_SIZE,
       RT_ARRAY_PUSH, RT_ARRAY_GET, RT_ARRAY_SET, RT_ARRAY_SIZE, RT_HASH_GET, RT_HASH_SET, RT_HASH_SIZE,
       RT_HASH_KEYS, RT_ARRAY_CLEAR, RT_HASH_CLEAR, RT_IDENTITY, RT_FREEZE, RT_FROZEN,
       RT_INT_TO_S, RT_STRING_TO_S, RT_ARRAY_EQ, RT_HASH_EQ, RT_ARRAY_LENGTH, RT_HASH_LENGTH,
       RT_STRING_PUSH, RT_STRING_CLEAR, RT_ARRAY_EACH, RT_CORE_COUNT };
enum { RT_B_GET, RT_B_SET, RT_B_PUSH, RT_B_SIZE, RT_B_LENGTH, RT_B_KEYS, RT_B_CLEAR, RT_B_IDENTITY, RT_B_FREEZE, RT_B_FROZEN, RT_B_TO_S };
typedef struct {
    int op, dst, a, b, id, argc, arguments[16];
    int64_t immediate;
} RTInstruction;
typedef struct RTState RTState;
struct RTDefinition;
typedef RTValue (*RTActivationFunction)(RTState *, const struct RTDefinition *, RTValue *, RTValue, RTValue);
typedef struct RTDefinition {
    const char *name;
    int required, parameters, slots, count;
    RTValue defaults[16];
    const RTInstruction *code;
    uint64_t cell_mask;
    int capture_count, capture_slots[16];
    int handler_capacity, pending_capacity;
    int strict_arity;
    RTActivationFunction activation;
} RTDefinition;
typedef struct { const unsigned char *bytes; size_t length; } RTLiteral;
typedef int (*RTScalarFunction)(int64_t *, int64_t *, int64_t *);
typedef RTValue (*RTValueFunction)(RTState *, RTValue *);
/* Candidate: 1 returns a value, 0 enters bytecode, -1 reports an error.
 * Returning 0 is permitted only before externally visible effects. */
typedef int (*RTTryValueFunction)(RTState *, RTValue *, RTValue *);
typedef struct {
    RTScalarFunction scalar;
    RTValueFunction value;
    uint64_t dependencies;
    unsigned core_mask;
    int result_kind;
    RTTryValueFunction try_value;
    RTTryValueFunction object_value;
} RTNative;
typedef struct { int closure, capture_count, captures[16]; uint64_t bodies; } RTBorrowSite;
/* Classes/constants are closed at build time; method bodies and visibility
 * remain live. Class values use a distinct nonpointer immediate tag. */
#define RT_CLASS_TAG ((RTValue)14)
static inline RTValue rt_class_value(int id) { return ((RTValue)id << 4) | RT_CLASS_TAG; }
static inline int rt_is_class(RTValue value) { return (value & 15) == RT_CLASS_TAG; }
typedef struct {
    int count, selector_count, ivar_count, entry;
    const char *const *names, *const *selectors;
    const int *parents, *bindings;
    int private_count;
    const int *private_methods;
} RTClasses;
typedef struct { uint64_t revision; int method; } RTLookup;
typedef struct {
    int method_count, literal_count;
    const RTDefinition *definitions;
    const RTLiteral *literals;
    const RTNative *native;
    const char *owner;
    int closure_count;
    const RTDefinition *closures;
    const RTDefinition *escape_definitions;
    const RTBorrowSite *borrow_sites;
    const RTClasses *classes;
    uint64_t borrow_bodies;
} RTProgram;

typedef struct { RTValue (*function)(RTState *, void *, int, const RTValue *); void *context; RTValue retained; } RTHostCallback;
typedef struct RTObject {
    struct RTObject *next;
    struct RTObject *mark_next;
    unsigned kind, marked, frozen, interned;
    size_t size, length;
    union {
        struct { unsigned char *bytes; size_t capacity; } string;
        struct { int sign; uint32_t *limbs; } bigint;
        int callback;
        struct { RTValue *items; size_t capacity; } cells;
        RTHostCallback *host;
    } as;
} RTObject;
static inline int rt_value_kind(RTValue value, unsigned kind) {
    return value && (value & 7) == 0 && ((RTObject *)value)->kind == kind;
}
/* Masked roots keep selected addressable bindings live through callback writes.
 * The ordinary contiguous-root ABI keeps its three fields. */
#define RT_ROOT_MASKED SIZE_MAX
typedef struct { RTValue *values; uint64_t mask; } RTBindingRoots;
typedef struct RTRoot {
    struct RTRoot *previous;
    RTValue *values;
    size_t count;
} RTRoot;
typedef struct { uint64_t revision; int valid; } RTProof;
struct RTState {
    const RTProgram *program;
    int *bodies;
    unsigned char *visibility;
    RTProof *proofs;
    RTValue *literals;
    RTValue external[16], retained[32], last;
    RTValue receiver, entry_receiver;
    RTLookup *lookups;
    uint64_t lookup_scans, lookup_hits;
    int object_leaves_enabled, object_primitives_enabled;
    uint64_t object_leaf_calls, object_leaf_fallbacks, object_primitive_calls;
    int object_borrow_enabled;
    uint64_t object_borrow_calls, object_borrow_fallbacks;
    uint64_t object_borrow_promotions;
    RTRoot *roots;
    RTObject *objects;
    RTObject *mark_work;
    uint64_t revision;
    unsigned changed_core;
    int core_modes[RT_CORE_COUNT], core_private[RT_CORE_COUNT];
    /* inline_cells: 0 separate, 1 all initial payloads, 2 at most four entries. */
    int native_enabled, cache_enabled, graph_enabled, consumer_enabled, fusion_enabled, inline_cells, gc_stress, error, depth, self_frozen, cleanup_depth, escape_enabled, borrow_enabled, activation_enabled;
    const char *error_name;
    uint64_t operation_steps;
    size_t heap_bytes, peak_heap_bytes, live_objects, peak_objects, threshold;
    uint64_t allocations, collections, native_calls, generic_calls, guard_scans, cache_hits, bailouts, callbacks;
    uint64_t instructions, native_activations;
#ifdef TUMBLER_PROFILE
    uint64_t opcode_counts[RT_OP_COUNT];
#endif
    uint64_t graph_calls, marked_objects, traced_edges, buffer_growths, container_allocations, cell_allocations;
    uint64_t consumer_calls, fusion_calls;
    uint64_t writer_calls, writer_fusion_calls, string_growths, bytes_written;
    /* Appended to preserve the prefix used by existing generated activations.
     * Initial String payloads <=32 bytes (including NUL) can share their header. */
    int inline_strings;
    uint64_t string_buffer_allocations, string_inline_allocations, string_spills, string_reembeds;
};
extern volatile sig_atomic_t rt_cancelled;
RTState *rt_create(const RTProgram *program, int native_enabled, int cache_enabled);
void rt_destroy(RTState *state);
void rt_collect(RTState *state);
RTValue rt_invoke(RTState *state, int method, int argc, const RTValue *arguments, int public_call);
RTValue rt_invoke_block(RTState *, int, int, const RTValue *, int, RTValue);
RTValue rt_host_callback_new(RTState *, RTValue (*)(RTState *, void *, int, const RTValue *), void *, RTValue);
/* Host-owned callback storage lives with the GC object; retained is traced. */
RTValue rt_host_callback_storage(RTState *, RTValue (*)(RTState *, void *, int, const RTValue *), size_t, RTValue);
RTValue rt_io_new(RTState *, int errors, RTValue bytes);
int rt_selector(RTState *, const char *);
int rt_host_responds(RTState *, RTValue, int);
RTValue rt_string_join(RTState *state, int count, const RTValue *parts, int length_only);
RTValue rt_string_new(RTState *state, const unsigned char *bytes, size_t length, int frozen);
RTValue rt_string_append_parts(RTState *state, RTValue destination, int count, const RTValue *parts);
RTValue rt_string_push(RTState *state, RTValue destination, RTValue value);
RTValue rt_integer_parse(RTState *state, const char *decimal);
RTValue rt_array_new(RTState *state, int count, const RTValue *values);
RTValue rt_hash_new(RTState *state, size_t capacity);
RTValue rt_hash_set(RTState *state, RTValue hash, RTValue key, RTValue value);
RTValue rt_builtin(RTState *state, int op, RTValue receiver, int argc, const RTValue *arguments);
RTValue rt_integer_to_s(RTState *state, RTValue value);
int rt_find_method(RTState *state, const char *name);
RTValue rt_send(RTState *, RTValue, int, int, const RTValue *, int, RTValue);
RTValue rt_instance_new(RTState *, int);
RTValue rt_ivar_get(RTState *, int);
RTValue rt_ivar_set(RTState *, int, RTValue);
void rt_define(RTState *state, int target, int body);
void rt_visibility(RTState *state, int target, int private_method);
void rt_core_change(RTState *state, int core, int mode, int private_method);
void rt_print_result(RTState *state, RTValue value);
void rt_print_stats(RTState *state);
int rt_cli(const RTProgram *program, int argc, char **argv);
#endif
