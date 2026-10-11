#define _GNU_SOURCE
#include "owned_activation.h"
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <time.h>
#include <ctype.h>
#include <unistd.h>

volatile sig_atomic_t rt_cancelled;
static int rt_pointer(RTValue value) { return value && (value & 7) == 0; }
static RTObject *rt_object_value(RTValue value) { return (RTObject *)value; }
static int rt_kind(RTValue value, unsigned kind) { return rt_pointer(value) && rt_object_value(value)->kind == kind; }
void rt_fail(RTState *state, int error, const char *name) {
    if (!state->error) { state->error = error; state->error_name = name; }
}

static void rt_mark(RTState *state, RTValue value) {
    if (rt_pointer(value)) {
        RTObject *object = rt_object_value(value);
        /* Frame descriptors are traced but never linked into the managed heap.
         * Proofs prohibit publication; their lifetime spans this synchronous call. */
        if (object->kind == RT_BORROWED_CELL || object->kind == RT_BORROWED_CLOSURE) {
            /* Borrowed descriptors use next as their one-time promotion link;
             * they never participate in the collector's managed-object list. */
            if(object->kind == RT_BORROWED_CLOSURE && object->next)rt_mark(state,(RTValue)object->next);
            for (size_t i=0;i<object->length;++i) { rt_mark(state,object->as.cells.items[i]); state->traced_edges++; }
            return;
        }
        if (object->marked) return;
        object->marked = 1;
        object->mark_next = state->mark_work;
        state->mark_work = object;
        state->marked_objects++;
    }
}

static void rt_free_object(RTObject *object) {
    if (object->kind == RT_STRING && object->as.string.bytes != (unsigned char *)(object+1)) free(object->as.string.bytes);
    if (object->kind == RT_BIGINT) free(object->as.bigint.limbs);
    if ((object->kind == RT_ARRAY || object->kind == RT_HASH || object->kind == RT_CELL || object->kind == RT_CLOSURE) && object->as.cells.items != (RTValue *)(object + 1)) free(object->as.cells.items);
    free(object);
}

void rt_collect(RTState *state) {
    state->mark_work = NULL;
    for (int i = 0; i < state->program->literal_count; ++i) rt_mark(state, state->literals[i]);
    for (int i = 0; i < 16; ++i) rt_mark(state, state->external[i]);
    for (int i = 0; i < 32; ++i) rt_mark(state, state->retained[i]);
    rt_mark(state, state->last);
    rt_mark(state, state->receiver);
    rt_mark(state, state->entry_receiver);
    for (RTRoot *root = state->roots; root; root = root->previous) {
        if(root->count==RT_ROOT_MASKED){
            RTBindingRoots *bindings=(RTBindingRoots *)root->values;
            uint64_t mask=bindings->mask;
            while(mask){
                unsigned slot=(unsigned)__builtin_ctzll(mask);
                rt_mark(state,bindings->values[slot]);mask&=mask-1;
            }
        }else for (size_t i = 0; i < root->count; ++i) rt_mark(state, root->values[i]);
    }
    /* Intrusive gray links avoid both recursive C traversal and scratch-space
     * allocation during GC. Cycles and shared children are visited once. */
    while (state->mark_work) {
        RTObject *object = state->mark_work;
        state->mark_work = object->mark_next;
        object->mark_next = NULL;
        size_t count = (object->kind == RT_ARRAY || object->kind == RT_CELL || object->kind == RT_CLOSURE || object->kind == RT_INSTANCE || object->kind == RT_IO) ? object->length : object->kind == RT_HASH ? object->length * 2 : 0;
        if (object->kind == RT_HOST_CALLBACK) { rt_mark(state, object->as.host->retained); state->traced_edges++; }
        for (size_t i = 0; i < count; ++i) { rt_mark(state, object->as.cells.items[i]); state->traced_edges++; }
    }
    RTObject **cursor = &state->objects;
    while (*cursor) {
        RTObject *object = *cursor;
        if (object->marked) { object->marked = 0; cursor = &object->next; }
        else {
            *cursor = object->next;
            state->heap_bytes -= object->size;
            state->live_objects--;
            rt_free_object(object);
        }
    }
    state->collections++;
    state->threshold = state->heap_bytes > (SIZE_MAX - 4096)/2 ? SIZE_MAX : state->heap_bytes * 2 + 4096;
    if (state->threshold < 65536) state->threshold = 65536;
}

static int rt_inline_container(RTState *state,unsigned kind,size_t payload){
    size_t limit=(kind==RT_HASH?8:4)*sizeof(RTValue);
    return state->inline_cells==1 || (state->inline_cells==2 && payload<=limit);
}

static RTObject *rt_allocate(RTState *state, unsigned kind, size_t payload) {
    if (payload > SIZE_MAX - sizeof(RTObject)) { rt_fail(state, 6, NULL); return NULL; }
    size_t size = sizeof(RTObject) + payload;
    if (state->gc_stress || size > state->threshold || state->heap_bytes > state->threshold - size)
        rt_collect(state);
    RTObject *object = calloc(1, (((kind == RT_ARRAY || kind == RT_HASH) && rt_inline_container(state,kind,payload)) || (kind == RT_STRING && state->inline_strings && payload<=32) || kind == RT_CELL || kind == RT_CLOSURE || kind == RT_HOST_CALLBACK || kind == RT_INSTANCE || kind == RT_IO) ? size : sizeof(*object));
    if (!object) { rt_fail(state, 6, NULL); return NULL; }
    object->kind = kind; object->size = size;
    if (kind == RT_ARRAY || kind == RT_HASH) state->container_allocations++;
    object->next = state->objects; state->objects = object;
    state->heap_bytes += size; state->live_objects++; state->allocations++;
    if (state->heap_bytes > state->peak_heap_bytes) state->peak_heap_bytes = state->heap_bytes;
    if (state->live_objects > state->peak_objects) state->peak_objects = state->live_objects;
    return object;
}

/* Packed extent remains in the allocation after spilling. Derive it from
 * exact storage accounting, keeping the public object header at 64 bytes. */
static size_t rt_string_inline_capacity(const RTObject *o){
    return o->as.string.bytes==(const unsigned char *)(o+1) ? o->as.string.capacity : o->size-sizeof(*o)-o->as.string.capacity;
}
static RTObject *rt_string_allocate(RTState *s,size_t length){
    if(length==SIZE_MAX){rt_fail(s,2,NULL);return NULL;}
    RTObject *o=rt_allocate(s,RT_STRING,length+1);if(!o)return NULL;
    if(s->inline_strings && length+1<=32){o->as.string.bytes=(unsigned char *)(o+1);s->string_inline_allocations++;}
    else{
        o->as.string.bytes=malloc(length+1);
        if(!o->as.string.bytes){rt_fail(s,6,NULL);return NULL;}
        s->string_buffer_allocations++;
    }
    o->as.string.capacity=length+1;return o;
}
RTValue rt_string_new(RTState *state, const unsigned char *bytes, size_t length, int frozen) {
    RTObject *object=rt_string_allocate(state,length);if(!object)return RT_NIL;
    memcpy(object->as.string.bytes,bytes,length);object->as.string.bytes[length]=0;
    object->length=length;object->frozen=frozen;return (RTValue)object;
}
static void rt_replace(RTState *state, RTValue value, const unsigned char *bytes, size_t length) {
    if (!rt_kind(value, RT_STRING)) {
        if (rt_kind(value, RT_ARRAY) || rt_kind(value, RT_HASH)) rt_fail(state, rt_object_value(value)->frozen ? 5 : 1, NULL);
        else rt_fail(state, 3, "replace");
        return;
    }
    RTObject *object=rt_object_value(value);
    if(object->frozen){rt_fail(state,5,NULL);return;}
    size_t packed=rt_string_inline_capacity(object);
    if(length==SIZE_MAX || length+1>SIZE_MAX-sizeof(*object)-packed){rt_fail(state,2,NULL);return;}
    size_t capacity=length+1;unsigned char *old=object->as.string.bytes,*replacement;
    int was_inline=old==(unsigned char *)(object+1),to_inline=packed && capacity<=packed;
    if(to_inline){replacement=(unsigned char *)(object+1);capacity=packed;}
    else{
        replacement=malloc(capacity);if(!replacement){rt_fail(state,6,NULL);return;}
        state->string_buffer_allocations++;
    }
    /* The source may overlap this String, including a slice of an old external
     * buffer that is about to return to its original packed storage. */
    memmove(replacement,bytes,length);replacement[length]=0;
    if(!was_inline)free(old);
    if(was_inline && !to_inline)state->string_spills++;
    if(!was_inline && to_inline)state->string_reembeds++;
    size_t size=sizeof(*object)+packed+(to_inline?0:capacity);
    state->heap_bytes-=object->size;state->heap_bytes+=size;object->size=size;
    object->length=length;object->as.string.bytes=replacement;object->as.string.capacity=capacity;
    if(state->heap_bytes>state->peak_heap_bytes)state->peak_heap_bytes=state->heap_bytes;
}

/* Sign/magnitude limb arithmetic supplies the generic overflow path. Native
 * i64 regions must never silently turn Ruby's arbitrary-precision arithmetic
 * into machine overflow. This intentionally small library implements +,-,*. */
