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

enum { RT_STRING=1, RT_BIGINT, RT_CALLBACK };
enum { RT_INT, RT_LITERAL, RT_MOVE, RT_BOOL, RT_LOAD_NIL, RT_LOAD_SELF,
       RT_OPERATOR, RT_BYTESIZE, RT_CALL, RT_CALLBACK_CALL, RT_JUMP, RT_BRANCH, RT_RETURN };
enum { RT_ADD, RT_SUB, RT_MUL, RT_LT, RT_LE, RT_GT, RT_GE, RT_EQ, RT_STRING_ADD, RT_STRING_SIZE, RT_CORE_COUNT };
typedef struct {
    int op, dst, a, b, id, argc, arguments[16];
    int64_t immediate;
} RTInstruction;
typedef struct {
    const char *name;
    int required, parameters, slots, count;
    RTValue defaults[16];
    const RTInstruction *code;
} RTDefinition;
typedef struct { const unsigned char *bytes; size_t length; } RTLiteral;
typedef struct RTState RTState;
typedef int (*RTScalarFunction)(int64_t *, int64_t *, int64_t *);
typedef RTValue (*RTValueFunction)(RTState *, RTValue *);
typedef struct {
    RTScalarFunction scalar;
    RTValueFunction value;
    uint64_t dependencies;
    unsigned core_mask;
    int result_kind;
} RTNative;
typedef struct {
    int method_count, literal_count;
    const RTDefinition *definitions;
    const RTLiteral *literals;
    const RTNative *native;
    const char *owner;
} RTProgram;

typedef struct RTObject {
    struct RTObject *next;
    unsigned kind, marked, frozen;
    size_t size, length;
    union {
        unsigned char *bytes;
        struct { int sign; uint32_t *limbs; } bigint;
        int callback;
    } as;
} RTObject;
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
    RTRoot *roots;
    RTObject *objects;
    uint64_t revision;
    unsigned changed_core;
    int core_modes[RT_CORE_COUNT], core_private[RT_CORE_COUNT];
    int native_enabled, cache_enabled, gc_stress, error, depth;
    const char *error_name;
    uint64_t operation_steps;
    size_t heap_bytes, peak_heap_bytes, live_objects, peak_objects, threshold;
    uint64_t allocations, collections, native_calls, generic_calls, guard_scans, cache_hits, bailouts, callbacks;
    uint64_t instructions;
};
extern volatile sig_atomic_t rt_cancelled;
RTState *rt_create(const RTProgram *program, int native_enabled, int cache_enabled);
void rt_destroy(RTState *state);
void rt_collect(RTState *state);
RTValue rt_invoke(RTState *state, int method, int argc, const RTValue *arguments, int public_call);
RTValue rt_string_join(RTState *state, int count, const RTValue *parts, int length_only);
RTValue rt_string_new(RTState *state, const unsigned char *bytes, size_t length, int frozen);
RTValue rt_integer_parse(RTState *state, const char *decimal);
int rt_find_method(RTState *state, const char *name);
void rt_define(RTState *state, int target, int body);
void rt_visibility(RTState *state, int target, int private_method);
void rt_core_change(RTState *state, int core, int mode, int private_method);
void rt_print_result(RTState *state, RTValue value);
void rt_print_stats(RTState *state);
int rt_cli(const RTProgram *program, int argc, char **argv);
#endif
