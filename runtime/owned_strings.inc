/* String capacity includes the terminating byte. Growth retains spare capacity;
 * clear preserves it, while replacement installs an exact-sized byte buffer. */
static int rt_string_reserve(RTState *s, RTObject *o, size_t need) {
    if (need <= o->as.string.capacity) return 1;
    size_t cap=o->as.string.capacity;
    cap=cap > SIZE_MAX/2 ? need : cap*2;
    if(cap<32)cap=32;
    if(cap<need)cap=need;
    int packed=o->as.string.bytes==(unsigned char *)(o+1);
    size_t extra=packed?cap:cap-o->as.string.capacity;
    if(extra>SIZE_MAX-o->size){rt_fail(s,6,NULL);return 0;}
    /* Append callers publish owners and fragments before this safepoint. */
    if(s->gc_stress || extra>s->threshold || s->heap_bytes>s->threshold-extra)rt_collect(s);
    unsigned char *next=packed?malloc(cap):realloc(o->as.string.bytes,cap);
    if(!next){rt_fail(s,6,NULL);return 0;}
    if(packed){memcpy(next,o->as.string.bytes,o->length+1);s->string_spills++;}
    s->string_buffer_allocations++;
    o->as.string.bytes=next;o->as.string.capacity=cap;o->size+=extra;
    s->heap_bytes+=extra;s->string_growths++;
    if(s->heap_bytes>s->peak_heap_bytes)s->peak_heap_bytes=s->heap_bytes;
    return 1;
}

RTValue rt_string_append_parts(RTState *s, RTValue destination, int count, const RTValue *parts) {
    if(!rt_kind(destination,RT_STRING)){rt_fail(s,1,NULL);return RT_NIL;}
    if(count<0 || count>64){rt_fail(s,9,NULL);return RT_NIL;}
    RTValue values[65];values[0]=destination;
    size_t length=0;int aliased=0;
    for(int i=0;i<count;++i){
        if(!rt_kind(parts[i],RT_STRING)){rt_fail(s,1,NULL);return RT_NIL;}
        size_t size=rt_object_value(parts[i])->length;
        if(size>SIZE_MAX-length-1){rt_fail(s,2,NULL);return RT_NIL;}
        length+=size;values[i+1]=parts[i];aliased|=parts[i]==destination;
    }
    RTObject *o=rt_object_value(destination);
    if(o->frozen){rt_fail(s,5,NULL);return RT_NIL;}
    if(length>SIZE_MAX-o->length-1){rt_fail(s,2,NULL);return RT_NIL;}
    RTRoot root={s->roots,values,(size_t)count+1};s->roots=&root;
    /* Multi-fragment C callers get one snapshot if their destination is also
     * a source. Single-fragment self-append needs no temporary owned object. */
    if(aliased && count>1){
        RTValue snapshot=rt_string_new(s,o->as.string.bytes,o->length,0);
        if(s->error)goto done;
        for(int i=1;i<=count;++i)if(values[i]==destination)values[i]=snapshot;
    }
    size_t old=o->length;
    if(rt_string_reserve(s,o,old+length+1)){
        size_t offset=old;
        for(int i=1;i<=count;++i){
            RTObject *part=rt_object_value(values[i]);
            size_t size=values[i]==destination?old:part->length;
            memcpy(o->as.string.bytes+offset,part->as.string.bytes,size);offset+=size;
        }
        o->length=offset;o->as.string.bytes[offset]=0;s->bytes_written+=length;
    }
done:
    s->roots=root.previous;return s->error?RT_NIL:destination;
}

RTValue rt_string_push(RTState *s, RTValue destination, RTValue value) {
    if(!rt_kind(destination,RT_STRING)){rt_fail(s,1,NULL);return RT_NIL;}
    if(rt_kind(value,RT_STRING))return rt_string_append_parts(s,destination,1,&value);
    if(!rt_numeric(value)){rt_fail(s,1,NULL);return RT_NIL;}
    /* The bounded runtime's Strings have UTF-8 byte semantics. Integer append
     * encodes one codepoint; other encodings and coercion hooks remain absent. */
    int64_t code=0;
    if(!rt_small(value) || (code=rt_unbox(value))<0 || code>0x10ffff || (code>=0xd800 && code<=0xdfff)){rt_fail(s,10,NULL);return RT_NIL;}
    RTObject *o=rt_object_value(destination);
    if(o->frozen){rt_fail(s,5,NULL);return RT_NIL;}
    unsigned char bytes[4];size_t size;
    if(code<0x80){size=1;bytes[0]=(unsigned char)code;}
    else if(code<0x800){size=2;bytes[0]=0xc0|(code>>6);bytes[1]=0x80|(code&63);}
    else if(code<0x10000){size=3;bytes[0]=0xe0|(code>>12);bytes[1]=0x80|((code>>6)&63);bytes[2]=0x80|(code&63);}
    else{size=4;bytes[0]=0xf0|(code>>18);bytes[1]=0x80|((code>>12)&63);bytes[2]=0x80|((code>>6)&63);bytes[3]=0x80|(code&63);}
    if(size>SIZE_MAX-o->length-1){rt_fail(s,2,NULL);return RT_NIL;}
    RTValue values[]={destination,value};RTRoot root={s->roots,values,2};s->roots=&root;
    if(rt_string_reserve(s,o,o->length+size+1)){
        memcpy(o->as.string.bytes+o->length,bytes,size);o->length+=size;o->as.string.bytes[o->length]=0;s->bytes_written+=size;
    }
    s->roots=root.previous;return s->error?RT_NIL:destination;
}
