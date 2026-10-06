#define TUMBLER_CHECKPOINT_ROOTS_ENTRY checkpoint_roots_main
#include "owned_checkpoint_roots.c"

int main(void){
    checkpoint_roots_main();
    size_t peak[2];
    for(int mode=0;mode<2;++mode){
        RTState *s=rt_create(&program,1,1);assert(s && !s->error);
        s->activation_enabled=mode?2:0;s->gc_stress=1;
        unsigned char bytes[32768];memset(bytes,'x',sizeof(bytes));
        s->retained[0]=rt_string_new(s,bytes,sizeof(bytes),0);
        struct Observation o={.length=sizeof(bytes)*2,.allocate=1};
        s->retained[1]=rt_host_callback_new(s,observe_checkpoint,&o,RT_NIL);
        RTValue args[]={s->retained[0],s->retained[1]};
        s->peak_heap_bytes=s->heap_bytes;
        RTValue result=rt_invoke(s,rt_find_method(s,"binding_dead"),2,args,1);
        assert(!s->error && o.calls==1 && ((RTObject *)result)->length==4);
        assert(o.matching[0]==(size_t)(mode && LIVE_BINDINGS?0:1));
        peak[mode]=s->peak_heap_bytes;
        o.allocate=0;s->retained[2]=RT_NIL;rt_collect(s);
        o.calls=0;result=rt_invoke(s,rt_find_method(s,"binding_rescue"),2,args,1);
        assert(!s->error && o.calls==2 && ((RTObject *)result)->length==o.length);
        for(int i=0;i<2;++i)assert(o.matching[i]>=1);
        o.calls=0;s->retained[2]=rt_invoke(s,rt_find_method(s,"binding_escaped"),2,args,1);
        assert(!s->error && o.calls==1);rt_collect(s);
        result=rt_callback(s,s->retained[2],0,NULL);
        assert(!s->error && ((RTObject *)result)->length==o.length);
        s->retained[2]=RT_NIL;rt_collect(s);
        o.calls=0;result=rt_invoke(s,rt_find_method(s,"binding_reassign"),2,args,1);
        assert(!s->error && o.calls==2 && result==RT_NIL);
        assert(o.matching[0]>=1); /* future binding writes still need the cell */
        assert(!s->roots && !s->depth && !s->cleanup_depth);
        for(int i=0;i<3;++i)s->retained[i]=RT_NIL;
        rt_collect(s);assert(s->live_objects==(size_t)program.literal_count);
        printf("{\"binding_lifetime_roots\":\"passed\",\"native\":%d,\"live_bindings\":%d,\"overlapping_allocation_peak_heap_bytes\":%zu}\n",mode,LIVE_BINDINGS,peak[mode]);
        rt_destroy(s);
    }
    assert(LIVE_BINDINGS?(peak[0]>=peak[1] && peak[0]-peak[1]>=65536):peak[0]==peak[1]);
    return 0;
}