typedef struct { int sign; size_t length; const uint32_t *limbs; uint32_t local[2]; } RTNumber;
static int rt_number(RTState *state, RTValue value, RTNumber *out) {
    if (rt_small(value)) {
        int64_t number = rt_unbox(value);
        uint64_t magnitude = number < 0 ? (uint64_t)(-number) : (uint64_t)number;
        out->sign = (number > 0) - (number < 0);
        out->local[0] = (uint32_t)magnitude; out->local[1] = magnitude >> 32;
        out->length = out->local[1] ? 2 : magnitude ? 1 : 0; out->limbs = out->local;
        return 1;
    }
    if (rt_kind(value, RT_BIGINT)) {
        RTObject *object = rt_object_value(value);
        out->sign = object->as.bigint.sign; out->length = object->length;
        out->limbs = object->as.bigint.limbs; return 1;
    }
    rt_fail(state, 1, NULL); return 0;
}

static RTValue rt_big_make(RTState *state, int sign, uint32_t *digits, size_t length) {
    while (length && !digits[length-1]) --length;
    if (length <= 2) {
        uint64_t magnitude = length ? digits[0] : 0;
        if (length == 2) magnitude |= (uint64_t)digits[1] << 32;
        uint64_t limit = sign < 0 ? (uint64_t)(-RT_MIN_INT) : (uint64_t)RT_MAX_INT;
        if (magnitude <= limit) {
            free(digits);
            return rt_box(sign < 0 ? -(int64_t)magnitude : (int64_t)magnitude);
        }
    }
    RTObject *object = rt_allocate(state, RT_BIGINT, length * sizeof(uint32_t));
    if (!object) { free(digits); return RT_NIL; }
    object->length = length; object->as.bigint.sign = sign;
    object->as.bigint.limbs = digits; return (RTValue)object;
}

static int rt_magnitude_compare(const RTNumber *left, const RTNumber *right) {
    if (left->length != right->length) return left->length > right->length ? 1 : -1;
    for (size_t i = left->length; i > 0; --i)
        if (left->limbs[i-1] != right->limbs[i-1]) return left->limbs[i-1] > right->limbs[i-1] ? 1 : -1;
    return 0;
}

static RTValue rt_arithmetic(RTState *state, int op, RTValue a, RTValue b) {
    /* The interpreter shares immediate values with native code. Keep ordinary
     * arithmetic off the allocator too; only overflow needs limb storage. */
    if (rt_small(a) && rt_small(b)) {
        int64_t left = rt_unbox(a), right = rt_unbox(b), result;
        if (op >= RT_LT) {
            int truth = op == RT_LT ? left < right : op == RT_LE ? left <= right :
                        op == RT_GT ? left > right : op == RT_GE ? left >= right : left == right;
            return truth ? RT_TRUE : RT_FALSE;
        }
        int overflow = op == RT_ADD ? __builtin_add_overflow(left, right, &result) :
                       op == RT_SUB ? __builtin_sub_overflow(left, right, &result) : __builtin_mul_overflow(left, right, &result);
        if (!overflow && result >= RT_MIN_INT && result <= RT_MAX_INT) return rt_box(result);
    }
    RTNumber left, right;
    if (!rt_number(state, a, &left) || !rt_number(state, b, &right)) return RT_NIL;
    int comparison = left.sign != right.sign ? (left.sign > right.sign ? 1 : -1) : left.sign * rt_magnitude_compare(&left, &right);
    if (op >= RT_LT) {
        int result = op == RT_LT ? comparison < 0 : op == RT_LE ? comparison <= 0 :
                     op == RT_GT ? comparison > 0 : op == RT_GE ? comparison >= 0 : comparison == 0;
        return result ? RT_TRUE : RT_FALSE;
    }
    if (op == RT_SUB) right.sign = -right.sign;
    size_t capacity = op == RT_MUL ? left.length + right.length : (left.length > right.length ? left.length : right.length) + 1;
    if (capacity > SIZE_MAX/sizeof(uint32_t)) { rt_fail(state, 6, NULL); return RT_NIL; }
    uint32_t *digits = calloc(capacity ? capacity : 1, sizeof(*digits));
    if (!digits) { rt_fail(state, 6, NULL); return RT_NIL; }
    int sign;
    if (op == RT_MUL) {
        sign = left.sign * right.sign;
        for (size_t i = 0; i < left.length; ++i) {
            uint64_t carry = 0;
            for (size_t j = 0; j < right.length; ++j) {
                uint64_t next = (uint64_t)left.limbs[i] * right.limbs[j] + digits[i+j] + carry;
                digits[i+j] = (uint32_t)next; carry = next >> 32;
            }
            digits[i+right.length] = (uint32_t)carry;
        }
    } else if (left.sign == right.sign) {
        sign = left.sign; uint64_t carry = 0;
        for (size_t i = 0; i < capacity; ++i) {
            uint64_t next = carry + (i < left.length ? left.limbs[i] : 0) + (i < right.length ? right.limbs[i] : 0);
            digits[i] = (uint32_t)next; carry = next >> 32;
        }
    } else {
        int order = rt_magnitude_compare(&left, &right);
        const RTNumber *larger = order >= 0 ? &left : &right, *smaller = order >= 0 ? &right : &left;
        sign = larger->sign; uint64_t borrow = 0;
        for (size_t i = 0; i < larger->length; ++i) {
            uint64_t sub = (i < smaller->length ? smaller->limbs[i] : 0) + borrow;
            uint64_t digit = larger->limbs[i]; digits[i] = (uint32_t)(digit - sub); borrow = digit < sub;
        }
    }
    return rt_big_make(state, sign, digits, capacity);
}

RTValue rt_integer_parse(RTState *state, const char *decimal) {
    int sign = 1;
    if (*decimal == '-' || *decimal == '+') { if (*decimal == '-') sign = -1; ++decimal; }
    if (!*decimal) { rt_fail(state, 2, NULL); return RT_NIL; }
    size_t capacity = 4, length = 0;
    uint32_t *digits = calloc(capacity, sizeof(*digits));
    if (!digits) { rt_fail(state, 6, NULL); return RT_NIL; }
    for (; *decimal; ++decimal) {
        if (!isdigit((unsigned char)*decimal)) { free(digits); rt_fail(state, 2, NULL); return RT_NIL; }
        uint64_t carry = (unsigned)(*decimal - '0');
        for (size_t i = 0; i < length; ++i) {
            uint64_t next = (uint64_t)digits[i] * 10 + carry; digits[i] = (uint32_t)next; carry = next >> 32;
        }
        if (carry) {
            if (length == capacity) {
                capacity *= 2;
                uint32_t *next = realloc(digits, capacity * sizeof(*digits));
                if (!next) { free(digits); rt_fail(state, 6, NULL); return RT_NIL; }
                digits = next;
            }
            digits[length++] = (uint32_t)carry;
        }
    }
    return rt_big_make(state, sign, digits, length);
}

RTValue rt_string_join(RTState *state, int count, const RTValue *parts, int length_only) {
    size_t length = 0;
    for (int i = 0; i < count; ++i) {
        if (!rt_kind(parts[i], RT_STRING)) { rt_fail(state, 1, NULL); return RT_NIL; }
        size_t next = rt_object_value(parts[i])->length;
        if (next > SIZE_MAX - length - 1) { rt_fail(state, 2, NULL); return RT_NIL; }
        length += next;
    }
    if (length_only) {
        if (length > RT_MAX_INT) { rt_fail(state, 2, NULL); return RT_NIL; }
        return rt_box((int64_t)length);
    }
    /* Native fragments may be stack-held values; publish exact roots before GC.
     * This collector does not move objects, and no byte pointer crosses GC. */
    RTRoot root = {state->roots, (RTValue *)parts, (size_t)count}; state->roots = &root;
    RTObject *object = rt_string_allocate(state,length);
    state->roots = root.previous;
    if (!object) return RT_NIL;
    size_t offset = 0;
    for (int i = 0; i < count; ++i) {
        RTObject *part = rt_object_value(parts[i]);
        memcpy(object->as.string.bytes + offset, part->as.string.bytes, part->length); offset += part->length;
    }
    object->as.string.bytes[length] = 0; object->length = length; object->as.string.capacity = length + 1;
    return (RTValue)object;
}

int rt_find_method(RTState *state, const char *name) {
    for (int i = 0; i < state->program->method_count; ++i)
        if (!strcmp(name, state->program->definitions[i].name)) return i;
    return -1;
}

static void rt_revision(RTState *state) {
    if (state->revision == UINT64_MAX) { rt_fail(state, 4, NULL); return; }
    state->revision++;
}
void rt_define(RTState *state, int target, int body) {
    if (target < 0 || target >= state->program->method_count || body < -1 || body >= state->program->method_count) {
        rt_fail(state, 2, NULL); return;
    }
    if(state->program->classes && body>=0){
        const RTClasses *c=state->program->classes;
        int target_owner=-1,body_owner=-1;
        for(int owner=0;owner<c->count;++owner)for(int selector=0;selector<c->selector_count;++selector){
            int id=c->bindings[(size_t)owner*c->selector_count+selector];
            if(id==target)target_owner=owner;
            if(id==body)body_owner=owner;
        }
        int compatible=0;
        for(int owner=target_owner;owner>=0;owner=c->parents[owner])if(owner==body_owner){compatible=1;break;}
        if(!compatible){rt_fail(state,1,NULL);return;}
    }
    rt_revision(state);
    if (!state->error) { state->bodies[target] = body; state->visibility[target] = 0; }
}
void rt_visibility(RTState *state, int target, int private_method) {
    if (target < 0 || target >= state->program->method_count) { rt_fail(state, 2, NULL); return; }
    rt_revision(state); if (!state->error) state->visibility[target] = private_method;
}
void rt_core_change(RTState *state, int core, int mode, int private_method) {
    if (core < 0 || core >= RT_CORE_COUNT || mode < 0 || mode > 1) { rt_fail(state, 2, NULL); return; }
    if (mode && core != RT_ADD && core != RT_STRING_ADD && core != RT_STRING_SIZE && core != RT_STRING_PUSH) { rt_fail(state, 2, NULL); return; }
    rt_revision(state);
    if (state->error) return;
    state->core_modes[core] = mode; state->core_private[core] = private_method;
    if (mode || private_method) state->changed_core |= 1u << core;
    else state->changed_core &= ~(1u << core);
}

