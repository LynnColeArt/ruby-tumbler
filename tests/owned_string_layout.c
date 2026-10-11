#define _GNU_SOURCE
#include <stdlib.h>
#include <assert.h>
#include <string.h>
#include "owned_runtime.h"
_Static_assert(sizeof(RTObject)==64,"String packing must preserve the object header ABI");
static int fail_buffer;
static void *layout_malloc(size_t n){if(fail_buffer){fail_buffer=0;return NULL;}return malloc(n);}
static void *layout_realloc(void *p,size_t n){if(fail_buffer){fail_buffer=0;return NULL;}return realloc(p,n);}
#define malloc layout_malloc
#define realloc layout_realloc
#include "../runtime/owned_runtime.c"
#undef malloc
#undef realloc
static void accounting(RTState *s){
    size_t bytes=0,objects=0;
    for(RTObject *o=s->objects;o;o=o->next){bytes+=o->size;objects++;}
    assert(bytes==s->heap_bytes && objects==s->live_objects);
}
static void text(RTValue v,const unsigned char *p,size_t n){
    assert(rt_kind(v,RT_STRING));RTObject *o=(RTObject *)v;
    assert(o->length==n && !memcmp(o->as.string.bytes,p,n) && !o->as.string.bytes[n]);
}
int main(void){
    const RTLiteral literal={(const unsigned char *)"lit",3};
    const RTProgram program={.method_count=1,.literal_count=1,.literals=&literal};
    unsigned char bytes[4096];for(size_t i=0;i<sizeof(bytes);++i)bytes[i]=(unsigned char)(i%251);
    for(int packed=0;packed<=1;++packed){
        setenv("TUMBLER_INLINE_STRINGS",packed?"1":"0",1);
        RTState *s=rt_create(&program,0,0);assert(s && !s->error && s->inline_strings==packed);s->gc_stress=1;
        size_t base=s->heap_bytes;uint64_t objects=s->allocations,buffers=s->string_buffer_allocations;
        const size_t lengths[]={0,1,30,31,32,33,63,4096};
        for(size_t i=0;i<sizeof(lengths)/sizeof(*lengths);++i){
            size_t n=lengths[i];s->retained[i]=rt_string_new(s,bytes,n,0);assert(!s->error);
            RTObject *o=(RTObject *)s->retained[i];text(s->retained[i],bytes,n);
            assert((o->as.string.bytes==(unsigned char *)(o+1))==(packed && n<32));
            assert(o->size==sizeof(*o)+n+1 && o->as.string.capacity==n+1);accounting(s);
        }
        assert(s->allocations-objects==8 && s->string_buffer_allocations-buffers==(packed?4:8));
        /* Self append preserves identity through spill, and repeated self-source
         * fragments snapshot the original bytes before an allocating growth. */
        RTValue value=s->retained[1];assert(rt_string_push(s,value,value)==value);unsigned char twice[]={0,0};text(value,twice,2);
        RTValue fragments[]={value,value};assert(rt_string_append_parts(s,value,2,fragments)==value);
        unsigned char six[6]={0};text(value,six,6);assert(!s->error);
        RTObject *o=(RTObject *)value;size_t extent=rt_string_inline_capacity(o);
        assert(extent==(packed?2:0));assert(o->size==sizeof(*o)+extent+o->as.string.capacity);
        /* Overlapping replacement may reembed a slice before freeing the old
         * external allocation. Its stranded packed extent remains accounted. */
        rt_replace(s,value,o->as.string.bytes+1,1);assert(!s->error);text(value,bytes,1);
        assert((o->as.string.bytes==(unsigned char *)(o+1))==packed);
        assert(o->size==sizeof(*o)+2 && o->as.string.capacity==2);
        rt_replace(s,value,bytes,63);assert(!s->error);text(value,bytes,63);
        assert(o->size==sizeof(*o)+(packed?2:0)+64);
        rt_replace(s,value,o->as.string.bytes+10,1);text(value,bytes+10,1);assert(!s->error);
        size_t retained=o->size;rt_builtin(s,RT_B_CLEAR,value,0,NULL);assert(!s->error && o->size==retained && !o->length);
        /* Frozen replacement/growth fail before changing storage or counters. */
        o->frozen=1;uint64_t calls=s->string_buffer_allocations;
        rt_replace(s,value,bytes,63);assert(s->error==5);s->error=0;
        rt_string_push(s,value,s->retained[7]);assert(s->error==5);s->error=0;
        assert(o->size==retained && s->string_buffer_allocations==calls);o->frozen=0;
        /* A failed spill/realloc must retain bytes, identity and accounting. */
        s->retained[8]=rt_string_new(s,bytes,31,0);RTObject *failure=(RTObject *)s->retained[8];
        rt_collect(s);size_t size=failure->size,heap=s->heap_bytes;unsigned char *pointer=failure->as.string.bytes;
        calls=s->string_buffer_allocations;fail_buffer=1;
        rt_string_push(s,s->retained[8],s->retained[8]);assert(s->error==6 && !fail_buffer);s->error=0;
        text(s->retained[8],bytes,31);assert(failure->size==size && failure->as.string.bytes==pointer && s->heap_bytes==heap && s->string_buffer_allocations==calls);
        fail_buffer=1;rt_replace(s,s->retained[8],bytes,63);assert(s->error==6 && !fail_buffer);s->error=0;
        text(s->retained[8],bytes,31);assert(failure->size==size && failure->as.string.bytes==pointer && s->heap_bytes==heap);
        /* Both join and constructor allocate packed results at the same bound. */
        RTValue parts[]={s->retained[8]};s->retained[9]=rt_string_join(s,1,parts,0);assert(!s->error);
        RTObject *join=(RTObject *)s->retained[9];assert((join->as.string.bytes==(unsigned char *)(join+1))==packed);
        text(s->retained[9],bytes,31);assert(s->retained[9]!=s->retained[8]);
        rt_replace(s,s->retained[8],bytes,SIZE_MAX);assert(s->error==2);s->error=0;
        /* Replacing a wide packed String leaves usable packed capacity: an
         * aliased append can stay inline without any buffer allocator call. */
        rt_replace(s,s->retained[8],bytes,1);assert(!s->error);
        calls=s->string_buffer_allocations;RTValue owner=s->retained[8];
        assert(rt_string_push(s,owner,owner)==owner && !s->error);
        text(owner,twice,2);
        if(packed)assert(s->string_buffer_allocations==calls && ((RTObject *)owner)->as.string.bytes==(unsigned char *)((RTObject *)owner+1));
        /* A failed initial external-buffer allocation leaves an unreachable
         * header that must be reclaimed safely by the collector. */
        fail_buffer=1;assert(rt_string_new(s,bytes,63,0)==RT_NIL && s->error==6 && !fail_buffer);s->error=0;
        accounting(s);for(int i=0;i<32;++i)s->retained[i]=RT_NIL;
        rt_collect(s);accounting(s);assert(s->heap_bytes==base && !s->roots && !s->depth);
        printf("{\"inline_strings\":%d,\"layout_probe\":true,\"failure_probe\":true,\"reclaimed\":true,\"string_buffers\":%llu,\"string_spills\":%llu,\"string_reembeds\":%llu}\n",packed,(unsigned long long)s->string_buffer_allocations,(unsigned long long)s->string_spills,(unsigned long long)s->string_reembeds);
        rt_destroy(s);
    }
    return 0;
}
