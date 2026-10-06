#include "owned_runtime.h"
#include <assert.h>
#include <string.h>

int main(void){
    static const RTDefinition definition={.name="probe"};
    static const RTNative native={0};
    static const RTProgram program={.method_count=1,.definitions=&definition,.native=&native,.owner="Probe"};
    for(int policy=0;policy<3;++policy){
        RTState *s=rt_create(&program,0,0);assert(s && !s->error);
        s->inline_cells=policy;s->gc_stress=1;
        RTValue owners[]={RT_NIL,RT_NIL};
        RTRoot root={s->roots,owners,2};s->roots=&root;
        RTValue values[32];for(int i=0;i<32;++i)values[i]=rt_box(i);
        owners[0]=rt_array_new(s,32,values);assert(!s->error);
        RTObject *array=(RTObject *)owners[0];
        assert((array->as.cells.items==(RTValue *)(array+1))==(policy==1));
        RTValue extra=rt_box(99);rt_builtin(s,RT_B_PUSH,owners[0],1,&extra);
        assert(!s->error && (RTObject *)owners[0]==array && array->length==33);
        assert(array->size==sizeof(*array)+(64+(policy==1?32:0))*sizeof(RTValue));
        rt_collect(s);
        for(int i=0;i<32;++i)assert(array->as.cells.items[i]==rt_box(i));
        assert(array->as.cells.items[32]==extra);
        owners[1]=rt_hash_new(s,4);assert(!s->error);
        RTObject *hash=(RTObject *)owners[1];
        assert((hash->as.cells.items==(RTValue *)(hash+1))==(policy!=0));
        for(int i=0;i<6;++i){rt_hash_set(s,owners[1],rt_box(i),owners[0]);assert(!s->error);}
        assert(hash->size==sizeof(*hash)+(8+(policy?4:0))*2*sizeof(RTValue));
        rt_collect(s);
        for(int i=0;i<6;++i)assert(hash->as.cells.items[2*i+1]==owners[0]);
        assert(s->cell_allocations==(uint64_t)(policy==0?4:policy==1?2:3));
        assert(s->heap_bytes==array->size+hash->size);
        printf("{\"container_policy_roots\":\"passed\",\"policy\":%d,\"buffer_allocator_calls\":%llu,\"retained_heap_bytes\":%zu}\n",policy,(unsigned long long)s->cell_allocations,s->heap_bytes);
        /* A selectable root must read the current binding and support bit 63. */
        RTValue bindings[64];for(int i=0;i<64;++i)bindings[i]=RT_NIL;
        RTBindingRoots selected={bindings,UINT64_C(1)<<63};
        RTRoot masked={s->roots,(RTValue *)&selected,RT_ROOT_MASKED};s->roots=&masked;
        bindings[63]=rt_string_new(s,(const unsigned char *)"first",5,0);
        rt_collect(s);assert(((RTObject *)bindings[63])->length==5);
        bindings[63]=rt_string_new(s,(const unsigned char *)"second",6,0);
        rt_collect(s);assert(((RTObject *)bindings[63])->length==6);
        selected.mask=0;rt_collect(s);assert(s->heap_bytes==array->size+hash->size);
        s->roots=masked.previous;
        /* Retained self references and cleared, stale buffer entries. */
        rt_builtin(s,RT_B_PUSH,owners[0],1,&owners[0]);assert(!s->error);
        rt_collect(s);assert(array->as.cells.items[33]==owners[0]);
        rt_builtin(s,RT_B_CLEAR,owners[1],0,NULL);assert(!s->error);
        owners[0]=RT_NIL;rt_collect(s);assert(s->live_objects==1);
        owners[1]=RT_NIL;rt_collect(s);assert(!s->live_objects && !s->heap_bytes);
        s->roots=root.previous;rt_destroy(s);
    }
    return 0;
}