static int rt_proof(RTState *state, int method, const RTNative *native) {
    RTProof *proof = &state->proofs[method];
    if (state->cache_enabled && proof->revision == state->revision) { state->cache_hits++; return proof->valid; }
    state->guard_scans++;
    int valid = !(state->changed_core & native->core_mask);
    uint64_t dependencies = native->dependencies;
    for (int i = 0; valid && i < state->program->method_count; ++i)
        if ((dependencies & (UINT64_C(1) << i)) && state->bodies[i] != i) valid = 0;
    proof->revision = state->revision; proof->valid = valid;
    return valid;
}

#include "owned_graphs.inc"

RTValue rt_operator(RTState *state, int op, RTValue left, RTValue right) {
    if (op == RT_EQ && (rt_kind(left, RT_ARRAY) || rt_kind(left, RT_HASH))) {
        int core = rt_kind(left, RT_ARRAY) ? RT_ARRAY_EQ : RT_HASH_EQ;
        if (state->core_private[core]) { rt_fail(state, 3, "=="); return RT_NIL; }
        return rt_graph_equal(state, left, right);
    }
    int string_add = op == RT_ADD && rt_kind(left, RT_STRING);
    int core = string_add ? RT_STRING_ADD : op;
    static const char *names[] = {"+", "-", "*", "<", "<=", ">", ">=", "==", "+", "bytesize"};
    int numeric_left = rt_small(left) || rt_kind(left, RT_BIGINT);
    if (op == RT_EQ && !numeric_left) {
        if (rt_kind(left, RT_STRING) && rt_kind(right, RT_STRING)) {
            RTObject *a = rt_object_value(left), *b = rt_object_value(right);
            return a->length == b->length && !memcmp(a->as.string.bytes, b->as.string.bytes, a->length) ? RT_TRUE : RT_FALSE;
        }
        return left == right ? RT_TRUE : RT_FALSE;
    }
    if (!numeric_left && !string_add) {
        int unsupported = rt_kind(left, RT_STRING) && (op == RT_MUL || (op >= RT_LT && op <= RT_GE));
        rt_fail(state, unsupported ? 9 : 3, names[op]); return RT_NIL;
    }
    if (state->core_private[core]) { rt_fail(state, 3, names[core]); return RT_NIL; }
    if (string_add) {
        RTValue parts[] = {left, right};
        if (state->core_modes[core]) { parts[0] = right; parts[1] = left; }
        return rt_string_join(state, 2, parts, 0);
    }
    if (op == RT_EQ && ((!rt_small(left) && !rt_kind(left, RT_BIGINT)) || (!rt_small(right) && !rt_kind(right, RT_BIGINT)))) {
        if (rt_kind(left, RT_STRING) && rt_kind(right, RT_STRING)) {
            RTObject *a = rt_object_value(left), *b = rt_object_value(right);
            return a->length == b->length && !memcmp(a->as.string.bytes, b->as.string.bytes, a->length) ? RT_TRUE : RT_FALSE;
        }
        return left == right ? RT_TRUE : RT_FALSE;
    }
    if (state->core_modes[core] && op == RT_ADD) op = RT_SUB;
    if (op >= RT_LT && op <= RT_GE && !rt_small(right) && !rt_kind(right, RT_BIGINT)) { rt_fail(state, 2, NULL); return RT_NIL; }
    return rt_arithmetic(state, op, left, right);
}

/* Lexical bindings are shared cells, and closures own edges to those cells.
 * Both payloads are inline and traced by the ordinary cycle collector. */
RTValue rt_environment(RTState *state, unsigned kind, int count, const RTValue *values) {
    RTRoot root = {state->roots, (RTValue *)values, (size_t)count}; state->roots = &root;
    RTObject *object = rt_allocate(state, kind, (size_t)count * sizeof(RTValue));
    state->roots = root.previous;
    if (!object) return RT_NIL;
    object->as.cells.items = (RTValue *)(object + 1);
    object->length = object->as.cells.capacity = (size_t)count;
    memcpy(object->as.cells.items, values, (size_t)count * sizeof(RTValue));
    return (RTValue)object;
}
static RTValue rt_execute_environment(RTState *, const RTDefinition *, RTValue *, RTValue, RTValue);

RTValue rt_host_callback_new(RTState *s, RTValue (*function)(RTState *, void *, int, const RTValue *), void *context, RTValue retained) {
    RTRoot root={s->roots,&retained,1}; s->roots=&root;
    RTObject *o=rt_allocate(s,RT_HOST_CALLBACK,sizeof(RTHostCallback)); s->roots=root.previous;
    if(!o)return RT_NIL;
    o->as.host=(RTHostCallback *)(o+1);
    o->as.host->function=function; o->as.host->context=context; o->as.host->retained=retained;
    return (RTValue)o;
}

RTValue rt_host_callback_storage(RTState *s, RTValue (*fn)(RTState *, void *, int, const RTValue *), size_t size, RTValue retained) {
    if(size>SIZE_MAX-sizeof(RTHostCallback)){rt_fail(s,6,NULL);return RT_NIL;}
    RTRoot root={s->roots,&retained,1};s->roots=&root;
    RTObject *o=rt_allocate(s,RT_HOST_CALLBACK,sizeof(RTHostCallback)+size);s->roots=root.previous;
    if(!o)return RT_NIL;
    o->as.host=(RTHostCallback *)(o+1);
    *o->as.host=(RTHostCallback){fn,o->as.host+1,retained};
    return (RTValue)o;
}

RTValue rt_callback(RTState *state, RTValue receiver, int argc, const RTValue *arguments) {
    if (rt_kind(receiver, RT_CLOSURE) || rt_kind(receiver, RT_BORROWED_CLOSURE)) {
        RTObject *closure = rt_object_value(receiver);
        int id = (int)rt_unbox(closure->as.cells.items[0]);
        const RTDefinition *definition = &state->program->closures[id];
        if (definition->strict_arity && argc != definition->parameters) { rt_fail(state, 2, NULL); return RT_NIL; }
        RTValue values[16];
        for(int i=0;i<definition->parameters;++i)values[i]=i<argc?arguments[i]:RT_NIL;
        if(!state->program->classes)return rt_execute_environment(state,definition,values,receiver,closure->as.cells.items[1]);
        RTValue saved=state->receiver;
        RTRoot self_root={state->roots,&saved,1};state->roots=&self_root;
        if(state->program->classes)state->receiver=closure->as.cells.items[closure->length-1];
        RTValue result=rt_execute_environment(state, definition, values, receiver, closure->as.cells.items[1]);
        state->receiver=saved;state->roots=self_root.previous;
        return result;
    }
    if (rt_kind(receiver, RT_HOST_CALLBACK)) {
        RTValue roots[17]; roots[0]=receiver;
        for(int i=0;i<argc;++i)roots[i+1]=arguments[i];
        RTRoot root={state->roots,roots,(size_t)argc+1};state->roots=&root;
        state->callbacks++;
        RTObject *o=rt_object_value(receiver);
        RTValue result=o->as.host->function(state,o->as.host->context,argc,arguments);
        state->roots=root.previous; return result;
    }
    if (!rt_kind(receiver, RT_CALLBACK)) { rt_fail(state, 3, "call"); return RT_NIL; }
    state->callbacks++;
    int mode = rt_object_value(receiver)->as.callback;
    if (mode == 1) rt_define(state, rt_find_method(state, "step"), rt_find_method(state, "alternate_step"));
    if (mode == 2) rt_define(state, rt_find_method(state, "decorate"), rt_find_method(state, "alternate_decorate"));
    if (mode == 3) rt_core_change(state, RT_ADD, 1, 0);
    if (mode == 4) rt_collect(state);
    if (mode == 5) {
        if (argc < 1) rt_fail(state, 11, NULL);
        else rt_replace(state, arguments[0], (const unsigned char *)"after", 5);
        rt_collect(state);
    }
    if (mode == 6) rt_fail(state, 4, NULL);
    if (mode == 7) rt_define(state, rt_find_method(state, "each"), rt_find_method(state, "retaining_each"));
    if (mode == 8) rt_define(state, rt_find_method(state, "synchronous"), rt_find_method(state, "keeper"));
    if (mode == 9) rt_define(state, rt_find_method(state, "synchronous"), rt_find_method(state, "synchronous"));
    return RT_NIL;
}

/* A borrowed cell addresses a rooted caller binding, which may already have
 * been promoted by an earlier fallback. Both representations stay live. */
RTValue *rt_binding(RTValue *slot) {
    while (rt_kind(*slot,RT_CELL) || rt_kind(*slot,RT_BORROWED_CELL)) slot=rt_object_value(*slot)->as.cells.items;
    return slot;
}

/* Cache one heap environment, not a Ruby Proc identity. Ruby forwarding-only
 * block parameters pass an internal handler; each downstream materialization
 * may create its own Proc while sharing the same captured bindings. */
