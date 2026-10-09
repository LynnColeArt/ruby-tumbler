/* Diagnostic transport, outside managed allocation. Breadth-first IDs expose
 * aliases and cycles without recursive serialization. */
typedef struct {RTValue *values;size_t count,capacity;} RTGraphPrint;
static size_t rt_graph_id(RTGraphPrint *g,RTValue v){
    for(size_t i=0;i<g->count;++i)if(g->values[i]==v)return i;
    if(g->count==g->capacity){size_t cap=g->capacity?g->capacity*2:16;RTValue *p=realloc(g->values,cap*sizeof(*p));if(!p){fputs("graph transport out of memory\n",stderr);exit(1);}g->values=p;g->capacity=cap;}
    g->values[g->count]=v;return g->count++;
}
static void rt_graph_leaf(RTState *s,RTValue v){
    if(rt_small(v)||rt_kind(v,RT_BIGINT)){printf("\"kind\":\"integer\",\"value\":\"");rt_print_integer(v);putchar('"');}
    else if(rt_kind(v,RT_STRING)){printf("\"kind\":\"string\",\"value\":\"");RTObject *o=rt_object_value(v);for(size_t i=0;i<o->length;++i)printf("%02x",o->as.string.bytes[i]);putchar('"');}
    else if(v==RT_NIL)printf("\"kind\":\"nil\",\"value\":null");
    else if(v==RT_TRUE||v==RT_FALSE)printf("\"kind\":\"boolean\",\"value\":%s",v==RT_TRUE?"true":"false");
    else if(rt_is_class(v))printf("\"kind\":\"object\",\"value\":\"Class\"");
    else if(rt_kind(v,RT_INSTANCE))printf("\"kind\":\"object\",\"value\":\"%s\"",s->program->classes->names[rt_object_value(v)->interned]);
    else printf("\"kind\":\"object\",\"value\":\"%s\"",(rt_kind(v,RT_CALLBACK)||rt_kind(v,RT_CLOSURE))?"Proc":s->program->owner);
}
static void rt_graph_ref(RTState *s,RTGraphPrint *g,RTValue v){
    if(rt_pointer(v))printf("{\"ref\":%zu}",rt_graph_id(g,v));
    else{putchar('{');rt_graph_leaf(s,v);putchar('}');}
}
static void rt_print_graph(RTState *s,RTValue value){
    RTGraphPrint g={0};rt_graph_id(&g,value);printf("{\"root\":0,\"nodes\":[");
    for(size_t cursor=0;cursor<g.count;++cursor){
        if(cursor)putchar(',');RTObject *o=rt_object_value(g.values[cursor]);putchar('{');
        if(o->kind==RT_ARRAY||o->kind==RT_HASH){
            printf("\"kind\":\"%s\",\"frozen\":%s,\"%s\":[",o->kind==RT_ARRAY?"array":"hash",o->frozen?"true":"false",o->kind==RT_ARRAY?"items":"entries");
            for(size_t i=0;i<o->length;++i){if(i)putchar(',');if(o->kind==RT_HASH){putchar('[');rt_graph_ref(s,&g,o->as.cells.items[2*i]);putchar(',');rt_graph_ref(s,&g,o->as.cells.items[2*i+1]);putchar(']');}else rt_graph_ref(s,&g,o->as.cells.items[i]);}putchar(']');
        }else{rt_graph_leaf(s,g.values[cursor]);printf(",\"frozen\":%s",o->kind==RT_BIGINT||o->frozen?"true":"false");}
        putchar('}');
    }
    printf("]}");free(g.values);
}
