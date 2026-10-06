#include "owned_runtime.h"
#include <assert.h>
#define main stream_fixture_cli
#ifndef TUMBLER_STREAM_PROGRAM
#define TUMBLER_STREAM_PROGRAM "../build/owned-activations/program.c"
#endif
#include TUMBLER_STREAM_PROGRAM
#undef main

static RTValue cancel_after_chunk(RTState *s,void *context,int argc,const RTValue *args){
    assert(argc==1);RTValue retained=*(RTValue *)context;
    rt_builtin(s,RT_B_PUSH,retained,1,args);rt_collect(s);
    rt_cancelled=1;return RT_NIL;
}
#ifndef TUMBLER_ACTIVATION_ROOTS_ENTRY
#define TUMBLER_ACTIVATION_ROOTS_ENTRY main
#endif
int TUMBLER_ACTIVATION_ROOTS_ENTRY(void){
    for(int mode=0;mode<5;++mode){
        RTState *s=rt_create(&program,1,1);assert(s && !s->error);
        s->escape_enabled=mode!=0;s->borrow_enabled=mode>=2;s->activation_enabled=mode==3?1:mode==4?2:0;s->gc_stress=1;
        s->retained[2]=rt_string_new(s,(const unsigned char *)"abc",3,0);
        RTValue args[]={s->retained[2],rt_box(3)};
        s->retained[0]=rt_invoke(s,rt_find_method(s,"count"),2,args,1);assert(!s->error);
        s->retained[3]=rt_array_new(s,0,NULL);RTValue received=s->retained[3];
        s->retained[1]=rt_host_callback_new(s,cancel_after_chunk,&received,received);
        s->retained[2]=rt_string_new(s,(const unsigned char *)"",0,0);s->retained[3]=RT_NIL;
        RTValue call[]={s->retained[0],s->retained[2],rt_box(-1),rt_box(-1),RT_FALSE,s->retained[1]};
        rt_invoke(s,rt_find_method(s,"serve"),6,call,1);
        assert((s->native_activations>0)==(mode>=3));
        assert(s->error==8 && !s->roots && !s->depth && !s->cleanup_depth);
        RTObject *resource=(RTObject *)s->retained[0];
        assert(resource->as.cells.items[0]==rt_box(1) && resource->as.cells.items[2]==RT_NIL);
        rt_collect(s);RTObject *chunks=(RTObject *)received;assert(chunks->length==1);
        RTObject *chunk=(RTObject *)chunks->as.cells.items[0];assert(chunk->length==3 && chunk->as.string.bytes[0]=='a');
        assert(((RTObject *)s->retained[2])->length==3);
        rt_cancelled=0;s->error=0;s->retained[0]=s->retained[1]=s->retained[2]=RT_NIL;rt_collect(s);
        assert(s->live_objects==(size_t)program.literal_count);
        /* A replaced callee retains a heap Proc after its creator has gone.
         * Subsequent writes in that creator must update the captured binding. */
        int synchronous=rt_find_method(s,"synchronous");rt_define(s,synchronous,rt_find_method(s,"keeper"));
        RTValue value=rt_box(42);s->retained[0]=rt_invoke(s,rt_find_method(s,"shared"),1,&value,1);assert(!s->error);
        RTObject *result=(RTObject *)s->retained[0];s->retained[1]=result->as.cells.items[0];s->retained[0]=RT_NIL;rt_collect(s);
        assert(rt_value_kind(s->retained[1],RT_CLOSURE));
        RTValue invoke[]={s->retained[1],rt_box(7)};s->retained[0]=rt_invoke(s,rt_find_method(s,"invoke"),2,invoke,1);assert(!s->error);
        result=(RTObject *)s->retained[0];RTObject *binding=(RTObject *)result->as.cells.items[0];
        assert(binding->length==7 && binding->as.string.bytes[0]=='r' && result->as.cells.items[1]==rt_box(7));
        rt_define(s,synchronous,synchronous);s->retained[0]=s->retained[1]=RT_NIL;rt_collect(s);
        assert(s->live_objects==(size_t)program.literal_count);
        RTValue recurse[]={rt_box(100),RT_NIL};rt_invoke(s,rt_find_method(s,"recursive_borrow"),2,recurse,1);
        assert(s->error==7 && !s->roots && !s->depth && !s->cleanup_depth);
        s->error=0;rt_collect(s);assert(s->live_objects==(size_t)program.literal_count);
        rt_destroy(s);
    }
    puts("{\"native_activation_roots_and_unwind\":\"passed\",\"controls\":[\"heap-closures\",\"heap-calls\",\"block-vm\",\"native-blocks\",\"native\"]}");
    return 0;
}