static RTValue rt_promote_block(RTState *state, RTValue block) {
    if(!rt_kind(block,RT_BORROWED_CLOSURE))return block;
    RTObject *descriptor=rt_object_value(block);
    if(descriptor->next)return (RTValue)descriptor->next;
    RTValue captures[19];
    if(descriptor->length>19){rt_fail(state,9,NULL);return RT_NIL;}
    for(size_t i=0;i<descriptor->length;++i)captures[i]=descriptor->as.cells.items[i];
    RTRoot root={state->roots,captures,descriptor->length};state->roots=&root;
    captures[1]=rt_promote_block(state,captures[1]);
    size_t end=descriptor->length-(state->program->classes?1:0);
    for(size_t i=2;i<end && !state->error;++i){
        if(rt_kind(captures[i],RT_BORROWED_CELL)){
            RTValue *binding=rt_object_value(captures[i])->as.cells.items;
            while(rt_kind(*binding,RT_BORROWED_CELL))binding=rt_object_value(*binding)->as.cells.items;
            if(!rt_kind(*binding,RT_CELL))*binding=rt_environment(state,RT_CELL,1,binding);
            captures[i]=*binding;
        }
    }
    RTValue result=state->error?RT_NIL:rt_environment(state,RT_CLOSURE,(int)descriptor->length,captures);
    if(!state->error){descriptor->next=rt_object_value(result);descriptor->next->interned=1;state->object_borrow_promotions++;}
    state->roots=root.previous;
    return result;
}

RTValue rt_block_proc(RTState *state, RTValue block) {
    block=rt_promote_block(state,block);
    if(state->error || !rt_kind(block,RT_CLOSURE) || !rt_object_value(block)->interned)return block;
    RTRoot root={state->roots,&block,1};state->roots=&root;
    RTObject *handler=rt_object_value(block);
    RTValue result=rt_environment(state,RT_CLOSURE,(int)handler->length,handler->as.cells.items);
    state->roots=root.previous;
    return result;
}

/* Isolate variable frame storage from ordinary VM activations. Call arguments
 * have already been evaluated; lookup is checked before executing any callee. */
static RTValue rt_borrowed_dispatch(RTState *state, const RTInstruction *code, RTValue **bindings, const RTValue *args, RTValue block, int borrowed, RTValue receiver, int method, int object_call) {
    const RTBorrowSite *site=&state->program->borrow_sites[code->a];
    RTValue captures[19];for(int i=0;i<19;++i)captures[i]=RT_NIL;
    captures[0]=rt_box(site->closure); captures[1]=block;
    int count=site->capture_count+2+object_call;
    if(object_call)captures[count-1]=state->receiver;
    RTRoot capture_root={state->roots,captures,(size_t)count};state->roots=&capture_root;
    RTObject cells[site->capture_count ? site->capture_count : 1], closure={0};
    RTValue result=RT_NIL;
    for(int i=0;i<site->capture_count && !state->error;++i) {
        RTValue *binding=bindings[i];
        if(borrowed) {
            cells[i]=(RTObject){0}; cells[i].kind=RT_BORROWED_CELL; cells[i].length=1; cells[i].as.cells.items=binding;
            captures[i+2]=(RTValue)&cells[i];
        } else {
            if(!rt_kind(*binding,RT_CELL)) *binding=rt_environment(state,RT_CELL,1,binding);
            captures[i+2]=*binding;
        }
    }
    RTValue callback=RT_NIL;
    if(!state->error) {
        if(borrowed) { closure.kind=RT_BORROWED_CLOSURE; closure.length=(size_t)count; closure.as.cells.items=captures; callback=(RTValue)&closure; }
        else {callback=rt_environment(state,RT_CLOSURE,count,captures);if(object_call && !state->error)rt_object_value(callback)->interned=1;}
        RTRoot root={state->roots,&callback,1}; state->roots=&root;
        if(object_call && method<0)result=rt_send(state,receiver,code->id,code->argc,args,(int)code->immediate,callback);
        else {
            if(object_call)state->receiver=receiver;
            result=rt_invoke_block(state,method,code->argc,args,object_call?(int)code->immediate:0,callback);
        }
        state->roots=root.previous;
    }
    state->roots=capture_root.previous;
    return result;
}

RTValue rt_borrowed_call(RTState *state, const RTInstruction *code, RTValue **bindings, const RTValue *args, RTValue block) {
    return rt_borrowed_dispatch(state,code,bindings,args,block,state->borrow_enabled && state->bodies[code->id]==code->id,RT_SELF,code->id,0);
}

RTValue rt_borrowed_invoke(RTState *state, const RTInstruction *code, RTValue *slots, RTValue block) {
    const RTBorrowSite *site=&state->program->borrow_sites[code->a];
    RTValue *bindings[16], args[16];
    for(int i=0;i<site->capture_count;++i)bindings[i]=&slots[site->captures[i]];
    for(int i=0;i<code->argc;++i)args[i]=slots[code->arguments[i]];
    if(code->op==RT_SEND_BORROW)return rt_borrowed_send(state,code,slots[code->b],bindings,args,block);
    return rt_borrowed_call(state,code,bindings,args,block);
}

