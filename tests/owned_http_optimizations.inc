/* Include after the HTTP implementation. The syscall shim sends real bytes but
 * bounds each positive result, exercising every vector boundary deterministically. */
static RTValue env_item(RTValue value,const char *name,int key){
    RTObject *h=(RTObject *)value;
    for(size_t i=0;i<h->length;++i)if(is_text(h->as.cells.items[2*i],name))return h->as.cells.items[2*i+(key?0:1)];
    assert(0);return RT_NIL;
}
static void key_probe(RTState *s){
    HTTPOptions options={.cached_keys=1};for(int i=0;i<K_COUNT;++i)options.keys[i]=RT_NIL;
    Request r={.method="POST",.path="/env",.query="a=1",.count=4,.length=3,.body=(unsigned char *)"old",
               .fields={{"host","localhost"},{"content-length","3"},{"content-type","text/plain"},{"x-custom","old"}}};
    s->retained[10]=environment(s,&r,123,NULL);assert(!s->error);
    RTRoot cache={s->roots,options.keys,K_COUNT};s->roots=&cache;cache_keys(s,&options);assert(!s->error);
    s->retained[11]=environment(s,&r,123,&options);assert(!s->error);
    for(int i=0;i<K_COUNT;++i){
        assert(options.keys[i]==env_item(s->retained[10],key_names[i],1));
        assert(options.keys[i]==env_item(s->retained[11],key_names[i],1));
        assert(((RTObject *)options.keys[i])->frozen && ((RTObject *)options.keys[i])->interned);
        RTValue a=env_item(s->retained[10],key_names[i],0),b=env_item(s->retained[11],key_names[i],0);
        assert(a!=b);if(rt_value_kind(a,RT_STRING))assert(!((RTObject *)a)->frozen && !((RTObject *)b)->frozen);
    }
    /* Retain and mutate an old request; buffer reuse and a collection must not
     * change its values, stream position, or a later request's mutable values. */
    s->retained[12]=rt_string_new(s,(const unsigned char *)"!",1,0);
    rt_string_push(s,env_item(s->retained[10],"PATH_INFO",0),s->retained[12]);
    assert(is_text(env_item(s->retained[10],"PATH_INFO",0),"/env!"));
    assert(is_text(env_item(s->retained[11],"PATH_INFO",0),"/env"));
    s->retained[13]=env_item(s->retained[10],"rack.input",0);
    RTValue argument=rt_box(1);assert(is_text(call(s,13,"read",1,&argument),"o"));
    r.body=(unsigned char *)"new";r.fields[3].value="new";rt_collect(s);
    s->retained[14]=environment(s,&r,123,&options);assert(!s->error);
    assert(is_text(env_item(s->retained[10],"HTTP_X_CUSTOM",0),"old"));
    assert(is_text(env_item(s->retained[14],"HTTP_X_CUSTOM",0),"new"));
    assert(is_text(call(s,13,"read",0,NULL),"ld"));
    s->retained[15]=env_item(s->retained[14],"rack.input",0);assert(is_text(call(s,15,"read",0,NULL),"new"));
    for(int i=0;i<K_COUNT;++i)assert(env_item(s->retained[14],key_names[i],1)==options.keys[i]);
    assert(!s->error);s->roots=cache.previous;
    for(int i=10;i<=15;++i)s->retained[i]=RT_NIL;
    /* Cache roots disappear at shutdown; no new process-global permanent pool. */
    rt_collect(s);assert(!s->roots && !s->depth);
}
static void vector_probe(RTState *s){
    const unsigned char expected[]="6\r\na\0bcde\r\n";const size_t length=sizeof(expected)-1;
    s->retained[10]=rt_string_new(s,(const unsigned char *)"a\0bcde",6,0);
    for(size_t limit=1;limit<=length+1;++limit){
        int fd[2];assert(socketpair(AF_UNIX,SOCK_STREAM,0,fd)==0);
        shim_limit=limit;shim_interrupt=1;shim_fail=0;shim_calls=0;send_calls=send_octets=partial_sends=0;
        Writer w={.fd=fd[0],.active=1,.chunked=1,.vectors=1};
        deliver(s,&w,1,&s->retained[10]);assert(!s->error && w.sent==6 && send_octets==length);
        unsigned char got[32];assert(recv(fd[1],got,length,MSG_WAITALL)==(ssize_t)length);
        assert(!memcmp(got,expected,length));assert(send_calls>=2);
        w.active=0;deliver(s,&w,1,&s->retained[10]);assert(s->error==13);s->error=0;
        close(fd[0]);close(fd[1]);
    }
    int fd[2];assert(socketpair(AF_UNIX,SOCK_STREAM,0,fd)==0);
    shim_limit=4;shim_interrupt=0;shim_fail=2;shim_calls=0;send_calls=send_octets=partial_sends=0;
    Writer w={.fd=fd[0],.active=1,.chunked=1,.vectors=1};
    deliver(s,&w,1,&s->retained[10]);assert(s->error==13 && w.sent==0 && send_octets==4);s->error=0;
    unsigned char got[16];assert(recv(fd[1],got,4,MSG_WAITALL)==4 && !memcmp(got,expected,4));
    shim_fail=0;shim_interrupt=1;rt_cancelled=1;struct iovec part={(void *)"x",1};
    assert(!send_vectors(fd[0],&part,1));rt_cancelled=0;
    close(fd[0]);close(fd[1]);shim_limit=shim_interrupt=shim_fail=0;
    /* Real nonblocking socket pressure: a positive partial send followed by
     * EAGAIN must expose exactly a prefix, with no duplicated length/body bytes. */
    assert(socketpair(AF_UNIX,SOCK_STREAM|SOCK_NONBLOCK,0,fd)==0);
    int capacity=1024;assert(!setsockopt(fd[0],SOL_SOCKET,SO_SNDBUF,&capacity,sizeof(capacity)));
    size_t n=262144;unsigned char *payload=malloc(n);assert(payload);
    for(size_t i=0;i<n;++i)payload[i]=(unsigned char)(i%251);
    char prefix[32];int prefix_length=snprintf(prefix,sizeof(prefix),"%zx\r\n",n);
    struct iovec parts[3]={{prefix,(size_t)prefix_length},{payload,n},{(void *)"\r\n",2}};
    send_calls=send_octets=partial_sends=0;assert(!send_vectors(fd[0],parts,3));
    assert(errno==EAGAIN || errno==EWOULDBLOCK);assert(partial_sends && send_octets>(size_t)prefix_length && send_octets<n);
    unsigned char *received=malloc(send_octets);assert(received);
    assert(recv(fd[1],received,send_octets,0)==(ssize_t)send_octets);
    assert(!memcmp(received,prefix,(size_t)prefix_length));assert(!memcmp(received+prefix_length,payload,send_octets-(size_t)prefix_length));
    free(received);free(payload);close(fd[0]);close(fd[1]);s->retained[10]=RT_NIL;
    assert(!s->error && !s->roots && !s->depth);
}
static void optimized_budget_probe(RTState *s){
    HTTPOptions options={.cached_keys=1,.vectors=1};for(int i=0;i<K_COUNT;++i)options.keys[i]=RT_NIL;
    RTRoot cache={s->roots,options.keys,K_COUNT};s->roots=&cache;cache_keys(s,&options);assert(!s->error);
    int fd[2];assert(socketpair(AF_UNIX,SOCK_STREAM,0,fd)==0);
    Request r={.method="GET",.path="/backpressure",.query="",.body=(unsigned char *)""};
    s->operation_steps=UINT64_C(100000000)-500;
    assert(respond(s,fd[0],&r,1,&options)==4 && s->roots==&cache && !s->depth);
    close(fd[0]);close(fd[1]);s->operation_steps=0;s->roots=cache.previous;
    s->retained[10]=rt_hash_new(s,1);env_text(s,s->retained[10],"PATH_INFO","/state");
    s->retained[11]=rt_send(s,s->entry_receiver,rt_selector(s,"call"),1,&s->retained[10],1,RT_NIL);
    assert(!s->error);RTValue body=((RTObject *)s->retained[11])->as.cells.items[2];
    assert(is_text(((RTObject *)body)->as.cells.items[0],"2:2"));
    s->retained[10]=s->retained[11]=RT_NIL;assert(!s->roots && !s->depth);
}
