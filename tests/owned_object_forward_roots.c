#include <assert.h>
#include <string.h>
#define main forward_program_main
#include OBJECT_PROGRAM
#undef main
static int method(RTState *s,const char *name){int id=rt_find_method(s,name);assert(id>=0);return id;}
static int selector(const char *name){for(int i=0;i<program.classes->selector_count;++i)if(!strcmp(program.classes->selectors[i],name))return i;assert(0);return -1;}
static RTValue invoke(RTState *s,const char *name,int argc,RTValue *args){return rt_invoke(s,method(s,name),argc,args,1);}
static RTValue send0(RTState *s,RTValue object,const char *name){return rt_send(s,object,selector(name),0,NULL,1,RT_NIL);}
static RTValue *items(RTValue value){assert(rt_value_kind(value,RT_ARRAY));return ((RTObject *)value)->as.cells.items;}
static void clear_error(RTState *s){s->error=0;s->error_name=NULL;s->operation_steps=0;}
static int borrowed_alive(RTState *s){
    for(RTRoot *r=s->roots;r;r=r->previous)if(r->count!=RT_ROOT_MASKED)
        for(size_t i=0;i<r->count;++i)if(rt_value_kind(r->values[i],RT_BORROWED_CLOSURE))return 1;
    return 0;
}
struct Hook {int calls,borrowed,cancel,drop;const char *target,*body;RTValue worker,expected_self;};
static RTValue hook(RTState *s,void *context,int argc,const RTValue *args){
    (void)args;assert(argc==0);struct Hook *h=context;
    h->calls++;h->borrowed+=borrowed_alive(s);assert(s->receiver==h->expected_self);
    if(h->drop)send0(s,h->worker,"drop");
    rt_collect(s);
    if(h->target)rt_define(s,method(s,h->target),method(s,h->body));
    if(h->cancel)rt_cancelled=1;
    return rt_box(2);
}
static void intact(RTState *s,RTRoot *frame){assert(s->roots==frame&&!s->depth&&!s->cleanup_depth&&s->receiver==s->entry_receiver);}
static void retained(RTState *s,RTValue closure,int64_t expected){
    assert(rt_value_kind(closure,RT_CLOSURE));
    RTObject *o=(RTObject *)closure;
    assert(o->as.cells.items[o->length-1]==s->entry_receiver);
    RTValue amount=rt_box(2);assert(rt_callback(s,closure,1,&amount)==s->entry_receiver&&!s->error);
    RTObject *cell=(RTObject *)o->as.cells.items[2];assert(cell->kind==RT_CELL&&cell->as.cells.items[0]==rt_box(expected));
}
int main(void){
    for(int native=0;native<2;++native)for(int borrow=0;borrow<2;++borrow)for(int cache=0;cache<2;++cache){
        RTState *s=rt_create(&program,1,cache);assert(s&&!s->error);
        s->activation_enabled=native?2:0;s->object_borrow_enabled=borrow;s->gc_stress=1;
        size_t baseline=s->heap_bytes,objects=s->live_objects;
        RTValue roots[8];for(int i=0;i<8;++i)roots[i]=RT_NIL;
        RTRoot frame={s->roots,roots,8};s->roots=&frame;
        roots[0]=rt_send(s,rt_class_value(0),selector("new"),0,NULL,1,RT_NIL);
        struct Hook h={.worker=roots[0],.expected_self=roots[0]};
        roots[1]=rt_host_callback_new(s,hook,&h,roots[0]);
        RTValue args[]={roots[0],rt_box(5),roots[1]};
        uint64_t allocated=s->allocations,promotions=s->object_borrow_promotions;
        roots[2]=invoke(s,"ForwardHarness#chain",3,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(117)&&items(roots[2])[1]==RT_NIL&&items(roots[2])[2]==s->entry_receiver);
        assert(s->allocations-allocated==(uint64_t)(borrow?1:3)&&s->object_borrow_promotions==promotions);
        assert(h.calls==1&&h.borrowed==borrow);intact(s,&frame);

        /* A callback runs after the outer proof was selected, then changes the
         * deepest implementation. Heap ownership must precede its first write. */
        h.target="ForwardWorker#leaf";h.body="ForwardWorker#retaining";h.calls=h.borrowed=0;
        allocated=s->allocations;promotions=s->object_borrow_promotions;
        roots[2]=invoke(s,"ForwardHarness#chain",3,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(117)&&h.borrowed==borrow);
        assert(s->allocations-allocated==4&&s->object_borrow_promotions-promotions==(uint64_t)borrow);
        roots[3]=items(roots[2])[1];roots[2]=RT_NIL;rt_collect(s);retained(s,roots[3],126);intact(s,&frame);

        /* Two later unknown entries materialize distinct Proc identities. The first yield
         * already mutated the same binding before promotion; creator writes
         * after the last yield must remain shared after creator exit. */
        send0(s,roots[0],"drop");rt_define(s,method(s,"ForwardWorker#leaf"),method(s,"ForwardWorker#leaf"));
        h.body="ForwardWorker#observing";
        allocated=s->allocations;promotions=s->object_borrow_promotions;
        roots[2]=invoke(s,"ForwardHarness#repeated",3,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(144)&&items(roots[2])[2]==RT_FALSE);
        assert(s->allocations-allocated==5&&s->object_borrow_promotions-promotions==(uint64_t)borrow);
        roots[3]=items(roots[2])[1];roots[2]=RT_NIL;rt_collect(s);retained(s,roots[3],153);intact(s,&frame);

        /* Drop the application's only heap alias and collect mid-forwarding.
         * The descriptor's cached heap environment itself must stay alive. */
        h.target=NULL;h.drop=1;allocated=s->allocations;promotions=s->object_borrow_promotions;
        roots[2]=invoke(s,"ForwardHarness#repeated",3,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(144)&&items(roots[2])[2]==RT_FALSE);
        assert(s->allocations-allocated==6&&s->object_borrow_promotions-promotions==(uint64_t)borrow);
        roots[3]=items(roots[2])[1];roots[2]=RT_NIL;rt_collect(s);retained(s,roots[3],153);h.drop=0;

        /* An existing explicit Proc carries identity through the same chain. */
        roots[2]=invoke(s,"ForwardHarness#explicit",3,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(44)&&items(roots[2])[1]==RT_TRUE&&items(roots[2])[2]==RT_TRUE);

        rt_define(s,method(s,"ForwardWorker#leaf"),method(s,"ForwardWorker#leaf"));
        h.target="ForwardWorker#leaf";h.body="ForwardWorker#retaining";
        roots[2]=invoke(s,"ForwardHarness#argument",3,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(114));
        roots[3]=items(roots[2])[1];roots[2]=RT_NIL;rt_collect(s);retained(s,roots[3],123);

        /* An already boxed capture must be reused, never wrapped/copied. */
        roots[2]=invoke(s,"ForwardHarness#shared",3,args);
        roots[4]=items(roots[2])[0];roots[3]=items(roots[2])[1];
        assert(((RTObject *)roots[4])->as.cells.items[2]==((RTObject *)roots[3])->as.cells.items[2]);
        roots[2]=RT_NIL;rt_collect(s);retained(s,roots[3],126);
        RTValue amount=rt_box(2);assert(rt_callback(s,roots[4],1,&amount)==s->entry_receiver&&!s->error);
        RTObject *cell=(RTObject *)((RTObject *)roots[3])->as.cells.items[2];assert(cell->as.cells.items[0]==rt_box(128));

        h.target=NULL;rt_define(s,method(s,"ForwardWorker#leaf"),method(s,"ForwardWorker#leaf"));
        send0(s,roots[0],"drop");
        RTValue recursive[]={roots[0],rt_box(16)};allocated=s->allocations;
        roots[2]=invoke(s,"ForwardHarness#recursive",2,recursive);
        assert(!s->error&&items(roots[2])[0]==rt_box(123)&&s->allocations-allocated==(uint64_t)(borrow?1:3));
        recursive[1]=rt_box(150);invoke(s,"ForwardHarness#recursive",2,recursive);assert(s->error==7);clear_error(s);intact(s,&frame);

        roots[5]=rt_send(s,rt_class_value(2),selector("new"),0,NULL,1,RT_NIL);
        args[0]=roots[5];h.expected_self=roots[5];roots[2]=invoke(s,"ForwardHarness#chain",3,args);
        roots[3]=items(roots[2])[1];roots[2]=RT_NIL;rt_collect(s);retained(s,roots[3],126);
        args[0]=roots[0];h.expected_self=roots[0];
        /* Explicit self.leaf is allowed to call private methods in Ruby;
         * the harness's worker.outer is an ordinary public-only send. */
        rt_visibility(s,method(s,"ForwardWorker#outer"),1);
        promotions=s->object_borrow_promotions;invoke(s,"ForwardHarness#chain",3,args);
        assert(s->error==3&&s->object_borrow_promotions==promotions);clear_error(s);intact(s,&frame);
        rt_visibility(s,method(s,"ForwardWorker#outer"),0);
        rt_define(s,method(s,"ForwardWorker#leaf"),method(s,"ForwardWorker#wrong_arity"));
        invoke(s,"ForwardHarness#chain",3,args);assert(s->error==2);clear_error(s);intact(s,&frame);
        rt_define(s,method(s,"ForwardWorker#leaf"),method(s,"ForwardWorker#leaf"));

        roots[6]=rt_string_new(s,(const unsigned char *)"",0,0);roots[7]=rt_string_new(s,(const unsigned char *)"abc",3,0);
        RTValue output[]={roots[6],roots[7]};allocated=s->allocations;
        assert(invoke(s,"ForwardHarness#write",2,output)==rt_box(6)&&!s->error);
        assert(s->allocations-allocated==(uint64_t)(borrow?0:2));
        assert(!memcmp(((RTObject *)roots[6])->as.string.bytes,"abcabc",6));
        output[1]=roots[6];assert(invoke(s,"ForwardHarness#write",2,output)==rt_box(0)&&!s->error);

        h.cancel=1;invoke(s,"ForwardHarness#chain",3,args);assert(s->error==8);rt_cancelled=0;clear_error(s);intact(s,&frame);h.cancel=0;
        h.target="ForwardWorker#leaf";h.body="ForwardWorker#retaining";
        for(int budget=0;budget<100;++budget){
            rt_define(s,method(s,"ForwardWorker#leaf"),method(s,"ForwardWorker#leaf"));
            s->operation_steps=UINT64_C(100000000)-(uint64_t)budget;
            roots[2]=invoke(s,"ForwardHarness#chain",3,args);
            assert(!s->error||s->error==4);clear_error(s);intact(s,&frame);
        }
        send0(s,roots[0],"drop");send0(s,roots[5],"drop");
        for(int i=0;i<8;++i)roots[i]=RT_NIL;
        rt_collect(s);assert(s->heap_bytes==baseline&&s->live_objects==objects);
        s->roots=frame.previous;assert(!s->roots);
        printf("{\"native\":%d,\"borrow\":%d,\"cache\":%d,\"promotions\":%llu,\"baseline_bytes\":%zu,\"shared_cells_and_identity\":true,\"callback_mutation\":true,\"restored_roots\":true}\n",native,borrow,cache,(unsigned long long)s->object_borrow_promotions,baseline);
        rt_destroy(s);
    }
    return 0;
}