static RTValue rt_execute_environment(RTState *state, const RTDefinition *definition, RTValue *parameters, RTValue environment, RTValue block) {
    if (state->activation_enabled && definition->activation && (environment!=RT_NIL || state->activation_enabled>1))
        return definition->activation(state,definition,parameters,environment,block);
    /* activation prologue */
    if (state->depth >= 128) { rt_fail(state, 7, NULL); return RT_NIL; }
    RTValue slots[definition->slots+1];
    for (int i = 0; i < definition->slots; ++i) slots[i] = RT_NIL;
    for (int i = 0; i < definition->parameters; ++i) slots[i] = parameters[i];
    slots[definition->slots]=block;
    RTRoot frame = {state->roots, slots, (size_t)definition->slots+1}; state->roots = &frame;
    if (rt_kind(environment, RT_CLOSURE) || rt_kind(environment, RT_BORROWED_CLOSURE)) {
        RTObject *closure = rt_object_value(environment);
        for (int i = 0; i < definition->capture_count; ++i)
            slots[definition->capture_slots[i]] = closure->as.cells.items[i + 2];
    }
    for (uint64_t cells = definition->cell_mask; cells && !state->error; cells &= cells - 1) {
        int i = __builtin_ctzll(cells);
        slots[i] = rt_environment(state, RT_CELL, 1, &slots[i]);
    }
    state->depth++; state->generic_calls++;
    struct { int pc, pending_depth, local_depth; } handlers[definition->handler_capacity ? definition->handler_capacity : 1];
    struct { int error; const char *name; } pending[definition->pending_capacity ? definition->pending_capacity : 1];
    int local_depth = 0;
    int handler_count = 0, pending_count = 0, entry_cleanup_depth = state->cleanup_depth;
    RTValue result = RT_NIL;
    /* activation steps */
    for (int pc = 0; pc < definition->count;) {
        int opcode = definition->code[pc].op;
        if (state->error && opcode != RT_RESCUE && opcode != RT_PROPAGATE && opcode != RT_ENSURE_ENTER) break;
        if (!state->cleanup_depth && rt_cancelled && !state->error) rt_fail(state, 8, NULL);
        if (++state->operation_steps > UINT64_C(100000000) && !state->error) rt_fail(state, 4, NULL);
        if (state->error && opcode != RT_RESCUE && opcode != RT_PROPAGATE && opcode != RT_ENSURE_ENTER) goto unwind;

        state->instructions++;
        const RTInstruction *code = &definition->code[pc++];
        RTValue args[16];
#ifdef TUMBLER_PROFILE
        state->opcode_counts[code->op]++;
#endif
        switch (code->op) {
        case RT_INT: slots[code->dst] = rt_box(code->immediate); break;
        case RT_LITERAL:
            slots[code->dst] = state->literals[code->id];
            if (code->immediate) {
                RTObject *literal = rt_object_value(slots[code->dst]);
                slots[code->dst] = rt_string_new(state, literal->as.string.bytes, literal->length, 0);
            }
            break;
        case RT_MOVE: slots[code->dst] = slots[code->a]; break;
        case RT_CELL_GET:
        case RT_BIND_GET: slots[code->dst] = *rt_binding(&slots[code->a]); break;
        case RT_CELL_SET:
        case RT_BIND_SET: *rt_binding(&slots[code->a]) = slots[code->b]; break;
        case RT_CLOSURE_NEW: {
            RTValue captures[19]; captures[0] = rt_box(code->id); captures[1]=block;
            for (int i = 0; i < code->argc; ++i) captures[i + 2] = slots[code->arguments[i]];
            if(state->program->classes)captures[code->argc+2]=state->receiver;
            slots[code->dst] = rt_environment(state, RT_CLOSURE, code->argc + 2 + (state->program->classes!=NULL), captures);
            if(!state->error)rt_object_value(slots[code->dst])->interned=(unsigned)code->immediate;
            break;
        }
        case RT_LOCAL_ENTER:
            if (state->depth >= 128) { rt_fail(state, 7, NULL); break; }
            state->depth++; local_depth++; break;
        case RT_LOCAL_EXIT: state->depth--; local_depth--; break;
        case RT_PROTECT:
            if (handler_count == definition->handler_capacity) { rt_fail(state, 7, NULL); break; }
            handlers[handler_count].local_depth = local_depth;
            handlers[handler_count].pc = code->id; handlers[handler_count++].pending_depth = pending_count; break;
        case RT_UNPROTECT: --handler_count; break;
        case RT_RESCUE:
            if ((UINT64_C(1) << state->error) & (uint64_t)code->immediate) { state->error = 0; state->error_name = NULL; }
            else { pc = code->id; continue; }
            break;
        case RT_PROPAGATE: break;
        case RT_RAISE: rt_fail(state, code->id, NULL); break;
        case RT_ENSURE_ENTER:
            if (pending_count == definition->pending_capacity) { rt_fail(state, 7, NULL); break; }
            state->cleanup_depth++;
            pending[pending_count].error = state->error; pending[pending_count++].name = state->error_name;
            state->error = 0; state->error_name = NULL; break;
        case RT_ENSURE_EXIT:
            --pending_count; state->cleanup_depth--; state->error = pending[pending_count].error; state->error_name = pending[pending_count].name; break;
        case RT_BOOL: slots[code->dst] = code->immediate ? RT_TRUE : RT_FALSE; break;
        case RT_LOAD_NIL: slots[code->dst] = RT_NIL; break;
        case RT_LOAD_SELF: slots[code->dst] = RT_SELF; break;
        case RT_RECEIVER: slots[code->dst] = state->receiver; break;
        case RT_CLASS_VALUE: slots[code->dst] = rt_class_value(code->id); break;
        case RT_IVAR_GET: slots[code->dst] = rt_ivar_get(state,code->id); break;
        case RT_IVAR_SET: slots[code->dst] = rt_ivar_set(state,code->id,slots[code->a]); break;
        case RT_OBJECT_OPERATOR:
            if(state->object_primitives_enabled && rt_small(slots[code->a]) && rt_small(slots[code->b])){
                state->object_primitive_calls++;
                slots[code->dst]=rt_operator(state,code->id,slots[code->a],slots[code->b]);
            }else{
                args[0]=slots[code->b];
                slots[code->dst]=rt_send(state,slots[code->a],(int)code->immediate,1,args,1,RT_NIL);
            }
            break;
        case RT_SEND:
            for (int i = 0; i < code->argc; ++i) args[i] = slots[code->arguments[i]];
            slots[code->dst]=rt_send(state,slots[code->a],code->id,code->argc,args,code->immediate&1,(code->immediate&2)?slots[code->b]:RT_NIL);break;
        case RT_LOAD_BLOCK: slots[code->dst] = block; break;
        case RT_BLOCK_PROC: {
            RTValue value=rt_block_proc(state,*rt_binding(&slots[code->a]));
            if(!state->error)*rt_binding(&slots[code->a])=value;
            slots[code->dst]=value;break;
        }
        case RT_BLOCK_GIVEN: slots[code->dst] = block==RT_NIL?RT_FALSE:RT_TRUE; break;
        case RT_YIELD:
            for(int i=0;i<code->argc;++i)args[i]=slots[code->arguments[i]];
            if(block==RT_NIL)rt_fail(state,12,NULL);
            else slots[code->dst]=rt_callback(state,block,code->argc,args);
            break;
        case RT_EACH: {
            RTValue array=slots[code->a], callback=code->immediate?slots[code->b]:RT_NIL;
            if(!rt_kind(array,RT_ARRAY) || state->core_private[RT_ARRAY_EACH]) {rt_fail(state,3,"each");break;}
            if(state->core_modes[RT_ARRAY_EACH]){rt_fail(state,9,NULL);break;}
            if(callback==RT_NIL){rt_fail(state,9,NULL);break;}
            RTObject *o=rt_object_value(array);
            for(size_t i=0;i<o->length && !state->error;++i){
                if(rt_cancelled && !state->cleanup_depth){rt_fail(state,8,NULL);break;}
                if(++state->operation_steps>UINT64_C(100000000)){rt_fail(state,4,NULL);break;}
                RTValue item=o->as.cells.items[i]; rt_callback(state,callback,1,&item);
            }
            slots[code->dst]=array;break;
        }
        case RT_EACH_START:
            if(!rt_kind(slots[code->a],RT_ARRAY) || state->core_private[RT_ARRAY_EACH])rt_fail(state,3,"each");
            else if(state->core_modes[RT_ARRAY_EACH])rt_fail(state,9,NULL);
            else slots[code->dst]=rt_box(0);
            break;
        case RT_EACH_NEXT: {
            RTObject *o=rt_object_value(slots[code->a]);
            size_t index=(size_t)rt_unbox(slots[code->b]);
            if(index>=o->length){pc=code->id;break;}
            slots[code->dst]=o->as.cells.items[index]; slots[code->b]=rt_box((int64_t)index+1);break;
        }
        case RT_OPERATOR: slots[code->dst] = rt_operator(state, code->id, slots[code->a], slots[code->b]); break;
        case RT_BYTESIZE:
            if (state->core_private[RT_STRING_SIZE]) rt_fail(state, 3, "bytesize");
            else if (!rt_kind(slots[code->a], RT_STRING)) rt_fail(state, 3, "bytesize");
            else slots[code->dst] = rt_box((int64_t)rt_object_value(slots[code->a])->length + state->core_modes[RT_STRING_SIZE]);
            break;
        case RT_ARRAY_NEW:
            for (int i=0;i<code->argc;++i) args[i]=slots[code->arguments[i]];
            slots[code->dst]=rt_array_new(state,code->argc,args); break;
        case RT_HASH_NEW: slots[code->dst]=rt_hash_new(state,(size_t)code->immediate); break;
        case RT_BUILTIN:
            for (int i=0;i<code->argc;++i) args[i]=slots[code->arguments[i]];
            slots[code->dst]=code->immediate ? rt_hash_set(state,slots[code->a],args[0],args[1]) : rt_builtin(state,code->id,slots[code->a],code->argc,args); break;
        case RT_CALL_BORROW: slots[code->dst]=rt_borrowed_invoke(state,code,slots,block); break;
        case RT_SEND_BORROW: slots[code->dst]=rt_borrowed_invoke(state,code,slots,block); break;
        case RT_CALL:
        case RT_CALL_BLOCK:
            for (int i = 0; i < code->argc; ++i) args[i] = slots[code->arguments[i]];
            slots[code->dst] = rt_invoke_block(state, code->id, code->argc, args, 0, code->op==RT_CALL_BLOCK?slots[code->a]:RT_NIL); break;
        case RT_CALLBACK_CALL:
            for (int i = 0; i < code->argc; ++i) args[i] = slots[code->arguments[i]];
            slots[code->dst] = rt_callback(state, slots[code->a], code->argc, args); break;
        case RT_JUMP: pc = code->id; break;
        case RT_BRANCH: if (!rt_truth(slots[code->a])) pc = code->id; break;
        case RT_RETURN: result = slots[code->a]; pc = definition->count; break;
        default: rt_fail(state, 4, NULL); break;
        }
    unwind:
        if (state->error) {
            if (!handler_count) break;
            --handler_count;
            state->depth -= local_depth - handlers[handler_count].local_depth;
            local_depth = handlers[handler_count].local_depth;
            pending_count = handlers[handler_count].pending_depth;
            state->cleanup_depth = entry_cleanup_depth + pending_count;
            pc = handlers[handler_count].pc;
        }
    }
    /* activation epilogue */
    state->cleanup_depth = entry_cleanup_depth;
    state->depth -= local_depth + 1; state->roots = frame.previous;
    return result;
}
static RTValue rt_execute(RTState *state, const RTDefinition *definition, RTValue *parameters, RTValue block) {
    return rt_execute_environment(state, definition, parameters, RT_NIL, block);
}

#include "owned_io.inc"
#include "owned_objects.inc"

RTValue rt_invoke(RTState *state, int method, int argc, const RTValue *arguments, int public_call) {
    return rt_invoke_block(state,method,argc,arguments,public_call,RT_NIL);
}
RTValue rt_invoke_block(RTState *state, int method, int argc, const RTValue *arguments, int public_call, RTValue block) {
    if (state->error) return RT_NIL;
    if(block!=RT_NIL && !rt_kind(block,RT_CLOSURE) && !rt_kind(block,RT_BORROWED_CLOSURE) && !rt_kind(block,RT_CALLBACK) && !rt_kind(block,RT_HOST_CALLBACK)){rt_fail(state,1,NULL);return RT_NIL;}
    if (rt_cancelled && !state->cleanup_depth) { rt_fail(state, 8, NULL); return RT_NIL; }
    if (method < 0 || method >= state->program->method_count || state->bodies[method] < 0 || (public_call && state->visibility[method])) {
        const char *name=method>=0 && method<state->program->method_count?state->program->definitions[method].name:"unknown";
        if(state->program->classes && strchr(name,'#'))name=strchr(name,'#')+1;
        rt_fail(state,3,name);
        return RT_NIL;
    }
    const RTDefinition *definitions = state->escape_enabled && state->program->escape_definitions ? state->program->escape_definitions : state->program->definitions;
    const RTDefinition *definition = &definitions[state->bodies[method]];
    if (argc < definition->required || argc > definition->parameters) { rt_fail(state, 2, NULL); return RT_NIL; }
    if(state->program->classes && rt_kind(block,RT_BORROWED_CLOSURE) &&
       !(state->program->borrow_bodies & (UINT64_C(1)<<state->bodies[method]))){
        block=rt_promote_block(state,block);
        if(state->error)return RT_NIL;
    }
    RTValue values[16];
    for (int i = 0; i < definition->parameters; ++i) values[i] = i < argc ? arguments[i] : definition->defaults[i];
    const RTNative *native = &state->program->native[method];
    RTTryValueFunction object_value=state->program->native[state->bodies[method]].object_value;
    if(state->program->classes && state->object_leaves_enabled && state->activation_enabled>1 && object_value){
        RTValue result=RT_NIL;
        int status=object_value(state,values,&result);
        if(status){if(status>0)state->object_leaf_calls++;return status>0?result:RT_NIL;}
        state->object_leaf_fallbacks++;
    }
    int enabled = (native->result_kind != 4 || state->graph_enabled) &&
                  ((native->result_kind != 5 && native->result_kind != 7) || state->consumer_enabled) &&
                  ((native->result_kind != 6 && native->result_kind != 8) || state->fusion_enabled);
    if (state->receiver == RT_SELF && state->native_enabled && enabled && (native->scalar || native->value || native->try_value) && rt_proof(state, method, native)) {
        if (native->try_value) {
            RTValue result = RT_NIL;
            int status = native->try_value(state, values, &result);
            if (rt_cancelled && !state->cleanup_depth) { rt_fail(state, 8, NULL); return RT_NIL; }
            if (state->error || status < 0) return RT_NIL;
            if (status) { state->native_calls++; return result; }
            state->bailouts++;
            return rt_execute(state, definition, values, block);
        }
        int valid = 1;
        for (int i = 0; i < definition->parameters; ++i)
            if (native->scalar ? !rt_small(values[i]) : native->result_kind != 3 && !rt_kind(values[i], RT_STRING)) valid = 0;
        if (valid && native->scalar) {
            int64_t unboxed[16], result, budget = 2048;
            for (int i = 0; i < definition->parameters; ++i) unboxed[i] = rt_unbox(values[i]);
            if (native->scalar(unboxed, &result, &budget)) {
                if (rt_cancelled && !state->cleanup_depth) { rt_fail(state, 8, NULL); return RT_NIL; }
                state->native_calls++;
                return native->result_kind == 1 ? RT_NIL : native->result_kind == 2 ? (result ? RT_TRUE : RT_FALSE) : rt_box(result);
            }
            state->bailouts++;
        } else if (valid && native->value) {
            state->native_calls++;
            if (native->result_kind == 4) state->graph_calls++;
            RTValue result = native->value(state, values);
            if (rt_cancelled && !state->cleanup_depth) { rt_fail(state, 8, NULL); return RT_NIL; }
            return result;
        }
    }
    /* Generic and native execution use the same heap and value ABI. The generic
     * frame is also the continuation after callbacks; completed effects are
     * never replayed when a later native callee loses its dependency proof. */
    return rt_execute(state, definition, values, block);
}

