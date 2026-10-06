/* Shared container primitives. Capacity is entries, including spare cells;
 * Hash lookup is deliberately linear and accepts primitive keys only. */
static int rt_numeric(RTValue v) { return rt_small(v) || rt_kind(v, RT_BIGINT); }
static int rt_key_supported(RTValue v) {
    return rt_numeric(v) || rt_kind(v, RT_STRING) || v == RT_NIL || v == RT_TRUE || v == RT_FALSE;
}
static int rt_key_equal(RTState *s, RTValue a, RTValue b) {
    if (a == b) return 1;
    if (rt_numeric(a) && rt_numeric(b)) return rt_arithmetic(s, RT_EQ, a, b) == RT_TRUE;
    if (rt_kind(a, RT_STRING) && rt_kind(b, RT_STRING)) {
        RTObject *x = rt_object_value(a), *y = rt_object_value(b);
        return x->length == y->length && !memcmp(x->as.string.bytes, y->as.string.bytes, x->length);
    }
    return 0;
}
static size_t rt_hash_index(RTState *s, RTObject *h, RTValue key) {
    for (size_t i = 0; i < h->length; ++i)
        if (rt_key_equal(s, h->as.cells.items[2*i], key)) return i;
    return h->length;
}
static int rt_cells_grow(RTState *s, RTObject *o, size_t need) {
    if (need <= o->as.cells.capacity) return 1;
    size_t width = o->kind == RT_HASH ? 2 : 1, cap = o->as.cells.capacity;
    if (need > SIZE_MAX / (width * sizeof(RTValue))) { rt_fail(s, 6, NULL); return 0; }
    cap = cap > SIZE_MAX/2 ? need : cap * 2;
    if (cap < need) cap = need;
    if (cap < 4) cap = 4;
    if (cap > SIZE_MAX / (width * sizeof(RTValue))) cap = need;
    int inline_buffer = o->as.cells.items == (RTValue *)(o+1);
    /* Once growth spills, the original inline cells remain part of the
     * nonmoving object. Account for that storage as well as the new buffer. */
    size_t extra = (inline_buffer ? cap : cap-o->as.cells.capacity)*width*sizeof(RTValue);
    /* Caller publishes the owner and all insertion operands before growth. */
    if (s->gc_stress || extra > s->threshold || s->heap_bytes > s->threshold-extra) rt_collect(s);
    RTValue *next = inline_buffer ? malloc(cap*width*sizeof(RTValue)) : realloc(o->as.cells.items, cap*width*sizeof(RTValue));
    if (next && inline_buffer) memcpy(next,o->as.cells.items,o->length*width*sizeof(RTValue));
    if (!next) { rt_fail(s, 6, NULL); return 0; }
    o->as.cells.items = next; o->as.cells.capacity = cap;
    o->size += extra; s->heap_bytes += extra; s->buffer_growths++; s->cell_allocations++;
    if (s->heap_bytes > s->peak_heap_bytes) s->peak_heap_bytes = s->heap_bytes;
    return 1;
}
RTValue rt_array_new(RTState *s, int count, const RTValue *values) {
    if (count < 0 || (size_t)count > SIZE_MAX/sizeof(RTValue)) { rt_fail(s, 6, NULL); return RT_NIL; }
    RTRoot root = {s->roots, (RTValue *)values, (size_t)count}; s->roots = &root;
    RTObject *o = rt_allocate(s, RT_ARRAY, (size_t)count*sizeof(RTValue));
    s->roots = root.previous;
    if (!o) return RT_NIL;
    if (count) {
        int packed=rt_inline_container(s,RT_ARRAY,(size_t)count*sizeof(RTValue));
        o->as.cells.items = packed ? (RTValue *)(o+1) : malloc((size_t)count*sizeof(RTValue));
        if (!o->as.cells.items) { rt_fail(s, 6, NULL); return RT_NIL; }
        if (!packed) s->cell_allocations++;
        memcpy(o->as.cells.items, values, (size_t)count*sizeof(RTValue));
    }
    o->length = o->as.cells.capacity = (size_t)count;
    return (RTValue)o;
}
RTValue rt_hash_new(RTState *s, size_t capacity) {
    if (capacity > SIZE_MAX/(2*sizeof(RTValue))) { rt_fail(s, 6, NULL); return RT_NIL; }
    RTObject *o = rt_allocate(s, RT_HASH, capacity*2*sizeof(RTValue));
    if (!o) return RT_NIL;
    if (capacity) {
        int packed=rt_inline_container(s,RT_HASH,capacity*2*sizeof(RTValue));
        o->as.cells.items = packed ? (RTValue *)(o+1) : malloc(capacity*2*sizeof(RTValue));
        if (!o->as.cells.items) { rt_fail(s, 6, NULL); return RT_NIL; }
        if (!packed) s->cell_allocations++;
    }
    o->as.cells.capacity = capacity;
    return (RTValue)o;
}
RTValue rt_hash_set(RTState *s, RTValue hash, RTValue key, RTValue value) {
    if (!rt_kind(hash, RT_HASH)) { rt_fail(s, 1, NULL); return RT_NIL; }
    RTObject *h = rt_object_value(hash);
    if (h->frozen) { rt_fail(s, 5, NULL); return RT_NIL; }
    if (!rt_key_supported(key)) { rt_fail(s, 9, NULL); return RT_NIL; }
    size_t i = rt_hash_index(s, h, key);
    RTValue roots[] = {hash, key, value, key}; RTRoot root = {s->roots, roots, 4}; s->roots = &root;
    if (i == h->length) {
        if (rt_kind(key, RT_STRING) && !rt_object_value(key)->frozen) {
            RTObject *k = rt_object_value(key);
            /* CRuby canonicalizes copied String keys as fstrings. Reuse only
             * canonical strings, not arbitrary caller-frozen Strings. The
             * heap scan is a weak pool: it adds no permanent GC roots. */
            roots[3] = RT_NIL;
            for (RTObject *candidate=s->objects;candidate;candidate=candidate->next)
                if(candidate->kind==RT_STRING && candidate->interned && candidate->length==k->length && !memcmp(candidate->as.string.bytes,k->as.string.bytes,k->length)) { roots[3]=(RTValue)candidate;break; }
            if(roots[3]==RT_NIL) {
                roots[3]=rt_string_new(s,k->as.string.bytes,k->length,1);
                if(!s->error)rt_object_value(roots[3])->interned=1;
            }
        }
        if (!s->error && rt_cells_grow(s, h, i+1)) {
            h->as.cells.items[2*i] = roots[3]; h->as.cells.items[2*i+1] = value; h->length++;
        }
    } else h->as.cells.items[2*i+1] = value;
    s->roots = root.previous;
    return s->error ? RT_NIL : value;
}
/* Conversion scratch is untracked host memory; only the resulting String
 * enters the managed heap. Root the Integer across that allocation. */
