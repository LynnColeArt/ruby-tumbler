/* Buffered Rack input/error objects. Their data and position are heap-owned:
 * retaining an input across requests is safe. Socket ownership stays in C. */
RTValue rt_io_new(RTState *s,int errors,RTValue bytes){
    if(!rt_kind(bytes,RT_STRING)){rt_fail(s,1,NULL);return RT_NIL;}
    RTRoot root={s->roots,&bytes,1};s->roots=&root;
    RTObject *o=rt_allocate(s,RT_IO,3*sizeof(RTValue));s->roots=root.previous;
    if(!o)return RT_NIL;
    o->interned=!!errors;o->length=o->as.cells.capacity=3;o->as.cells.items=(RTValue *)(o+1);
    o->as.cells.items[0]=bytes;o->as.cells.items[1]=rt_box(0);o->as.cells.items[2]=RT_FALSE;
    return (RTValue)o;
}
static RTValue rt_io_read(RTState *s,RTObject *o,int argc,const RTValue *args,int line){
    if(o->as.cells.items[2]==RT_TRUE){rt_fail(s,13,NULL);return RT_NIL;}
    if(argc>(line?0:2)){rt_fail(s,2,NULL);return RT_NIL;}
    RTObject *data=rt_object_value(o->as.cells.items[0]);
    size_t pos=(size_t)rt_unbox(o->as.cells.items[1]),n=data->length-pos;
    int bounded=!line && argc && args[0]!=RT_NIL;
    int positive=0;
    if(bounded){
        RTNumber number;if(!rt_number(s,args[0],&number))return RT_NIL;
        if(number.length>2){rt_fail(s,10,NULL);return RT_NIL;}
        uint64_t length=number.length?number.limbs[0]:0;
        if(number.length==2)length|=(uint64_t)number.limbs[1]<<32;
        if(length>(uint64_t)LONG_MAX+(number.sign<0)){rt_fail(s,10,NULL);return RT_NIL;}
        if(number.sign<0){rt_fail(s,2,NULL);return RT_NIL;}
        positive=length>0;if(length<n)n=(size_t)length;
    }
    if(argc==2 && !rt_kind(args[1],RT_STRING)){rt_fail(s,1,NULL);return RT_NIL;}
    if(line){unsigned char *end=memchr(data->as.string.bytes+pos,'\n',n);if(end)n=(size_t)(end-data->as.string.bytes-pos)+1;}
    if(!n && argc<2 && (line || (bounded && positive)))return RT_NIL;
    RTValue result;
    if(argc==2){rt_replace(s,args[1],data->as.string.bytes+pos,n);result=args[1];}
    else result=rt_string_new(s,data->as.string.bytes+pos,n,0);
    if(!s->error)o->as.cells.items[1]=rt_box((int64_t)(pos+n));
    if(!n && (line || (bounded && positive)))return RT_NIL;
    return result;
}
static RTValue rt_io_send(RTState *s,RTValue value,const char *name,int argc,const RTValue *args,RTValue block){
    RTObject *o=rt_object_value(value);
    if(!strcmp(name,"equal?"))return rt_builtin(s,RT_B_IDENTITY,value,argc,args);
    if(!o->interned){
        if(!strcmp(name,"read"))return rt_io_read(s,o,argc,args,0);
        if(!strcmp(name,"gets"))return rt_io_read(s,o,argc,args,1);
        if(!strcmp(name,"rewind") || !strcmp(name,"close")){
            if(argc){rt_fail(s,2,NULL);return RT_NIL;}
            if(!strcmp(name,"close")){o->as.cells.items[2]=RT_TRUE;return RT_NIL;}
            if(o->as.cells.items[2]==RT_TRUE){rt_fail(s,13,NULL);return RT_NIL;}
            o->as.cells.items[1]=rt_box(0);return rt_box(0);
        }
        if(!strcmp(name,"each")){
            if(argc){rt_fail(s,2,NULL);return RT_NIL;}
            if(block==RT_NIL){rt_fail(s,9,NULL);return RT_NIL;}
            RTValue line=RT_NIL;RTRoot root={s->roots,&line,1};s->roots=&root;
            while(!s->error){
                if(rt_cancelled && !s->cleanup_depth){rt_fail(s,8,NULL);break;}
                if(++s->operation_steps>UINT64_C(100000000)){rt_fail(s,4,NULL);break;}
                line=rt_io_read(s,o,0,NULL,1);if(line==RT_NIL || s->error)break;
                rt_callback(s,block,1,&line);
            }
            s->roots=root.previous;return value;
        }
    }else{
        if(!strcmp(name,"flush")){if(argc)rt_fail(s,2,NULL);return RT_NIL;}
        if(!strcmp(name,"write") || !strcmp(name,"puts")){
            if(argc!=1){rt_fail(s,2,NULL);return RT_NIL;}
            RTValue text=args[0];RTRoot root={s->roots,&text,1};s->roots=&root;
            if(!strcmp(name,"puts")){
                int selector=rt_selector(s,"to_s");
                if(selector<0)rt_fail(s,9,NULL);else text=rt_send(s,text,selector,0,NULL,1,RT_NIL);
            }
            if(!s->error && !rt_kind(text,RT_STRING))rt_fail(s,1,NULL);
            size_t n=s->error?0:rt_object_value(text)->length;
            if(!s->error)rt_string_push(s,o->as.cells.items[0],text);
            if(!s->error && !strcmp(name,"puts") && (!n || rt_object_value(text)->as.string.bytes[n-1]!='\n')){
                text=rt_string_new(s,(const unsigned char *)"\n",1,0);
                if(!s->error)rt_string_push(s,o->as.cells.items[0],text);
            }
            s->roots=root.previous;return !strcmp(name,"write")?rt_box((int64_t)n):RT_NIL;
        }
    }
    rt_fail(s,3,name);return RT_NIL;
}