RTState *rt_create(const RTProgram *program, int native_enabled, int cache_enabled) {
    RTState *state = calloc(1, sizeof(*state));
    if (!state) return NULL;
    state->program = program; state->receiver=state->entry_receiver=RT_SELF; state->native_enabled = native_enabled; state->cache_enabled = cache_enabled;
    state->consumer_enabled = state->fusion_enabled = 1; state->escape_enabled = state->borrow_enabled = native_enabled; state->activation_enabled=native_enabled?2:0;
    const char *string_layout=getenv("TUMBLER_INLINE_STRINGS");state->inline_strings=string_layout && !strcmp(string_layout,"1");
    state->inline_cells = 0; state->graph_enabled = 1; state->revision = 1; state->threshold = 65536; state->last = RT_NIL;
    for (int i = 0; i < 16; ++i) state->external[i] = RT_NIL;
    for (int i = 0; i < 32; ++i) state->retained[i] = RT_NIL;
    state->bodies = calloc(program->method_count, sizeof(*state->bodies));
    state->visibility = calloc(program->method_count, sizeof(*state->visibility));
    state->proofs = calloc(program->method_count, sizeof(*state->proofs));
    state->literals = calloc(program->literal_count ? program->literal_count : 1, sizeof(*state->literals));
    if (!state->bodies || !state->visibility || !state->proofs || !state->literals) { rt_destroy(state); return NULL; }
    for (int i = 0; i < program->method_count; ++i) state->bodies[i] = i;
    for (int i = 0; i < program->literal_count; ++i) {
        state->literals[i] = rt_string_new(state, program->literals[i].bytes, program->literals[i].length, 1);
        if (!state->error) rt_object_value(state->literals[i])->interned = 1;
    }
    if(program->classes && !state->error){
        const RTClasses *classes=program->classes;
        if(cache_enabled){
            state->lookups=calloc((size_t)classes->count*classes->selector_count,sizeof(*state->lookups));
            if(!state->lookups){rt_destroy(state);return NULL;}
        }
        for(int i=0;i<classes->private_count;++i)state->visibility[classes->private_methods[i]]=1;
        int constructor=-1;
        for(int i=0;i<classes->selector_count;++i)if(!strcmp(classes->selectors[i],"new")){constructor=i;break;}
        state->receiver=state->entry_receiver=rt_send(state,rt_class_value(classes->entry),constructor,0,NULL,1,RT_NIL);
    }
    return state;
}

void rt_destroy(RTState *state) {
    if (!state) return;
    RTObject *object = state->objects;
    while (object) { RTObject *next = object->next; rt_free_object(object); object = next; }
    free(state->lookups); free(state->bodies); free(state->visibility); free(state->proofs); free(state->literals); free(state);
}

static void rt_print_integer(RTValue value) {
    if (rt_small(value)) { printf("%lld", (long long)rt_unbox(value)); return; }
    RTObject *object = rt_object_value(value);
    size_t length = object->length, used = 0, capacity = length * 10 + 2;
    uint32_t *digits = malloc(length * sizeof(*digits)); char *text = malloc(capacity);
    if (!digits || !text) { free(digits); free(text); printf("0"); return; }
    memcpy(digits, object->as.bigint.limbs, length * sizeof(*digits));
    while (length) {
        uint64_t remainder = 0;
        for (size_t i = length; i > 0; --i) {
            uint64_t next = (remainder << 32) | digits[i-1]; digits[i-1] = (uint32_t)(next / 10); remainder = next % 10;
        }
        text[used++] = (char)('0' + remainder);
        while (length && !digits[length-1]) --length;
    }
    if (object->as.bigint.sign < 0) putchar('-');
    while (used) putchar(text[--used]);
    free(text); free(digits);
}

#include "owned_graph_print.inc"

void rt_print_result(RTState *state, RTValue value) {
    static const char *errors[] = {NULL, "TypeError", "ArgumentError", "NoMethodError", "RuntimeError", "FrozenError", "NoMemoryError", "SystemStackError", "Interrupt", "TumblerUnsupportedOperand", "RangeError", "IndexError", "LocalJumpError", "IOError"};
    if (state->error) {
        printf("{\"error\":\"%s\",\"name\":", errors[state->error]);
        if (state->error_name) printf("\"%s\"", state->error_name); else printf("null");
        printf(",\"callbacks\":%llu}\n", (unsigned long long)state->callbacks); return;
    }
    const char *kind = rt_small(value) || rt_kind(value, RT_BIGINT) ? "integer" : rt_kind(value, RT_STRING) ? "string" :
                       rt_kind(value, RT_ARRAY) ? "array" : rt_kind(value, RT_HASH) ? "hash" : value == RT_NIL ? "nil" : value == RT_TRUE || value == RT_FALSE ? "boolean" : "object";
    printf("{\"kind\":\"%s\",\"value\":", kind);
    if (rt_kind(value, RT_ARRAY) || rt_kind(value, RT_HASH)) rt_print_graph(state, value);
    else if (!strcmp(kind, "integer")) { putchar('"'); rt_print_integer(value); putchar('"'); }
    else if (!strcmp(kind, "string")) {
        RTObject *object = rt_object_value(value); putchar('"');
        for (size_t i = 0; i < object->length; ++i) printf("%02x", object->as.string.bytes[i]); putchar('"');
    } else if (value == RT_NIL) printf("null");
    else if (value == RT_TRUE || value == RT_FALSE) printf(value == RT_TRUE ? "true" : "false");
    else if(rt_kind(value,RT_INSTANCE))printf("\"%s\"",state->program->classes->names[rt_object_value(value)->interned]);
    else if(rt_is_class(value))printf("\"Class\"");
    else printf("\"%s\"", (rt_kind(value, RT_CALLBACK) || rt_kind(value, RT_CLOSURE)) ? "Proc" : state->program->owner);
    int same = 0;
    if (rt_pointer(value)) for (int i = 0; i < 16; ++i) if (value == state->external[i]) same = 1;
    printf(",\"same_input\":%s,\"frozen\":%s,\"callbacks\":%llu}\n", same ? "true" : "false",
           (rt_kind(value, RT_STRING) || rt_kind(value, RT_ARRAY) || rt_kind(value, RT_HASH) || rt_kind(value,RT_INSTANCE) || (rt_kind(value, RT_CALLBACK) || rt_kind(value, RT_CLOSURE))) && rt_object_value(value)->frozen ? "true" : "false", (unsigned long long)state->callbacks);
}

