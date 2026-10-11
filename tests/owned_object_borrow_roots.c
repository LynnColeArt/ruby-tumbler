#include <assert.h>
#include <string.h>
#define main borrow_program_main
#include OBJECT_PROGRAM
#undef main
static int method(RTState *s,const char *name){int id=rt_find_method(s,name);assert(id>=0);return id;}
static int selector(const char *name){
    for(int i=0;i<program.classes->selector_count;++i)if(!strcmp(program.classes->selectors[i],name))return i;
    assert(0);return -1;
}
static RTValue invoke(RTState *s,const char *name,int argc,RTValue *args){return rt_invoke(s,method(s,name),argc,args,1);}
static RTValue send0(RTState *s,RTValue object,const char *name){return rt_send(s,object,selector(name),0,NULL,1,RT_NIL);}
static RTValue *items(RTValue value){assert(rt_value_kind(value,RT_ARRAY));return ((RTObject *)value)->as.cells.items;}
static void clear_error(RTState *s){s->error=0;s->error_name=NULL;s->operation_steps=0;}
static int borrowed_alive(RTState *s){
    for(RTRoot *r=s->roots;r;r=r->previous)if(r->count!=RT_ROOT_MASKED)
        for(size_t i=0;i<r->count;++i)if(rt_value_kind(r->values[i],RT_BORROWED_CLOSURE))return 1;
    return 0;
}
struct Hook {int calls,borrowed,cancel;const char *target,*body;RTValue expected_self;};
static RTValue hook(RTState *s,void *context,int argc,const RTValue *args){
    (void)args;assert(argc==0);struct Hook *h=context;
    h->calls++;h->borrowed+=borrowed_alive(s);
    assert(s->receiver==h->expected_self);
    rt_collect(s);
    if(h->target)rt_define(s,method(s,h->target),method(s,h->body));
    if(h->cancel)rt_cancelled=1;
    return rt_box(2);
}
static void intact(RTState *s,RTRoot *frame){assert(s->roots==frame&&!s->depth&&!s->cleanup_depth&&s->receiver==s->entry_receiver);}
int main(void){
    for(int native=0;native<2;++native)for(int borrow=0;borrow<2;++borrow)for(int cache=0;cache<2;++cache){
        RTState *s=rt_create(&program,1,cache);assert(s&&!s->error);
        s->activation_enabled=native?2:0;s->object_borrow_enabled=borrow;s->gc_stress=1;
        size_t baseline=s->heap_bytes,objects=s->live_objects;
        RTValue roots[8];for(int i=0;i<8;++i)roots[i]=RT_NIL;
        RTRoot frame={s->roots,roots,8};s->roots=&frame;
        roots[0]=rt_send(s,rt_class_value(0),selector("new"),0,NULL,1,RT_NIL);
        struct Hook h={.expected_self=s->entry_receiver};
        roots[1]=rt_host_callback_new(s,hook,&h,RT_NIL);
        RTValue args[]={roots[0],rt_box(5),roots[1]};
        uint64_t allocated=s->allocations;
        roots[2]=invoke(s,"BorrowHarness#consume",3,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(17)&&items(roots[2])[1]==s->entry_receiver&&items(roots[2])[2]==s->entry_receiver);
        assert(s->allocations-allocated==(uint64_t)(borrow?1:4));
        assert(h.calls==1&&h.borrowed==borrow);intact(s,&frame);

        rt_define(s,method(s,"BorrowWorker#with"),method(s,"BorrowWorker#keeper"));
        roots[2]=invoke(s,"BorrowHarness#escape",2,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(117));
        roots[3]=items(roots[2])[1];assert(rt_value_kind(roots[3],RT_CLOSURE));
        roots[2]=RT_NIL;rt_collect(s);
        RTValue amount=rt_box(2);
        assert(rt_callback(s,roots[3],1,&amount)==s->entry_receiver&&!s->error);
        RTObject *cell=(RTObject *)((RTObject *)roots[3])->as.cells.items[2];
        assert(cell->kind==RT_CELL&&cell->as.cells.items[0]==rt_box(126));
        roots[2]=invoke(s,"BorrowHarness#shared",2,args);
        roots[4]=items(roots[2])[0];roots[3]=items(roots[2])[1];
        assert(((RTObject *)roots[4])->as.cells.items[2]==((RTObject *)roots[3])->as.cells.items[2]);
        roots[2]=RT_NIL;rt_collect(s);
        assert(rt_callback(s,roots[4],1,&amount)==s->entry_receiver);
        assert(rt_callback(s,roots[3],1,&amount)==s->entry_receiver&&!s->error);

        rt_define(s,method(s,"BorrowWorker#with"),method(s,"BorrowWorker#with"));
        h.target="BorrowWorker#with";h.body="BorrowWorker#keeper";h.calls=h.borrowed=0;
        uint64_t borrowed=s->object_borrow_calls,heap=s->object_borrow_fallbacks;
        roots[2]=invoke(s,"BorrowHarness#two_stage",3,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(129));
        assert(s->object_borrow_calls-borrowed==(uint64_t)borrow);
        assert(s->object_borrow_fallbacks-heap==(uint64_t)(borrow?1:2));
        roots[3]=items(roots[2])[1];roots[2]=RT_NIL;rt_collect(s);
        assert(rt_callback(s,roots[3],1,&amount)==s->entry_receiver);
        cell=(RTObject *)((RTObject *)roots[3])->as.cells.items[2];assert(cell->as.cells.items[0]==rt_box(138));

        rt_define(s,method(s,"BorrowWorker#with"),method(s,"BorrowWorker#with"));
        borrowed=s->object_borrow_calls;
        roots[2]=invoke(s,"BorrowHarness#argument_change",3,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(114)&&s->object_borrow_calls==borrowed);
        roots[3]=items(roots[2])[1];roots[2]=RT_NIL;rt_collect(s);
        assert(rt_callback(s,roots[3],1,&amount)==s->entry_receiver);

        send0(s,roots[0],"drop");h.expected_self=roots[0];h.target="BorrowWorker#with_hook";h.body="BorrowWorker#keeping_hook";h.calls=h.borrowed=0;
        roots[2]=invoke(s,"BorrowHarness#during",3,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(117)&&items(roots[2])[1]==RT_NIL);
        assert(h.calls==1&&h.borrowed==borrow);intact(s,&frame);
        h.target=NULL;roots[2]=invoke(s,"BorrowHarness#during",3,args);
        roots[3]=items(roots[2])[1];assert(rt_value_kind(roots[3],RT_CLOSURE));
        roots[2]=RT_NIL;rt_collect(s);assert(rt_callback(s,roots[3],1,&amount)==s->entry_receiver);

        /* The iterator's lexical yield must not leak a borrowed outer block. */
        borrowed=s->object_borrow_calls;
        roots[2]=invoke(s,"BorrowHarness#through_iterator",2,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(117)&&s->object_borrow_calls==borrowed);
        roots[3]=items(roots[2])[1];roots[2]=RT_NIL;rt_collect(s);
        assert(rt_callback(s,roots[3],1,&amount)==s->entry_receiver&&!s->error);

        roots[5]=rt_send(s,rt_class_value(1),selector("new"),0,NULL,1,RT_NIL);
        h.expected_self=s->entry_receiver;h.calls=h.borrowed=0;
        args[0]=roots[5];roots[2]=invoke(s,"BorrowHarness#consume",3,args);
        assert(!s->error&&items(roots[2])[0]==rt_box(19)&&h.borrowed==borrow);
        rt_visibility(s,method(s,"BorrowDerived#with"),1);
        invoke(s,"BorrowHarness#consume",3,args);assert(s->error==3&&!strcmp(s->error_name,"with"));clear_error(s);intact(s,&frame);
        rt_visibility(s,method(s,"BorrowDerived#with"),0);
        rt_define(s,method(s,"BorrowDerived#with"),-1);
        rt_define(s,method(s,"BorrowWorker#with"),method(s,"BorrowWorker#with"));
        roots[2]=invoke(s,"BorrowHarness#consume",3,args);assert(!s->error&&items(roots[2])[0]==rt_box(17));
        rt_define(s,method(s,"BorrowWorker#with"),method(s,"BorrowWorker#wrong_arity"));
        invoke(s,"BorrowHarness#consume",3,args);assert(s->error==2);clear_error(s);intact(s,&frame);
        rt_define(s,method(s,"BorrowWorker#with"),method(s,"BorrowWorker#with"));

        RTValue ephemeral[]={rt_box(5),roots[1]};
        assert(invoke(s,"BorrowHarness#ephemeral",2,ephemeral)==rt_box(17)&&!s->error);
        roots[6]=rt_string_new(s,(const unsigned char *)"",0,0);
        roots[7]=rt_string_new(s,(const unsigned char *)"abc",3,0);
        RTValue write_args[]={roots[6],roots[7]};allocated=s->allocations;
        assert(invoke(s,"BorrowHarness#write",2,write_args)==rt_box(6)&&!s->error);
        RTObject *output=(RTObject *)roots[6];
        assert(output->length==6&&!memcmp(output->as.string.bytes,"abcabc",6));
        assert(s->allocations-allocated==(uint64_t)(borrow?0:2));
        write_args[1]=roots[6];
        assert(invoke(s,"BorrowHarness#write",2,write_args)==rt_box(0)&&!s->error&&output->length==0);
        args[0]=roots[0];h.cancel=1;
        invoke(s,"BorrowHarness#cleanup",3,args);assert(s->error==8);rt_cancelled=0;clear_error(s);
        assert(send0(s,roots[0],"kept")==RT_NIL);intact(s,&frame);
        h.cancel=0;
        for(int budget=0;budget<40;++budget){
            s->operation_steps=UINT64_C(100000000)-(uint64_t)budget;
            roots[2]=invoke(s,"BorrowHarness#consume",3,args);
            assert(!s->error||s->error==4);clear_error(s);intact(s,&frame);
        }
        for(int i=0;i<8;++i)roots[i]=RT_NIL;
        rt_collect(s);assert(s->heap_bytes==baseline&&s->live_objects==objects);
        s->roots=frame.previous;assert(!s->roots);
        printf("{\"native\":%d,\"borrow\":%d,\"cache\":%d,\"borrowed_entries\":%llu,\"heap_entries\":%llu,\"baseline_bytes\":%zu,\"retained_cells_and_self\":true,\"restored_roots\":true}\n",native,borrow,cache,(unsigned long long)s->object_borrow_calls,(unsigned long long)s->object_borrow_fallbacks,baseline);
        rt_destroy(s);
    }
    return 0;
}