RTValue rt_integer_to_s(RTState *s, RTValue value) {
    if (!rt_numeric(value)) { rt_fail(s, 1, NULL); return RT_NIL; }
    char small[32], *text = small; size_t used;
    if (rt_small(value)) used = (size_t)snprintf(small, sizeof(small), "%lld", (long long)rt_unbox(value));
    else {
        RTObject *o = rt_object_value(value); size_t n = o->length;
        if (n > (SIZE_MAX-2)/10) { rt_fail(s, 6, NULL); return RT_NIL; }
        text = malloc(n*10+2); uint32_t *digits = malloc(n*sizeof(*digits));
        if (!text || !digits) { free(text); free(digits); rt_fail(s, 6, NULL); return RT_NIL; }
        memcpy(digits, o->as.bigint.limbs, n*sizeof(*digits)); used = 0;
        while (n) {
            uint64_t remainder = 0;
            for (size_t i=n; i; --i) { uint64_t next=(remainder<<32)|digits[i-1]; digits[i-1]=(uint32_t)(next/10); remainder=next%10; }
            text[used++] = (char)('0'+remainder);
            while (n && !digits[n-1]) --n;
        }
        if (o->as.bigint.sign < 0) text[used++] = '-';
        for (size_t i=0; i<used/2; ++i) { char t=text[i]; text[i]=text[used-1-i]; text[used-1-i]=t; }
        free(digits);
    }
    RTRoot root={s->roots,&value,1}; s->roots=&root;
    RTValue result=rt_string_new(s,(const unsigned char *)text,used,0);
    s->roots=root.previous; if (text != small) free(text); return result;
}
static int rt_index(RTState *s,RTValue value,int64_t *index) {
    if(rt_small(value)){*index=rt_unbox(value);return 1;}
    if(!rt_kind(value,RT_BIGINT)){rt_fail(s,1,NULL);return 0;}
    RTObject *o=rt_object_value(value);
    if(o->length>2){rt_fail(s,10,NULL);return 0;}
    uint64_t magnitude=o->length?o->as.bigint.limbs[0]:0;
    if(o->length==2)magnitude|=(uint64_t)o->as.bigint.limbs[1]<<32;
    uint64_t limit=o->as.bigint.sign<0?UINT64_C(9223372036854775808):INT64_MAX;
    if(magnitude>limit){rt_fail(s,10,NULL);return 0;}
    *index=o->as.bigint.sign<0?(magnitude==UINT64_C(9223372036854775808)?INT64_MIN:-(int64_t)magnitude):(int64_t)magnitude;
    return 1;
}
#include "owned_strings.inc"