void rt_print_stats(RTState *state) {
    size_t root_frames = 0;
    for (RTRoot *root = state->roots; root; root = root->previous) ++root_frames;
    printf("{\"native_calls\":%llu,\"generic_calls\":%llu,\"guard_scans\":%llu,\"cache_hits\":%llu,\"bailouts\":%llu,"
           "\"allocations\":%llu,\"collections\":%llu,\"heap_bytes\":%zu,\"peak_heap_bytes\":%zu,\"live_objects\":%zu,"
           "\"peak_objects\":%zu,\"revision\":%llu,\"instructions\":%llu,\"native_activations\":%llu,\"callbacks\":%llu,\"root_frames\":%zu,\"frame_depth\":%d,\"graph_calls\":%llu,\"marked_objects\":%llu,\"traced_edges\":%llu,\"buffer_growths\":%llu,\"container_allocations\":%llu,\"cell_allocations\":%llu,\"consumer_calls\":%llu,\"fusion_calls\":%llu,\"writer_calls\":%llu,\"writer_fusion_calls\":%llu,\"string_growths\":%llu,\"bytes_written\":%llu",
           (unsigned long long)state->native_calls, (unsigned long long)state->generic_calls, (unsigned long long)state->guard_scans,
           (unsigned long long)state->cache_hits, (unsigned long long)state->bailouts, (unsigned long long)state->allocations,
           (unsigned long long)state->collections, state->heap_bytes, state->peak_heap_bytes, state->live_objects, state->peak_objects,
           (unsigned long long)state->revision, (unsigned long long)state->instructions, (unsigned long long)state->native_activations, (unsigned long long)state->callbacks, root_frames, state->depth, (unsigned long long)state->graph_calls, (unsigned long long)state->marked_objects, (unsigned long long)state->traced_edges, (unsigned long long)state->buffer_growths, (unsigned long long)state->container_allocations, (unsigned long long)state->cell_allocations, (unsigned long long)state->consumer_calls, (unsigned long long)state->fusion_calls, (unsigned long long)state->writer_calls, (unsigned long long)state->writer_fusion_calls, (unsigned long long)state->string_growths, (unsigned long long)state->bytes_written);
    printf(",\"inline_strings\":%d,\"string_buffer_allocations\":%llu,\"string_inline_allocations\":%llu,\"string_spills\":%llu,\"string_reembeds\":%llu",state->inline_strings,(unsigned long long)state->string_buffer_allocations,(unsigned long long)state->string_inline_allocations,(unsigned long long)state->string_spills,(unsigned long long)state->string_reembeds);
    printf(",\"lookup_scans\":%llu,\"lookup_hits\":%llu",(unsigned long long)state->lookup_scans,(unsigned long long)state->lookup_hits);
    printf(",\"object_leaf_calls\":%llu,\"object_leaf_fallbacks\":%llu,\"object_primitive_calls\":%llu",(unsigned long long)state->object_leaf_calls,(unsigned long long)state->object_leaf_fallbacks,(unsigned long long)state->object_primitive_calls);
    printf(",\"object_borrow_calls\":%llu,\"object_borrow_fallbacks\":%llu,\"object_borrow_promotions\":%llu",(unsigned long long)state->object_borrow_calls,(unsigned long long)state->object_borrow_fallbacks,(unsigned long long)state->object_borrow_promotions);
#ifdef TUMBLER_PROFILE
    printf(",\"opcode_counts\":[");
    for(int i=0;i<RT_OP_COUNT;++i)printf("%s%llu",i?",":"",(unsigned long long)state->opcode_counts[i]);
    putchar(']');
#endif
    puts("}");
}

static RTValue rt_token(RTState *state, const char *text) {
    if (!strcmp(text, "nil")) return RT_NIL;
    if (!strcmp(text, "true")) return RT_TRUE;
    if (!strcmp(text, "false")) return RT_FALSE;
    if (!strncmp(text, "n:", 2)) return rt_integer_parse(state, text + 2);
    if (!strncmp(text, "v:", 2)) {
        int slot = atoi(text + 2);
        if (slot < 0 || slot >= 32) { rt_fail(state, 2, NULL); return RT_NIL; }
        return state->retained[slot];
    }
    if (!strncmp(text, "c:", 2)) {
        char *end = NULL; long mode = strtol(text+2, &end, 10);
        if (end == text+2 || *end || mode < 0 || mode > 9 || (mode > 6 && rt_find_method(state,mode==7?"retaining_each":"keeper")<0)) { rt_fail(state, 2, NULL); return RT_NIL; }
        RTObject *object = rt_allocate(state, RT_CALLBACK, 0);
        if (!object) return RT_NIL; object->as.callback = (int)mode; return (RTValue)object;
    }
    if (!strncmp(text, "s:", 2) || !strncmp(text, "f:", 2)) {
        size_t length = strlen(text + 2);
        if (length % 2) { rt_fail(state, 2, NULL); return RT_NIL; }
        unsigned char *bytes = malloc(length/2 + 1);
        if (!bytes) { rt_fail(state, 6, NULL); return RT_NIL; }
        for (size_t i = 0; i < length/2; ++i) {
            unsigned next;
            if (!isxdigit((unsigned char)text[2+i*2]) || !isxdigit((unsigned char)text[3+i*2]) ||
                sscanf(text + 2 + i*2, "%2x", &next) != 1) { free(bytes); rt_fail(state, 2, NULL); return RT_NIL; }
            bytes[i] = (unsigned char)next;
        }
        RTValue value = rt_string_new(state, bytes, length/2, text[0] == 'f'); free(bytes); return value;
    }
    rt_fail(state, 2, NULL); return RT_NIL;
}

static int rt_core_name(const char *text) {
    const char *names[] = {"+", "-", "*", "<", "<=", ">", ">=", "==", "string+", "bytesize", "array<<", "array[]", "array[]=", "array-size", "hash[]", "hash[]=", "hash-size", "hash-keys", "array-clear", "hash-clear", "equal?", "freeze", "frozen?", "integer-to_s", "string-to_s", "array==", "hash==", "array-length", "hash-length", "string<<", "string-clear", "array-each"};
    for (int i = 0; i < RT_CORE_COUNT; ++i) if (!strcmp(text, names[i])) return i;
    return -1;
}

static double rt_time(clockid_t clock) {
    struct timespec value; clock_gettime(clock, &value); return value.tv_sec + value.tv_nsec * 1e-9;
}
static void rt_memory(size_t *rss, size_t *peak) {
    *rss = *peak = 0;
    FILE *file = fopen("/proc/self/status", "r"); if (!file) return;
    char line[256];
    while (fgets(line, sizeof(line), file)) {
        if (!strncmp(line, "VmRSS:", 6)) sscanf(line+6, "%zu", rss);
        if (!strncmp(line, "VmHWM:", 6)) sscanf(line+6, "%zu", peak);
    }
    fclose(file);
}
static uint64_t rt_checksum_inner(RTState *state, RTValue value, unsigned depth) {
    if (depth > 32) { rt_fail(state, 9, NULL); return 0; }
    if (rt_small(value)) return (uint64_t)rt_unbox(value);
    if (rt_kind(value, RT_STRING)) {
        RTObject *object = rt_object_value(value);
        return object->length + (object->length ? object->as.string.bytes[0] + object->as.string.bytes[object->length-1] : 0);
    }
    /* Benchmark fixtures use acyclic response graphs. Cycles belong to the
     * graph oracle; never feed arbitrary cyclic values into this checksum. */
    if (rt_kind(value, RT_ARRAY) || rt_kind(value, RT_HASH)) {
        RTObject *o=rt_object_value(value); uint64_t sum=0;
        size_t count=o->kind==RT_ARRAY?o->length:o->length*2;
        for(size_t i=0;i<count;++i)sum+=rt_checksum_inner(state,o->as.cells.items[i],depth+1);
        return sum;
    }
    return value;
}

static uint64_t rt_checksum(RTState *state, RTValue value) { return rt_checksum_inner(state,value,0); }

static void rt_signal(int signal_number) { (void)signal_number; rt_cancelled = 1; }

/* Full output verification is outside timing. Timed checksums retain the
 * existing length/end-byte driver cost, shared by all owned controls. */
