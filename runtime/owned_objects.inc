/* Instance payloads are fixed, inline, nonmoving arrays. The kind-specific
 * interned field stores the class ID; String interning alone uses it as a flag.
 * No object header growth is needed. All ivar slots start with Ruby nil. */
RTValue rt_instance_new(RTState *s,int klass){
    const RTClasses *c=s->program->classes;
    if(!c || klass<0 || klass>=c->count){rt_fail(s,9,NULL);return RT_NIL;}
    RTObject *o=rt_allocate(s,RT_INSTANCE,(size_t)c->ivar_count*sizeof(RTValue));
    if(!o)return RT_NIL;
    o->interned=(unsigned)klass;o->length=o->as.cells.capacity=(size_t)c->ivar_count;
    o->as.cells.items=(RTValue *)(o+1);
    for(size_t i=0;i<o->length;++i)o->as.cells.items[i]=RT_NIL;
    return (RTValue)o;
}
RTValue rt_ivar_get(RTState *s,int id){
    if(!rt_kind(s->receiver,RT_INSTANCE) || id<0 || (size_t)id>=rt_object_value(s->receiver)->length){rt_fail(s,9,NULL);return RT_NIL;}
    return rt_object_value(s->receiver)->as.cells.items[id];
}
RTValue rt_ivar_set(RTState *s,int id,RTValue value){
    if(!rt_kind(s->receiver,RT_INSTANCE) || id<0 || (size_t)id>=rt_object_value(s->receiver)->length){rt_fail(s,9,NULL);return RT_NIL;}
    RTObject *o=rt_object_value(s->receiver);
    if(o->frozen){rt_fail(s,5,NULL);return RT_NIL;}
    o->as.cells.items[id]=value;return value;
}
static int rt_object_lookup(RTState *s,int klass,int selector){
    const RTClasses *c=s->program->classes;
    RTLookup *cache=s->lookups?&s->lookups[(size_t)klass*c->selector_count+selector]:NULL;
    if(s->cache_enabled && cache->revision==s->revision){s->lookup_hits++;return cache->method;}
    s->lookup_scans++;
    int method=-1;
    for(int owner=klass;owner>=0;owner=c->parents[owner]){
        int candidate=c->bindings[(size_t)owner*c->selector_count+selector];
        /* Removal reveals ancestors. A private override still shadows them. */
        if(candidate>=0 && s->bodies[candidate]>=0){method=candidate;break;}
    }
    if(s->cache_enabled){cache->method=method;cache->revision=s->revision;}
    return method;
}
/* Adapter query, not a partial implementation of Ruby respond_to?. */
int rt_selector(RTState *s,const char *name){
    const RTClasses *c=s->program->classes;
    if(c)for(int i=0;i<c->selector_count;++i)if(!strcmp(c->selectors[i],name))return i;
    return -1;
}
int rt_host_responds(RTState *s,RTValue value,int selector){
    const RTClasses *c=s->program->classes;
    if(!c || selector<0 || selector>=c->selector_count)return 0;
    if(rt_kind(value,RT_INSTANCE)){
        int m=rt_object_lookup(s,(int)rt_object_value(value)->interned,selector);
        return m>=0 && !s->visibility[m];
    }
    return rt_kind(value,RT_ARRAY) && !strcmp(s->program->classes->selectors[selector],"each");
}
/* Resolve once after argument evaluation. GC cannot replace methods; the chosen
 * body remains fixed through promotion and entry. Public/arity checks remain
 * ordinary invocation checks. Unknown/core receivers get a heap closure. */
