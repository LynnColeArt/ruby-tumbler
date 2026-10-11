#include <string.h>
#include <assert.h>
#define main object_program_main
#include OBJECT_PROGRAM
#undef main
#define rt_kind rt_value_kind
#define rt_object_value(value) ((RTObject *)(value))
static int selector(const char *name){
    for(int i=0;i<program.classes->selector_count;++i)if(!strcmp(program.classes->selectors[i],name))return i;
    assert(0);return -1;
}
static int method(RTState *s,const char *name){int id=rt_find_method(s,name);assert(id>=0);return id;}
static RTValue mutate(RTState *s,void *context,int argc,const RTValue *args){
    (void)context;(void)args;assert(argc==0);
    rt_collect(s);
    rt_define(s,method(s,"Counter#value"),method(s,"Counter#alternate"));
    /* The callback must still see the ObjectHarness receiver, not Counter. */
    assert(s->receiver==s->entry_receiver);
    return RT_NIL;
}
static RTValue send0(RTState *s,RTValue receiver,const char *name){return rt_send(s,receiver,selector(name),0,NULL,1,RT_NIL);}
static void reset_error(RTState *s){s->error=0;s->error_name=NULL;}
#include "owned_objects_specialization.c"
int main(void){
    specialization_contracts();
    for(int variant=0;variant<5;++variant)for(int cache=0;cache<=1;++cache){
        int native=variant>0,options=variant?variant-1:0;
        RTState *s=rt_create(&program,native,cache);assert(s&&!s->error);
        s->object_leaves_enabled=options&1;s->object_primitives_enabled=options>>1;
        s->gc_stress=1;
        size_t baseline=s->heap_bytes,baseline_objects=s->live_objects;
        RTValue roots[8];for(int i=0;i<8;++i)roots[i]=RT_NIL;
        RTRoot frame={s->roots,roots,8};s->roots=&frame;
        assert(send0(s,rt_class_value(0),"frozen?")==RT_FALSE);
        rt_core_change(s,RT_FROZEN,0,1);
        send0(s,rt_class_value(0),"frozen?");assert(s->error==3);reset_error(s);
        rt_core_change(s,RT_FROZEN,0,0);
        RTValue value=rt_box(5);
        roots[0]=rt_send(s,rt_class_value(0),selector("new"),1,&value,1,RT_NIL);
        assert(!s->error && rt_kind(roots[0],RT_INSTANCE));
        assert(send0(s,roots[0],"other")==RT_NIL);
        for(int i=0;i<32;++i)assert(send0(s,roots[0],"value")==rt_box(5));
        uint64_t scans=s->lookup_scans,hits=s->lookup_hits;
        for(int i=0;i<32;++i)assert(send0(s,roots[0],"value")==rt_box(5));
        assert(cache?(s->lookup_scans==scans && s->lookup_hits==hits+32):(s->lookup_scans==scans+32 && s->lookup_hits==hits));
        roots[1]=rt_host_callback_new(s,mutate,NULL,RT_NIL);
        RTValue args[]={roots[0],roots[1]};
        roots[2]=rt_invoke(s,method(s,"ObjectHarness#between"),2,args,1);
        assert(!s->error && rt_kind(roots[2],RT_ARRAY));
        RTValue *items=rt_object_value(roots[2])->as.cells.items;
        assert(items[0]==rt_box(5)&&items[1]==rt_box(105)&&items[2]==s->entry_receiver);
        assert(s->receiver==s->entry_receiver && s->roots==&frame && !s->depth);
        rt_define(s,method(s,"Counter#value"),method(s,"Counter#value"));
        uint64_t revision=s->revision;
        rt_define(s,method(s,"Counter#value"),method(s,"DoubleCounter#value"));
        assert(s->error==1 && s->revision==revision);reset_error(s);
        assert(send0(s,roots[0],"value")==rt_box(5));
        roots[3]=send0(s,roots[0],"closure");
        roots[0]=roots[1]=roots[2]=RT_NIL;
        rt_collect(s);
        RTValue amount=rt_box(2);
        roots[4]=rt_callback(s,roots[3],1,&amount);
        assert(!s->error && send0(s,roots[4],"value")==rt_box(7));
        /* A lexical-self closure can form a cycle with its own instance. */
        rt_send(s,roots[4],selector("peer"),1,&roots[3],1,RT_NIL);
        rt_collect(s);
        assert(send0(s,roots[4],"other")==roots[3]);
        rt_send(s,roots[4],selector("freeze"),0,NULL,1,RT_NIL);
        rt_callback(s,roots[3],1,&amount);
        assert(s->error==5 && s->receiver==s->entry_receiver && !s->depth && s->roots==&frame);reset_error(s);
        roots[5]=rt_send(s,rt_class_value(1),selector("new"),1,&value,1,RT_NIL);
        assert(send0(s,roots[5],"value")==rt_box(10));
        rt_define(s,method(s,"DoubleCounter#value"),-1);
        assert(send0(s,roots[5],"value")==rt_box(5));
        rt_define(s,method(s,"Counter#value"),-1);
        send0(s,roots[5],"value");assert(s->error==3);reset_error(s);
        send0(s,roots[5],"value");assert(s->error==3);reset_error(s);
        rt_define(s,method(s,"Counter#value"),method(s,"Counter#value"));
        assert(send0(s,roots[5],"value")==rt_box(5));
        rt_visibility(s,method(s,"Counter#value"),1);
        send0(s,roots[5],"value");assert(s->error==3);reset_error(s);
        rt_visibility(s,method(s,"Counter#value"),0);
        assert(send0(s,roots[5],"value")==rt_box(5));
        /* Private implicit/self sends work; a separate receiver is public. */
        assert(send0(s,roots[5],"private_call")==rt_box(12));
        assert(send0(s,roots[5],"self_private_call")==rt_box(12));
        rt_send(s,roots[5],selector("explicit_private_call"),1,&roots[5],1,RT_NIL);
        assert(s->error==3 && !strcmp(s->error_name,"secret"));reset_error(s);
        for(int i=0;i<8;++i)roots[i]=RT_NIL;
        rt_collect(s);assert(s->heap_bytes==baseline && s->live_objects==baseline_objects);
        s->roots=frame.previous;assert(!s->roots && !s->depth && s->receiver==s->entry_receiver);
        printf("{\"native\":%d,\"cache\":%d,\"specialization\":%d,\"lookup_scans\":%llu,\"lookup_hits\":%llu,\"baseline_bytes\":%zu,\"released_cycles\":true}\n",native,cache,options,(unsigned long long)s->lookup_scans,(unsigned long long)s->lookup_hits,baseline);
        rt_destroy(s);
    }
    return 0;
}
