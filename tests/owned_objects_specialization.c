/* Included by the receiver/root probe. Compare accepted and rejected candidates
 * against the same native activation, including exact logical work and errors. */
typedef struct {
    int error,kind;
    RTValue immediate;
    char name[32],bytes[128];
    uint64_t steps,instructions,calls,activations,allocations,collections;
#ifdef TUMBLER_PROFILE
    uint64_t opcodes[RT_OP_COUNT];
#endif
} LeafObservation;
static LeafObservation leaf_observation(int scenario,int options){
    RTState *s=rt_create(&program,1,1);assert(s&&!s->error);
    s->object_leaves_enabled=options&1;s->object_primitives_enabled=options>>1;
    s->gc_stress=1;
    RTValue value=rt_box(5),amount=rt_box(4);
    const char *name="nested_math";int argc=1;
    if(scenario==1 || scenario==2)value=rt_box(RT_MAX_INT);
    if(scenario==1){name="roundtrip";amount=rt_box(1);}
    if(scenario==2)amount=rt_box(RT_MAX_INT);
    if(scenario==3 || scenario==15){
        s->retained[1]=rt_string_new(s,(const unsigned char *)"held",4,0);
        value=s->retained[1];
    }
    if(scenario==4){
        s->retained[1]=rt_send(s,rt_class_value(0),selector("new"),1,&value,1,RT_NIL);
        value=s->retained[1];
    }
    if(scenario==14)value=RT_NIL;
    s->retained[0]=rt_send(s,rt_class_value(0),selector("new"),1,&value,1,RT_NIL);
    assert(!s->error);
    if(scenario>=3 && scenario<=6){name="alternate";argc=0;}
    if(scenario==5)rt_core_change(s,RT_ADD,1,0);
    if(scenario==6)rt_core_change(s,RT_ADD,0,1);
    if(scenario==7)rt_core_change(s,RT_MUL,0,1);
    if(scenario>=8 && scenario<=10){
        name="value";argc=0;
        const char *body=scenario==8?"Counter#alternate":scenario==9?"Counter#closure":"Counter#add";
        rt_define(s,method(s,"Counter#value"),method(s,body));
    }
    if(scenario==11)s->depth=128;
    if(scenario==12 || scenario==13)rt_cancelled=1;
    if(scenario==13)s->cleanup_depth=1;
    if(scenario==14 || scenario==15){name="value";argc=0;}
    s->operation_steps=scenario>=16?UINT64_C(100000000)-(scenario-16):0;
    s->instructions=s->generic_calls=s->native_activations=s->allocations=s->collections=0;
    s->object_leaf_calls=s->object_leaf_fallbacks=s->object_primitive_calls=0;
#ifdef TUMBLER_PROFILE
    memset(s->opcode_counts,0,sizeof(s->opcode_counts));
#endif
    RTValue result=rt_send(s,s->retained[0],selector(name),argc,&amount,1,RT_NIL);
    rt_cancelled=0;
    LeafObservation out={0};
    out.error=s->error;out.steps=s->operation_steps;out.instructions=s->instructions;
    out.calls=s->generic_calls;out.activations=s->native_activations;
    out.allocations=s->allocations;out.collections=s->collections;
#ifdef TUMBLER_PROFILE
    memcpy(out.opcodes,s->opcode_counts,sizeof(out.opcodes));
#endif
    if(s->error_name)snprintf(out.name,sizeof(out.name),"%s",s->error_name);
    assert(!s->roots && s->receiver==s->entry_receiver);
    assert(s->depth==(scenario==11?128:0) && s->cleanup_depth==(scenario==13?1:0));
    if(scenario==15)assert(result==value); /* arbitrary heap return identity */
    if(!s->error){
        if(rt_small(result) || result==RT_NIL || result==RT_TRUE || result==RT_FALSE)out.immediate=result;
        else{
            out.kind=rt_object_value(result)->kind;
            if(out.kind==RT_BIGINT){
                RTObject *o=rt_object_value(result);
                assert(o->length*sizeof(uint32_t)+sizeof(int)<sizeof(out.bytes));
                memcpy(out.bytes,&o->as.bigint.sign,sizeof(int));
                memcpy(out.bytes+sizeof(int),o->as.bigint.limbs,o->length*sizeof(uint32_t));
            }else if(out.kind==RT_STRING){
                RTObject *o=rt_object_value(result);assert(o->length<sizeof(out.bytes));
                memcpy(out.bytes,o->as.string.bytes,o->length);
            }
        }
    }
    if(options&1){
        if(scenario==0 || scenario==13 || scenario==14 || scenario==15)
            assert(s->object_leaf_calls>0);
        if(scenario==1 || scenario==2 || scenario==3 || scenario==4 || scenario==5 || scenario==6 || scenario==7)
            assert(s->object_leaf_fallbacks>0);
    }
    rt_destroy(s);return out;
}
static void specialization_contracts(void){
    unsigned comparisons=0;
    for(int scenario=0;scenario<32;++scenario){
        LeafObservation control=leaf_observation(scenario,0);
        for(int options=1;options<4;++options){
            LeafObservation candidate=leaf_observation(scenario,options);
            assert(!memcmp(&control,&candidate,sizeof(control)));++comparisons;
        }
    }
    printf("{\"specialization_contracts\":%u,\"logical_work_matches\":true,\"guard_fallback_matches\":true,\"opcode_profile_matches\":true}\n",comparisons);
}