RTValue rt_borrowed_send(RTState *s,const RTInstruction *code,RTValue receiver,RTValue **bindings,const RTValue *args,RTValue block){
    if(s->error)return RT_NIL;
    RTValue roots[19]={s->receiver,receiver,block};
    for(int i=0;i<code->argc;++i)roots[i+3]=args[i];
    RTRoot frame={s->roots,roots,(size_t)code->argc+3};s->roots=&frame;
    int method=-1;
    if(rt_kind(receiver,RT_INSTANCE))method=rt_object_lookup(s,(int)rt_object_value(receiver)->interned,code->id);
    const RTBorrowSite *site=&s->program->borrow_sites[code->a];
    int borrowed=s->object_borrow_enabled && method>=0 && (site->bodies & (UINT64_C(1)<<s->bodies[method]));
    if(borrowed)s->object_borrow_calls++;else s->object_borrow_fallbacks++;
    RTValue result=rt_borrowed_dispatch(s,code,bindings,args,block,borrowed,receiver,method,1);
    s->receiver=roots[0];s->roots=frame.previous;return result;
}
RTValue rt_send(RTState *s,RTValue receiver,int selector,int argc,const RTValue *args,int public_call,RTValue block){
    const RTClasses *c=s->program->classes;
    if(s->error)return RT_NIL;
    if(!c || selector<0 || selector>=c->selector_count || argc<0 || argc>16){rt_fail(s,9,NULL);return RT_NIL;}
    const char *name=c->selectors[selector];
    RTValue roots[19]={s->receiver,receiver,block};
    for(int i=0;i<argc;++i)roots[i+3]=args[i];
    RTRoot frame={s->roots,roots,(size_t)argc+3};s->roots=&frame;
    RTValue result=RT_NIL;
    if(rt_is_class(receiver)){
        int klass=(int)(receiver>>4);
        if(klass>=c->count){rt_fail(s,9,NULL);goto done;}
        if(!strcmp(name,"equal?") || !strcmp(name,"==")){
            result=rt_builtin(s,RT_B_IDENTITY,receiver,argc,args);goto done;
        }
        if(!strcmp(name,"frozen?")){
            rt_builtin(s,RT_B_FROZEN,receiver,argc,args);
            if(!s->error)result=RT_FALSE;
            goto done;
        }
        if(!strcmp(name,"freeze")){rt_fail(s,9,NULL);goto done;}
        if(!strcmp(name,"to_s")){
            if(argc)rt_fail(s,2,NULL);
            else result=rt_string_new(s,(const unsigned char *)c->names[klass],strlen(c->names[klass]),0);
            goto done;
        }
        if(strcmp(name,"new")){rt_fail(s,3,name);goto done;}
        result=rt_instance_new(s,klass);roots[1]=result;
        if(s->error)goto done;
        int initialize=-1;
        for(int i=0;i<c->selector_count;++i)if(!strcmp(c->selectors[i],"initialize")){initialize=i;break;}
        int method=initialize<0?-1:rt_object_lookup(s,klass,initialize);
        if(method<0){if(argc)rt_fail(s,2,NULL);goto done;}
        s->receiver=result;
        rt_invoke_block(s,method,argc,args,0,block);
        goto done;
    }
    if(rt_kind(receiver,RT_INSTANCE)){
        int method=rt_object_lookup(s,(int)rt_object_value(receiver)->interned,selector);
        if(method>=0){
            s->receiver=receiver;
            if(public_call && s->visibility[method]){rt_fail(s,3,name);goto done;}
            result=rt_invoke_block(s,method,argc,args,0,block);goto done;
        }
    }
    if(rt_kind(receiver,RT_IO)){
        roots[2]=rt_promote_block(s,block);
        if(!s->error)result=rt_io_send(s,receiver,name,argc,args,roots[2]);
        goto done;
    }
    /* Core operations are reached only after instance lookup. This preserves
     * compiled overrides, including equal?/freeze and arithmetic operators. */
    if(!strcmp(name,"call") && (rt_kind(receiver,RT_CLOSURE) || rt_kind(receiver,RT_CALLBACK) || rt_kind(receiver,RT_HOST_CALLBACK))){result=rt_callback(s,receiver,argc,args);goto done;}
    if(!strcmp(name,"each") && rt_kind(receiver,RT_ARRAY)){
        if(argc){rt_fail(s,2,NULL);goto done;}
        if(s->core_private[RT_ARRAY_EACH]){rt_fail(s,3,name);goto done;}
        if(s->core_modes[RT_ARRAY_EACH] || block==RT_NIL){rt_fail(s,9,NULL);goto done;}
        RTObject *o=rt_object_value(receiver);
        for(size_t i=0;i<o->length && !s->error;++i){
            if(rt_cancelled && !s->cleanup_depth){rt_fail(s,8,NULL);break;}
            if(++s->operation_steps>UINT64_C(100000000)){rt_fail(s,4,NULL);break;}
            RTValue item=o->as.cells.items[i];
            rt_callback(s,block,1,&item);
        }
        result=receiver;goto done;
    }
    static const char *operators[]={"+","-","*","<","<=",">",">=","=="};
    for(int i=0;i<8;++i)if(!strcmp(name,operators[i])){
        if(argc!=1)rt_fail(s,2,NULL);
        else if(i==RT_EQ && rt_kind(receiver,RT_INSTANCE))result=receiver==args[0]?RT_TRUE:RT_FALSE;
        else result=rt_operator(s,i,receiver,args[0]);
        goto done;
    }
    if(!strcmp(name,"bytesize")){
        if(!rt_kind(receiver,RT_STRING) || s->core_private[RT_STRING_SIZE])rt_fail(s,3,name);
        else if(argc)rt_fail(s,2,NULL);
        else result=rt_box((int64_t)rt_object_value(receiver)->length+s->core_modes[RT_STRING_SIZE]);
        goto done;
    }
    static const char *builtins[]={"[]","[]=","<<","size","length","keys","clear","equal?","freeze","frozen?","to_s"};
    for(int i=0;i<11;++i)if(!strcmp(name,builtins[i])){result=rt_builtin(s,i,receiver,argc,args);goto done;}
    rt_fail(s,3,name);
done:
    s->receiver=roots[0];s->roots=frame.previous;return result;
}

/* Accept pure candidates only after guards; failures have not advanced the
 * logical activation. Preserve each original instruction's poll/work charge.
 * There are no calls, allocations, handlers, or writes inside these bodies. */
int rt_object_leaf_steps(RTState *s,int count,const int *opcodes){
    (void)opcodes;
    if(s->depth>=128){rt_fail(s,7,NULL);return 0;}
    s->generic_calls++;s->native_activations++;
    for(int i=0;i<count;++i){
        if(!s->cleanup_depth && rt_cancelled && !s->error)rt_fail(s,8,NULL);
        if(++s->operation_steps>UINT64_C(100000000) && !s->error)rt_fail(s,4,NULL);
        if(s->error)return 0;
        s->instructions++;
#ifdef TUMBLER_PROFILE
        s->opcode_counts[opcodes[i]]++;
#endif
    }
    return 1;
}