RTValue rt_builtin(RTState *s, int op, RTValue receiver, int argc, const RTValue *args) {
    int array=rt_kind(receiver,RT_ARRAY), hash=rt_kind(receiver,RT_HASH);
    RTObject *o=rt_pointer(receiver)?rt_object_value(receiver):NULL;
    const char *name = op==RT_B_GET?"[]":op==RT_B_SET?"[]=":op==RT_B_PUSH?"<<":op==RT_B_SIZE?"size":op==RT_B_LENGTH?"length":
        op==RT_B_KEYS?"keys":op==RT_B_CLEAR?"clear":op==RT_B_IDENTITY?"equal?":op==RT_B_FREEZE?"freeze":op==RT_B_FROZEN?"frozen?":"to_s";
    int expected = op==RT_B_SET?2:op==RT_B_GET||op==RT_B_PUSH||op==RT_B_IDENTITY?1:0;
    if (argc!=expected) {
        /* Valid Ruby overloads outside this experiment must not masquerade
         * as invalid Ruby arity. Slicing and radix conversion need more work. */
        int unsupported=(array && op==RT_B_GET && argc==2) || (rt_numeric(receiver) && op==RT_B_TO_S && argc==1);
        rt_fail(s,unsupported?9:2,NULL); return RT_NIL;
    }
    int core = op==RT_B_IDENTITY?RT_IDENTITY:op==RT_B_FREEZE?RT_FREEZE:op==RT_B_FROZEN?RT_FROZEN:
        op==RT_B_TO_S?(rt_numeric(receiver)?RT_INT_TO_S:rt_kind(receiver,RT_STRING)?RT_STRING_TO_S:-1):
        rt_kind(receiver,RT_STRING)?(op==RT_B_PUSH?RT_STRING_PUSH:op==RT_B_CLEAR?RT_STRING_CLEAR:-1):
        array?(op==RT_B_GET?RT_ARRAY_GET:op==RT_B_SET?RT_ARRAY_SET:op==RT_B_PUSH?RT_ARRAY_PUSH:op==RT_B_SIZE?RT_ARRAY_SIZE:op==RT_B_LENGTH?RT_ARRAY_LENGTH:op==RT_B_CLEAR?RT_ARRAY_CLEAR:-1):
        hash?(op==RT_B_GET?RT_HASH_GET:op==RT_B_SET?RT_HASH_SET:op==RT_B_SIZE?RT_HASH_SIZE:op==RT_B_LENGTH?RT_HASH_LENGTH:op==RT_B_KEYS?RT_HASH_KEYS:op==RT_B_CLEAR?RT_HASH_CLEAR:-1):-1;
    if (core<0) { rt_fail(s,(op==RT_B_TO_S || (rt_numeric(receiver) && (op==RT_B_GET || op==RT_B_PUSH)) || (rt_kind(receiver,RT_STRING) && op!=RT_B_PUSH && op!=RT_B_KEYS))?9:3,name); return RT_NIL; }
    if (s->core_private[core]) { rt_fail(s,3,name); return RT_NIL; }
    if (op==RT_B_IDENTITY) return receiver==args[0]?RT_TRUE:RT_FALSE;
    if (op==RT_B_FREEZE) { if(o)o->frozen=1; if(receiver==RT_SELF)s->self_frozen=1; return receiver; }
    if (op==RT_B_FROZEN) return rt_numeric(receiver) ? RT_TRUE : (o?o->frozen:receiver==RT_SELF?s->self_frozen:1)?RT_TRUE:RT_FALSE;
    if(core==RT_STRING_PUSH){
        RTValue result=rt_string_push(s,receiver,args[0]);
        if(!s->error && s->core_modes[core])result=rt_string_push(s,receiver,args[0]);
        return result;
    }
    if (op==RT_B_TO_S) return rt_numeric(receiver)?rt_integer_to_s(s,receiver):receiver;
    if (op==RT_B_SIZE || op==RT_B_LENGTH) return rt_box((int64_t)o->length);
    if (op==RT_B_CLEAR) { if(o->frozen){rt_fail(s,5,NULL);return RT_NIL;} o->length=0; if(o->kind==RT_STRING)o->as.string.bytes[0]=0; return receiver; }
    if (hash) {
        if(op==RT_B_SET) return rt_hash_set(s,receiver,args[0],args[1]);
        if(op==RT_B_GET) {
            if(!rt_key_supported(args[0])){rt_fail(s,9,NULL);return RT_NIL;}
            size_t i=rt_hash_index(s,o,args[0]); return i==o->length?RT_NIL:o->as.cells.items[2*i+1];
        }
        if(o->length>INT_MAX){rt_fail(s,6,NULL);return RT_NIL;}
        RTRoot root={s->roots,&receiver,1};s->roots=&root;
        /* Input keys stay rooted through the receiver. */
        RTValue result=rt_array_new(s,0,NULL);
        RTValue roots[]={receiver,result}; RTRoot both={root.previous,roots,2};s->roots=&both;
        if(!s->error && rt_cells_grow(s,rt_object_value(result),o->length)) {
            RTObject *a=rt_object_value(result);
            for(size_t i=0;i<o->length;++i)a->as.cells.items[i]=o->as.cells.items[2*i];
            a->length=o->length;
        }
        s->roots=root.previous;return result;
    }
    if(op==RT_B_PUSH && o->frozen){rt_fail(s,5,NULL);return RT_NIL;}
    int64_t index=(int64_t)o->length;
    if(op!=RT_B_PUSH){
        if(!rt_small(args[0]) && op==RT_B_SET && o->frozen){rt_fail(s,5,NULL);return RT_NIL;}
        if(!rt_index(s,args[0],&index))return RT_NIL;
        if(index<0)index+=(int64_t)o->length;
    }
    if(op==RT_B_GET)return index<0||(uint64_t)index>=o->length?RT_NIL:o->as.cells.items[index];
    if(index<0){rt_fail(s,11,NULL);return RT_NIL;}
    if(o->frozen){rt_fail(s,5,NULL);return RT_NIL;}
    if((uint64_t)index >= (uint64_t)LONG_MAX/sizeof(RTValue)){rt_fail(s,11,NULL);return RT_NIL;}
    RTValue roots[]={receiver,args[0],argc==2?args[1]:RT_NIL};RTRoot root={s->roots,roots,3};s->roots=&root;
    if(rt_cells_grow(s,o,(size_t)index+1)){
        for(size_t i=o->length;i<(size_t)index;++i)o->as.cells.items[i]=RT_NIL;
        o->as.cells.items[index]=op==RT_B_PUSH?args[0]:args[1];
        if((size_t)index>=o->length)o->length=(size_t)index+1;
    }
    s->roots=root.previous;return op==RT_B_PUSH?receiver:args[1];
}
/* Ruby container == terminates on recursive pairs. A work list keeps deeply
 * nested comparisons off the C stack; no managed allocation occurs here. */
