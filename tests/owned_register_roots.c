#include "owned_runtime.h"
#include <assert.h>
#include <string.h>
#define TUMBLER_ACTIVATION_ROOTS_ENTRY activation_roots_main
#include "owned_activation_roots.c"

struct Observation { size_t length, matching[8]; int calls, cancel, allocate; };
static RTValue observe_checkpoint(RTState *s,void *context,int argc,const RTValue *args){
    (void)args;assert(argc==1);
    struct Observation *o=context;assert(o->calls<8);
    rt_collect(s);size_t matching=0;
    for(RTObject *p=s->objects;p;p=p->next)
        if(p->kind==RT_STRING && p->length==o->length)++matching;
    o->matching[o->calls++]=matching;
    if(o->allocate){
        static const unsigned char bytes[65536]={0};assert(o->length<=sizeof(bytes));
        s->retained[2]=rt_string_new(s,bytes,o->length,0);assert(!s->error);
    }
    if(o->cancel)rt_cancelled=1;
    return RT_NIL;
}
#ifndef TUMBLER_REGISTER_ROOTS_ENTRY
#define TUMBLER_REGISTER_ROOTS_ENTRY main
#endif
int TUMBLER_REGISTER_ROOTS_ENTRY(void){
    activation_roots_main();
    size_t peaks[2];
    for(int mode=0;mode<2;++mode){
        RTState *s=rt_create(&program,1,1);assert(s && !s->error);
        s->activation_enabled=mode?2:0;s->gc_stress=1;
        unsigned char bytes[32768];memset(bytes,'x',sizeof(bytes));
        s->retained[0]=rt_string_new(s,bytes,sizeof(bytes),0);
        struct Observation o={.length=sizeof(bytes)*2,.allocate=1};
        s->retained[1]=rt_host_callback_new(s,observe_checkpoint,&o,RT_NIL);
        RTValue args[]={s->retained[0],s->retained[1],RT_TRUE};
        s->peak_heap_bytes=s->heap_bytes;
        RTValue value=rt_invoke(s,rt_find_method(s,"checkpoint_dead"),2,args,1);
        assert(!s->error && o.calls==1 && ((RTObject *)value)->length==4);
        assert(o.matching[0]==(size_t)(mode && REGISTER_LAYOUT?0:1));
        size_t dead_retained=o.matching[0];
        peaks[mode]=s->peak_heap_bytes;
        o.allocate=0;s->retained[2]=RT_NIL;rt_collect(s);
        o.calls=0;value=rt_invoke(s,rt_find_method(s,"checkpoint_rescue"),3,args,1);
        assert(!s->error && o.calls==3 && ((RTObject *)value)->length==o.length);
        for(int i=0;i<3;++i)assert(o.matching[i]>=1);
        o.calls=0;value=rt_invoke(s,rt_find_method(s,"checkpoint_binding"),2,args,1);
        assert(!s->error && o.calls==2 && ((RTObject *)value)->length==o.length);
        for(int i=0;i<2;++i)assert(o.matching[i]>=1);
        o.calls=0;RTValue loop_args[]={args[0],rt_box(4),args[1]};
        s->retained[2]=rt_invoke(s,rt_find_method(s,"checkpoint_loop"),3,loop_args,1);
        assert(!s->error && o.calls==4 && ((RTObject *)s->retained[2])->length==1);
        rt_collect(s);RTObject *array=(RTObject *)s->retained[2];
        assert(((RTObject *)array->as.cells.items[0])->length==o.length);
        o.calls=0;o.cancel=1;
        rt_invoke(s,rt_find_method(s,"checkpoint_rescue"),3,args,1);
        assert(s->error==8 && o.calls==2); /* original callback, then ensure */
        rt_cancelled=0;s->error=0;
        assert(!s->roots && !s->depth && !s->cleanup_depth);
        for(int i=0;i<3;++i)s->retained[i]=RT_NIL;
        rt_collect(s);assert(s->live_objects==(size_t)program.literal_count);
        printf("{\"register_checkpoint_roots\":\"passed\",\"native\":%d,\"register_layout\":%d,\"dead_strings_retained_at_callback\":%zu,\"overlapping_allocation_peak_heap_bytes\":%zu}\n",mode,REGISTER_LAYOUT,dead_retained,peaks[mode]);
        rt_destroy(s);
    }
    assert(REGISTER_LAYOUT?(peaks[0]>=peaks[1] && peaks[0]-peaks[1]>=65536):peaks[0]==peaks[1]);
    return 0;
}