static uint64_t rt_output_hash(RTValue value) {
    uint64_t hash=UINT64_C(14695981039346656037);
    if(rt_kind(value,RT_STRING)){
        RTObject *o=rt_object_value(value);
        for(size_t i=0;i<o->length;++i)hash=(hash^o->as.string.bytes[i])*UINT64_C(1099511628211);
    }
    return hash;
}
int rt_cli(const RTProgram *program, int argc, char **argv) {
    int native = argc > 1 && strcmp(argv[1], "generic") && strcmp(argv[1], "generic-uncached"), cache = argc < 2 || (strcmp(argv[1], "uncached") && strcmp(argv[1], "generic-uncached"));
    RTState *state = rt_create(program, native, cache);
    if (!state || state->error) { rt_destroy(state); return 1; }
    state->escape_enabled = native && (argc < 2 || strcmp(argv[1], "heap-closures"));
    state->borrow_enabled = state->escape_enabled && (argc < 2 || strcmp(argv[1], "heap-calls"));
    state->activation_enabled = !native ? 0 : argc>1 && !strcmp(argv[1],"native-blocks") ? 1 : argc>1 && (!strcmp(argv[1],"block-vm") || !strcmp(argv[1],"heap-calls") || !strcmp(argv[1],"heap-closures") || !strcmp(argv[1],"object-borrow-vm")) ? 0 : 2;
    state->object_leaves_enabled=argc>1 && (!strcmp(argv[1],"object-leaves") || !strcmp(argv[1],"object-fast") || !strcmp(argv[1],"object-borrow-fast"));
    state->object_primitives_enabled=argc>1 && (!strcmp(argv[1],"object-primitives") || !strcmp(argv[1],"object-fast") || !strcmp(argv[1],"object-borrow-fast"));
    state->object_borrow_enabled=argc>1 && (!strcmp(argv[1],"object-borrow") || !strcmp(argv[1],"object-borrow-fast") || !strcmp(argv[1],"object-borrow-vm"));
    state->inline_cells = argc>1 && !strcmp(argv[1],"inline") ? 1 : argc>1 && !strcmp(argv[1],"inline-small") ? 2 : 0;
    state->graph_enabled = argc < 2 || strcmp(argv[1], "leaf");
    state->consumer_enabled = argc < 2 || strcmp(argv[1], "consume-vm");
    state->fusion_enabled = state->consumer_enabled && (argc < 2 || strcmp(argv[1], "materialized"));
    signal(SIGINT, rt_signal);
    if (argc > 2 && (!strcmp(argv[2], "benchmark") || !strcmp(argv[2], "output-benchmark"))) {
        int output_benchmark=!strcmp(argv[2],"output-benchmark");
        if (argc < 6 || argc > 21) { rt_destroy(state); return 1; }
        int method = rt_find_method(state, argv[3]);
        unsigned long iterations = strtoul(argv[4], NULL, 10);
        int count = argc - 5;
        for (int i = 0; i < count; ++i) state->external[i] = rt_token(state, argv[i+5]);
        for (int i = 0; i < 2000 && !state->error; ++i) {
            state->operation_steps = 0; state->last = rt_invoke(state, method, count, state->external, 1);
        }
        if (state->error) { rt_print_result(state, state->last); rt_destroy(state); return 1; }
        if(output_benchmark && count==3 && rt_kind(state->external[1],RT_STRING)){
            rt_builtin(state,RT_B_CLEAR,state->external[1],0,NULL);
            if(state->error){rt_destroy(state);return 1;}
        }
        rt_collect(state);
        uint64_t allocations = state->allocations, collections = state->collections, scans = state->guard_scans, hits = state->cache_hits;
        uint64_t native_before = state->native_calls, generic_before = state->generic_calls;
        uint64_t object_leaf_before=state->object_leaf_calls,object_fallback_before=state->object_leaf_fallbacks,object_primitive_before=state->object_primitive_calls;
        uint64_t object_borrow_before=state->object_borrow_calls,object_heap_before=state->object_borrow_fallbacks;
        uint64_t object_promotions_before=state->object_borrow_promotions;
        uint64_t lookup_scans_before=state->lookup_scans,lookup_hits_before=state->lookup_hits;
        uint64_t consumer_before=state->consumer_calls, fusion_before=state->fusion_calls;
        uint64_t writer_before=state->writer_calls,writer_fusion_before=state->writer_fusion_calls;
        uint64_t growth_before=state->string_growths,bytes_before=state->bytes_written;
        uint64_t graph_before=state->graph_calls, cell_before=state->cell_allocations, container_before=state->container_allocations;
        size_t rss_before, unused; rt_memory(&rss_before, &unused);
        double cpu = rt_time(CLOCK_PROCESS_CPUTIME_ID), wall = rt_time(CLOCK_MONOTONIC);
        uint64_t checksum = 0;
        for (unsigned long i = 0; i < iterations && !state->error; ++i) {
            state->operation_steps = 0; state->last = rt_invoke(state, method, count, state->external, 1); checksum += rt_checksum(state,state->last);
        }
        wall = rt_time(CLOCK_MONOTONIC) - wall; cpu = rt_time(CLOCK_PROCESS_CPUTIME_ID) - cpu;
        if (state->error) { rt_print_result(state, state->last); rt_destroy(state); return 1; }
        size_t rss, peak; rt_memory(&rss, &peak);
        printf("{\"mode\":\"%s\",\"method\":\"%s\",\"iterations\":%lu,\"warmup\":2000,\"cpu_seconds\":%.9f,\"wall_seconds\":%.9f,"
               "\"checksum\":\"%llu\",\"allocated_objects\":%llu,\"collections\":%llu,\"guard_scans\":%llu,\"cache_hits\":%llu,"
               "\"native_calls\":%llu,\"generic_calls\":%llu,\"graph_calls\":%llu,\"cell_allocations\":%llu,\"container_allocations\":%llu,\"consumer_calls\":%llu,\"fusion_calls\":%llu,\"rss_before_kib\":%zu,\"rss_kib\":%zu,\"peak_rss_kib\":%zu,\"peak_heap_bytes\":%zu,",
               argv[1], program->definitions[method].name, iterations, cpu, wall, (unsigned long long)checksum,
               (unsigned long long)(state->allocations-allocations), (unsigned long long)(state->collections-collections),
               (unsigned long long)(state->guard_scans-scans), (unsigned long long)(state->cache_hits-hits),
               (unsigned long long)(state->native_calls-native_before), (unsigned long long)(state->generic_calls-generic_before),
               (unsigned long long)(state->graph_calls-graph_before), (unsigned long long)(state->cell_allocations-cell_before), (unsigned long long)(state->container_allocations-container_before),
               (unsigned long long)(state->consumer_calls-consumer_before), (unsigned long long)(state->fusion_calls-fusion_before),
               rss_before, rss, peak, state->peak_heap_bytes);
        if(output_benchmark)printf("\"writer_calls\":%llu,\"writer_fusion_calls\":%llu,\"string_growths\":%llu,\"bytes_written\":%llu,\"output_hash\":\"%llu\",\"output_bytes\":%zu,\"output_capacity\":%zu,",
            (unsigned long long)(state->writer_calls-writer_before),(unsigned long long)(state->writer_fusion_calls-writer_fusion_before),
            (unsigned long long)(state->string_growths-growth_before),(unsigned long long)(state->bytes_written-bytes_before),
            (unsigned long long)rt_output_hash(state->last),rt_kind(state->last,RT_STRING)?rt_object_value(state->last)->length:0,
            rt_kind(state->last,RT_STRING)?rt_object_value(state->last)->as.string.capacity:0);
        printf("\"lookup_scans\":%llu,\"lookup_hits\":%llu,\"lookup_cache_bytes\":%zu,",(unsigned long long)(state->lookup_scans-lookup_scans_before),(unsigned long long)(state->lookup_hits-lookup_hits_before),state->lookups?(size_t)state->program->classes->count*state->program->classes->selector_count*sizeof(RTLookup):0);
        printf("\"object_leaf_calls\":%llu,\"object_leaf_fallbacks\":%llu,\"object_primitive_calls\":%llu,",(unsigned long long)(state->object_leaf_calls-object_leaf_before),(unsigned long long)(state->object_leaf_fallbacks-object_fallback_before),(unsigned long long)(state->object_primitive_calls-object_primitive_before));
        printf("\"object_borrow_calls\":%llu,\"object_borrow_fallbacks\":%llu,",(unsigned long long)(state->object_borrow_calls-object_borrow_before),(unsigned long long)(state->object_borrow_fallbacks-object_heap_before));
        printf("\"object_borrow_promotions\":%llu,",(unsigned long long)(state->object_borrow_promotions-object_promotions_before));
        rt_collect(state); printf("\"retained_heap_bytes\":%zu}\n", state->heap_bytes);
    } else {
        char *line = NULL; size_t capacity = 0;
        while (getline(&line, &capacity, stdin) >= 0) {
            char *tokens[21], *save = NULL; int count = 0;
            for (char *token = strtok_r(line, " \t\r\n", &save); token && count < 21; token = strtok_r(NULL, " \t\r\n", &save)) tokens[count++] = token;
            if (!count) continue;
            state->error = 0; state->error_name = NULL; state->operation_steps = 0;
            int signal_call = !strcmp(tokens[0], "signal-call");
            if (((!strcmp(tokens[0], "call") || signal_call) && count >= 2) || ((!strcmp(tokens[0], "save") || !strcmp(tokens[0], "hold")) && count >= 3)) {
                int retained = !strcmp(tokens[0], "save") || !strcmp(tokens[0], "hold"), offset = retained ? 3 : 2;
                for (int i = 0; i < 16; ++i) state->external[i] = RT_NIL;
                if (count-offset > 16) rt_fail(state, 2, NULL);
                for (int i = offset; i < count && !state->error; ++i) state->external[i-offset] = rt_token(state, tokens[i]);
                if(signal_call){puts("{\"signal_ready\":true}");fflush(stdout);}
                state->last = rt_invoke(state, rt_find_method(state, tokens[offset-1]), count-offset, state->external, 1);
                if (retained && !state->error) {
                    int index = atoi(tokens[1]);
                    if (index < 0 || index >= 32) rt_fail(state, 2, NULL); else state->retained[index] = state->last;
                }
                if (!strcmp(tokens[0], "hold") && !state->error) printf("{\"held\":%d}\n", atoi(tokens[1])); else rt_print_result(state, state->last);
            } else if (!strcmp(tokens[0], "define") && count == 3) {
                rt_define(state, rt_find_method(state, tokens[1]), rt_find_method(state, tokens[2])); if(program->classes && state->error)rt_print_result(state,RT_NIL);else printf("{}\n");
            } else if (!strcmp(tokens[0], "remove") && count == 2) {
                rt_define(state, rt_find_method(state, tokens[1]), -1); printf("{}\n");
            } else if (!strcmp(tokens[0], "visibility") && count == 3) {
                rt_visibility(state, rt_find_method(state, tokens[1]), !strcmp(tokens[2], "private")); printf("{}\n");
            } else if (!strcmp(tokens[0], "core") && count >= 3) {
                rt_core_change(state, rt_core_name(tokens[1]), !strcmp(tokens[2], "changed"), count == 4 && !strcmp(tokens[3], "private")); printf("{}\n");
            } else if (!strcmp(tokens[0], "collect")) { rt_collect(state); printf("{}\n"); }
            else if (!strcmp(tokens[0], "stress") && count == 2) { state->gc_stress = atoi(tokens[1]); printf("{}\n"); }
            else if (!strcmp(tokens[0], "drop") && count == 2) { int i=atoi(tokens[1]); if(i>=0&&i<32)state->retained[i]=RT_NIL; printf("{}\n"); }
            else if (!strcmp(tokens[0], "forget")) {state->last=RT_NIL;for(int i=0;i<16;++i)state->external[i]=RT_NIL;printf("{}\n");}
            else if (!strcmp(tokens[0], "stats")) rt_print_stats(state);
            else { rt_fail(state, 2, NULL); rt_print_result(state, RT_NIL); }
            fflush(stdout);
        }
        free(line);
    }
    rt_destroy(state); return 0;
}
