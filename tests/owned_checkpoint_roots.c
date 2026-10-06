#define TUMBLER_REGISTER_ROOTS_ENTRY register_roots_main
#include "owned_register_roots.c"

#ifndef TUMBLER_CHECKPOINT_ROOTS_ENTRY
#define TUMBLER_CHECKPOINT_ROOTS_ENTRY main
#endif
int TUMBLER_CHECKPOINT_ROOTS_ENTRY(void){
    register_roots_main();
    for(int mode=0;mode<2;++mode){
        RTState *s=rt_create(&program,1,1);assert(s && !s->error);
        s->activation_enabled=mode?2:0;s->gc_stress=1;
        unsigned char bytes[1024];memset(bytes,'x',sizeof(bytes));
        s->retained[0]=rt_string_new(s,bytes,sizeof(bytes),0);
        struct Observation o={.length=sizeof(bytes)*2};
        s->retained[1]=rt_host_callback_new(s,observe_checkpoint,&o,RT_NIL);
        for(int choose=0;choose<2;++choose){
            RTValue args[]={s->retained[0],s->retained[1],choose?RT_TRUE:RT_FALSE};
            o.calls=0;
            RTValue result=rt_invoke(s,rt_find_method(s,"checkpoint_transition"),3,args,1);
            assert(!s->error && o.calls==1);
            if(choose)assert(((RTObject *)result)->length==o.length && o.matching[0]>=1);
            else assert(result==rt_box(0));
            o.calls=0;
            s->retained[2]=rt_invoke(s,rt_find_method(s,"checkpoint_cache_join"),3,args,1);
            assert(!s->error && o.calls==2);
            rt_collect(s);
            RTObject *array=(RTObject *)s->retained[2];assert(array->length==2);
            assert(((RTObject *)array->as.cells.items[0])->length==o.length);
            assert(((RTObject *)array->as.cells.items[1])->length==sizeof(bytes)+1);
            s->retained[2]=RT_NIL;
            o.calls=0;
            result=rt_invoke(s,rt_find_method(s,"checkpoint_exception_transition"),3,args,1);
            assert(!s->error && o.calls==3);
            if(choose)assert(result==rt_box(0));
            else assert(((RTObject *)result)->length==o.length);
        }
        o.calls=0;
        RTValue args[]={s->retained[0],s->retained[1],rt_box(4)};
        s->retained[2]=rt_invoke(s,rt_find_method(s,"checkpoint_recolor"),3,args,1);
        assert(!s->error && o.calls==4);rt_collect(s);
        RTObject *array=(RTObject *)s->retained[2];assert(array->length==4);
        assert(array->as.cells.items[0]==rt_box(0));
        assert(((RTObject *)array->as.cells.items[1])->length==o.length);
        assert(array->as.cells.items[2]==rt_box(2) && array->as.cells.items[3]==rt_box(3));
        assert(!s->roots && !s->depth && !s->cleanup_depth);
        for(int i=0;i<3;++i)s->retained[i]=RT_NIL;
        rt_collect(s);assert(s->live_objects==(size_t)program.literal_count);
        rt_destroy(s);
    }
    puts("{\"colored_checkpoint_transitions\":\"passed\"}");
    return 0;
}