static RTValue rt_graph_equal(RTState *s, RTValue left, RTValue right) {
    typedef struct {RTValue a,b;} Pair;
    size_t count=1,cap=16; Pair *pairs=malloc(cap*sizeof(*pairs));
    if(!pairs){rt_fail(s,6,NULL);return RT_NIL;} pairs[0]=(Pair){left,right};int equal=1;
    for(size_t cursor=0;cursor<count && equal;++cursor){
        if(rt_cancelled){rt_fail(s,8,NULL);equal=0;break;}
        RTValue a=pairs[cursor].a,b=pairs[cursor].b;
        if(a==b)continue;
        int ac=rt_kind(a,RT_ARRAY)||rt_kind(a,RT_HASH),bc=rt_kind(b,RT_ARRAY)||rt_kind(b,RT_HASH);
        if(!ac || !bc){if(!rt_key_equal(s,a,b))equal=0;continue;}
        RTObject *x=rt_object_value(a),*y=rt_object_value(b);
        if(x->kind!=y->kind||x->length!=y->length){equal=0;break;}
        int seen=0;for(size_t i=0;i<cursor;++i)if(pairs[i].a==a&&pairs[i].b==b){seen=1;break;}
        if(seen)continue;
        if(x->length>SIZE_MAX-count||count+x->length>SIZE_MAX/sizeof(*pairs)){rt_fail(s,6,NULL);equal=0;break;}
        size_t need=count+x->length;
        if(need>cap){cap=need;Pair *next=realloc(pairs,cap*sizeof(*pairs));if(!next){rt_fail(s,6,NULL);equal=0;break;}pairs=next;}
        for(size_t i=0;i<x->length;++i){
            if(x->kind==RT_ARRAY)pairs[count++]=(Pair){x->as.cells.items[i],y->as.cells.items[i]};
            else {size_t j=rt_hash_index(s,y,x->as.cells.items[2*i]);if(j==y->length){equal=0;break;}pairs[count++]=(Pair){x->as.cells.items[2*i+1],y->as.cells.items[2*j+1]};}
        }
    }
    free(pairs);return equal?RT_TRUE:RT_FALSE;
}
