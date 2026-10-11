#define _GNU_SOURCE
#include "owned_http.h"
#include "owned_activation.h"
#include <arpa/inet.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/time.h>
#include <unistd.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <time.h>
#include <inttypes.h>

#define HEADER_MAX 8192
#define BODY_MAX 1048576
#define FIELD_MAX 64
/* The callback's context is inline in its managed object, not in this stack.
 * Closing invalidates its fd before another client can reuse that descriptor. */
typedef struct { int fd,active,chunked,has_date; size_t sent,limit; int limited,vectors; } Writer;
typedef struct { char *name,*value; } Field;
typedef struct { char *method,*path,*query; Field fields[FIELD_MAX]; int count; size_t length; unsigned char *body; } Request;
enum { K_METHOD,K_SCRIPT,K_PATH,K_QUERY,K_NAME,K_PROTOCOL,K_PORT,K_SCHEME,K_INPUT,K_ERRORS,K_HOST,K_LENGTH,K_TYPE,K_COUNT };
static const char *const key_names[K_COUNT]={"REQUEST_METHOD","SCRIPT_NAME","PATH_INFO","QUERY_STRING","SERVER_NAME","SERVER_PROTOCOL","SERVER_PORT","rack.url_scheme","rack.input","rack.errors","HTTP_HOST","CONTENT_LENGTH","CONTENT_TYPE"};
typedef struct { int cached_keys,vectors; RTValue keys[K_COUNT]; } HTTPOptions;
/* One blocking worker. Counters include attempts, partial writes and framing. */
static uint64_t send_calls,send_octets,partial_sends;
#ifndef HTTP_SENDMSG
#define HTTP_SENDMSG sendmsg
#endif
static int token(unsigned char c){return c && c<128 && (isalnum(c) || strchr("!#$%&'*+-.^_`|~",c)!=NULL);}
static const char *date_line(void){
    static time_t previous;static char line[64];time_t now=time(NULL);
    if(now!=previous || !line[0]){
        struct tm utc;gmtime_r(&now,&utc);
        strftime(line,sizeof(line),"date: %a, %d %b %Y %H:%M:%S GMT\r\n",&utc);previous=now;
    }
    return line;
}
static int send_bytes(int fd,const void *data,size_t length){
    const unsigned char *p=data;
    while(length){send_calls++;ssize_t n=send(fd,p,length,MSG_NOSIGNAL);if(n<0 && errno==EINTR && !rt_cancelled)continue;if(n<=0)return 0;send_octets+=(size_t)n;if((size_t)n<length)partial_sends++;p+=n;length-=(size_t)n;}
    return 1;
}
/* Vectors are consumed synchronously within a single yield. No Ruby buffer is
 * retained or copied, and no producer runs before the entire chunk is sent. */
static int send_vectors(int fd,struct iovec *parts,size_t count){
    while(count){
        struct msghdr message={.msg_iov=parts,.msg_iovlen=count};
        size_t remaining=0;for(size_t i=0;i<count;++i)remaining+=parts[i].iov_len;
        send_calls++;ssize_t n=HTTP_SENDMSG(fd,&message,MSG_NOSIGNAL);
        if(n<0 && errno==EINTR && !rt_cancelled)continue;
        if(n<=0)return 0;
        size_t sent=(size_t)n;send_octets+=sent;if(sent<remaining)partial_sends++;
        while(count && sent>=parts[0].iov_len){sent-=parts[0].iov_len;parts++;count--;}
        if(count && sent){parts[0].iov_base=(unsigned char *)parts[0].iov_base+sent;parts[0].iov_len-=sent;}
    }
    return 1;
}
static int decimal(const char *p,size_t *out){
    if(!*p)return 0;size_t n=0;
    for(;*p;++p){if(*p<'0'||*p>'9'||n>(SIZE_MAX-(size_t)(*p-'0'))/10)return 0;n=n*10+(size_t)(*p-'0');}
    *out=n;return 1;
}
static int authority(const char *p){
    const char *port=NULL;
    if(*p=='['){
        const char *end=strchr(p,']');if(!end || end-p>INET6_ADDRSTRLEN)return 0;
        char address[INET6_ADDRSTRLEN];memcpy(address,p+1,(size_t)(end-p-1));address[end-p-1]=0;
        struct in6_addr parsed;if(inet_pton(AF_INET6,address,&parsed)!=1)return 0;
        if(end[1]){if(end[1]!=':')return 0;port=end+2;}
    }else{
        const char *end=strchr(p,':');if(!end)end=p+strlen(p);else port=end+1;
        if(end==p)return 0;
        for(const char *q=p;q<end;++q)if(!isalnum((unsigned char)*q) && *q!='-' && *q!='.')return 0;
    }
    if(port){size_t number;if(!decimal(port,&number) || !number || number>65535)return 0;}
    return 1;
}
static int request_read(int fd,unsigned char *buf,Request *r){
    size_t have=0,head=0;
    while(!head){
        if(have==HEADER_MAX)return 431;
        ssize_t n=recv(fd,buf+have,HEADER_MAX-have,0);
        if(n<0 && errno==EINTR && !rt_cancelled)continue;
        if(n<=0)return 400;have+=(size_t)n;
        for(size_t i=3;i<have;++i)if(!memcmp(buf+i-3,"\r\n\r\n",4)){head=i+1;break;}
    }
    if(memchr(buf,0,head))return 400;
    char *line=(char *)buf,*end=strstr(line,"\r\n");if(!end)return 400;*end=0;
    char *space=strchr(line,' ');if(!space)return 400;*space++=0;r->method=line;
    if(!*line)return 400;for(char *p=line;*p;++p)if(!token((unsigned char)*p))return 400;
    char *version=strchr(space,' ');if(!version)return 400;*version++=0;
    if(strcmp(version,"HTTP/1.1"))return 505;
    if(!strcmp(r->method,"CONNECT"))return 501;
    if(space[0]!='/')return 400;
    for(char *p=space;*p;++p)if((unsigned char)*p<=32 || (unsigned char)*p>=127 || *p=='#')return 400;
    r->path=space;r->query=strchr(space,'?');if(r->query)*r->query++=0;else r->query="";
    int host=0,cl=0,te=0,expect=0;r->count=0;r->length=0;
    line=end+2;
    while(*line!='\r'){
        end=strstr(line,"\r\n");if(!end)return 400;*end=0;
        char *colon=strchr(line,':');if(!colon || colon==line)return 400;*colon++=0;
        for(char *p=line;*p;++p){if(!token((unsigned char)*p) || *p=='_')return 400;*p=(char)tolower((unsigned char)*p);}
        while(*colon==' '||*colon=='\t')++colon;
        char *tail=colon+strlen(colon);while(tail>colon && (tail[-1]==' '||tail[-1]=='\t'))*--tail=0;
        for(char *p=colon;*p;++p)if(((unsigned char)*p<32 && *p!='\t') || (unsigned char)*p==127)return 400;
        if(r->count==FIELD_MAX)return 431;
        /* Reject duplicate fields rather than invent field-specific merging. */
        for(int i=0;i<r->count;++i)if(!strcmp(line,r->fields[i].name))return 400;
        r->fields[r->count++]=(Field){line,colon};
        if(!strcmp(line,"host")){host=1;if(!authority(colon))return 400;}
        if(!strcmp(line,"content-length")){cl=1;if(!decimal(colon,&r->length))return 400;}
        if(!strcmp(line,"transfer-encoding"))te=1;
        if(!strcmp(line,"expect"))expect=1;
        line=end+2;
    }
    if(!host || (cl&&te))return 400;
    if(te)return 501;if(expect)return 417;
    if(r->length>BODY_MAX)return 413;
    r->body=buf+head;size_t body=have-head;
    while(body<r->length){
        ssize_t n=recv(fd,r->body+body,r->length-body,0);
        if(n<0 && errno==EINTR && !rt_cancelled)continue;
        if(n<=0)return 400;body+=(size_t)n;
    }
    return 0;
}
static RTValue string(RTState *s,const char *p){return rt_string_new(s,(const unsigned char *)p,strlen(p),0);}
static void env_put(RTState *s,RTValue env,const char *key,RTValue value){
    RTRoot root={s->roots,&value,1};s->roots=&root;RTValue k=string(s,key);
    if(!s->error)rt_hash_set(s,env,k,value);s->roots=root.previous;
}
static void env_text(RTState *s,RTValue env,const char *key,const char *value){env_put(s,env,key,string(s,value));}
/* Bootstrap through ordinary Hash insertion to reuse its canonical String
 * identity. The caller roots the bounded cache for the server lifetime. */
static void cache_keys(RTState *s,HTTPOptions *options){
    RTValue temporary=rt_hash_new(s,K_COUNT);RTRoot root={s->roots,&temporary,1};s->roots=&root;
    for(int i=0;i<K_COUNT && !s->error;++i){
        env_put(s,temporary,key_names[i],RT_NIL);
        if(!s->error)options->keys[i]=((RTObject *)temporary)->as.cells.items[2*i];
    }
    s->roots=root.previous;
}
static void env_fixed(RTState *s,RTValue env,HTTPOptions *options,int index,RTValue value){
    if(options && options->cached_keys)rt_hash_set(s,env,options->keys[index],value);
    else env_put(s,env,key_names[index],value);
}
static void env_fixed_text(RTState *s,RTValue env,HTTPOptions *options,int index,const char *value){
    env_fixed(s,env,options,index,string(s,value));
}
static RTValue environment(RTState *s,Request *r,int port,HTTPOptions *options){
    RTValue roots[4]={RT_NIL,RT_NIL,RT_NIL,RT_NIL};RTRoot frame={s->roots,roots,4};s->roots=&frame;
    roots[0]=rt_hash_new(s,16+(size_t)r->count);
    env_fixed_text(s,roots[0],options,K_METHOD,r->method);env_fixed_text(s,roots[0],options,K_SCRIPT,"");
    env_fixed_text(s,roots[0],options,K_PATH,r->path);env_fixed_text(s,roots[0],options,K_QUERY,r->query);
    env_fixed_text(s,roots[0],options,K_NAME,"127.0.0.1");env_fixed_text(s,roots[0],options,K_PROTOCOL,"HTTP/1.1");
    char p[16];snprintf(p,sizeof(p),"%d",port);env_fixed_text(s,roots[0],options,K_PORT,p);
    env_fixed_text(s,roots[0],options,K_SCHEME,"http");
    for(int i=0;i<r->count && !s->error;++i){
        char key[HEADER_MAX+6];const char *name=r->fields[i].name;
        if(!strcmp(name,"content-length"))strcpy(key,"CONTENT_LENGTH");
        else if(!strcmp(name,"content-type"))strcpy(key,"CONTENT_TYPE");
        else {strcpy(key,"HTTP_");size_t j=5;for(;*name;++name)key[j++]=*name=='-'?'_':(char)toupper((unsigned char)*name);key[j]=0;}
        int fixed=!strcmp(key,"HTTP_HOST")?K_HOST:!strcmp(key,"CONTENT_LENGTH")?K_LENGTH:!strcmp(key,"CONTENT_TYPE")?K_TYPE:-1;
        if(fixed>=0)env_fixed_text(s,roots[0],options,fixed,r->fields[i].value);
        else env_text(s,roots[0],key,r->fields[i].value);
    }
    roots[1]=rt_string_new(s,r->body,r->length,0);if(!s->error)roots[2]=rt_io_new(s,0,roots[1]);
    if(!s->error)env_fixed(s,roots[0],options,K_INPUT,roots[2]);
    roots[1]=string(s,"");if(!s->error)roots[3]=rt_io_new(s,1,roots[1]);
    if(!s->error)env_fixed(s,roots[0],options,K_ERRORS,roots[3]);
    RTValue result=roots[0];s->roots=frame.previous;return result;
}
static RTValue deliver(RTState *s,void *context,int argc,const RTValue *args){
    Writer *w=context;
    if(!w->active){rt_fail(s,13,NULL);return RT_NIL;}
    if(argc!=1 || !rt_value_kind(args[0],RT_STRING)){rt_fail(s,1,NULL);return RT_NIL;}
    RTObject *o=(RTObject *)args[0];size_t n=o->length;
    if(w->limited && n>w->limit-w->sent){rt_fail(s,4,NULL);return RT_NIL;}
    if(!n)return RT_NIL;
    char size[32];int len=snprintf(size,sizeof(size),"%zx\r\n",n);
    int sent;
    if(w->chunked && w->vectors){
        struct iovec parts[3]={{size,(size_t)len},{o->as.string.bytes,n},{(void *)"\r\n",2}};
        sent=send_vectors(w->fd,parts,3);
    }else sent=(!w->chunked || send_bytes(w->fd,size,(size_t)len)) && send_bytes(w->fd,o->as.string.bytes,n) && (!w->chunked || send_bytes(w->fd,"\r\n",2));
    if(!sent)rt_fail(s,13,NULL);
    else w->sent+=n;
    return RT_NIL;
}
static int string_is(RTValue v,const char *p){return rt_value_kind(v,RT_STRING) && ((RTObject *)v)->length==strlen(p) && !memcmp(((RTObject *)v)->as.string.bytes,p,strlen(p));}
static int header_append(char *out,size_t *used,const unsigned char *p,size_t n){
    if(n>HEADER_MAX-*used)return 0;memcpy(out+*used,p,n);*used+=n;return 1;
}
static int headers(RTValue value,int status,char *out,size_t *used,Writer *w){
    if(!rt_value_kind(value,RT_HASH) || ((RTObject *)value)->frozen)return 0;
    RTObject *h=(RTObject *)value;
    for(size_t i=0;i<h->length;++i){
        RTValue k=h->as.cells.items[2*i],v=h->as.cells.items[2*i+1];
        if(!rt_value_kind(k,RT_STRING))return 0;RTObject *key=(RTObject *)k;
        if(!key->length)return 0;
        if(string_is(k,"date"))w->has_date=1;
        for(size_t j=0;j<key->length;++j)if(!token(key->as.string.bytes[j]) || isupper(key->as.string.bytes[j]))return 0;
        if(string_is(k,"status") || string_is(k,"connection") || string_is(k,"transfer-encoding"))return 0;
        if((status==204 || status==304) && (string_is(k,"content-type") || string_is(k,"content-length")))return 0;
        int array=rt_value_kind(v,RT_ARRAY);size_t count=array?((RTObject *)v)->length:1;
        if(!array && !rt_value_kind(v,RT_STRING))return 0;
        for(size_t j=0;j<count;++j){
            RTValue item=array?((RTObject *)v)->as.cells.items[j]:v;
            if(!rt_value_kind(item,RT_STRING))return 0;RTObject *text=(RTObject *)item;
            for(size_t b=0;b<text->length;++b)if((text->as.string.bytes[b]<32 && text->as.string.bytes[b]!='\t') || text->as.string.bytes[b]==127)return 0;
            if(string_is(k,"content-length")){
                if(array || text->length>20)return 0;char decimal_text[21];memcpy(decimal_text,text->as.string.bytes,text->length);decimal_text[text->length]=0;
                if(!decimal(decimal_text,&w->limit))return 0;w->limited=1;
            }
            if(key->length>=5 && !memcmp(key->as.string.bytes,"rack.",5))continue;
            if(!header_append(out,used,key->as.string.bytes,key->length) || !header_append(out,used,(const unsigned char *)": ",2) || !header_append(out,used,text->as.string.bytes,text->length) || !header_append(out,used,(const unsigned char *)"\r\n",2))return 0;
        }
    }
    return 1;
}
static void simple(int fd,int status){
    char response[160];int n=snprintf(response,sizeof(response),"HTTP/1.1 %d Error\r\n%scontent-length: 0\r\nconnection: close\r\n\r\n",status,date_line());send_bytes(fd,response,(size_t)n);
}
static int respond(RTState *s,int fd,Request *r,int port,HTTPOptions *options){
    RTValue roots[4]={RT_NIL,RT_NIL,RT_NIL,RT_NIL};RTRoot frame={s->roots,roots,4};s->roots=&frame;
    int committed=0;Writer *w=NULL;roots[0]=environment(s,r,port,options);
    if(!s->error)roots[1]=rt_send(s,s->entry_receiver,rt_selector(s,"call"),1,roots,1,RT_NIL);
    if(!s->error && rt_value_kind(roots[1],RT_ARRAY) && ((RTObject *)roots[1])->length==3){
        RTObject *response=(RTObject *)roots[1];RTValue code=response->as.cells.items[0];roots[2]=response->as.cells.items[2];
        if(response->frozen || !rt_small(code) || rt_unbox(code)<200 || rt_unbox(code)>599)rt_fail(s,4,NULL);
        else{
            int status=(int)rt_unbox(code),no_body=!strcmp(r->method,"HEAD") || status==204 || status==205 || status==304;
            roots[3]=rt_host_callback_storage(s,deliver,sizeof(Writer),RT_NIL);
            if(!s->error){
                w=((RTObject *)roots[3])->as.host->context;*w=(Writer){.fd=fd,.active=1,.vectors=options && options->vectors};
                char out[HEADER_MAX];size_t used=(size_t)snprintf(out,sizeof(out),"HTTP/1.1 %d Response\r\n",status);
                if(!headers(response->as.cells.items[1],status,out,&used,w) || !rt_host_responds(s,roots[2],rt_selector(s,"each")))rt_fail(s,4,NULL);
                if(!s->error){
                    if(!w->has_date && !header_append(out,&used,(const unsigned char *)date_line(),strlen(date_line())))rt_fail(s,4,NULL);
                    if(status==205 && w->limited && w->limit)rt_fail(s,4,NULL);
                    w->chunked=!w->limited && !no_body;
                    const char *suffix=w->chunked?"transfer-encoding: chunked\r\nconnection: close\r\n\r\n":"connection: close\r\n\r\n";
                    if(!header_append(out,&used,(const unsigned char *)suffix,strlen(suffix)))rt_fail(s,4,NULL);
                    else if(!s->error){committed=1;if(!send_bytes(fd,out,used))rt_fail(s,13,NULL);}
                    if(!s->error && !no_body)rt_send(s,roots[2],rt_selector(s,"each"),0,NULL,1,roots[3]);
                    if(!s->error && !no_body && w->limited && w->sent!=w->limit)rt_fail(s,4,NULL);
                    /* Finish only after close succeeds, so close failures truncate a
                     * chunked response rather than falsely certifying completion. */
                }
            }
        }
    }else if(!s->error)rt_fail(s,4,NULL);
    if(w)w->active=0;
    int prior=s->error;const char *prior_name=s->error_name;
    uint64_t steps=s->operation_steps;
    /* Host cleanup gets a separate bounded allowance even if the body exhausted
     * its work budget. Cancellation is deferred, never cleared or replayed. */
    s->operation_steps=0;s->error=0;s->error_name=NULL;s->cleanup_depth++;
    if(rt_host_responds(s,roots[2],rt_selector(s,"close")))rt_send(s,roots[2],rt_selector(s,"close"),0,NULL,1,RT_NIL);
    s->cleanup_depth--;s->operation_steps=steps;
    if(!s->error){s->error=prior;s->error_name=prior_name;}
    if(!s->error && w && w->chunked && !send_bytes(fd,"0\r\n\r\n",5))rt_fail(s,13,NULL);
    if(!committed)simple(fd,500);
    int error=s->error;s->error=0;s->error_name=NULL;s->last=RT_NIL;s->roots=frame.previous;
    return error;
}
static double cpu_time(void){struct timespec t;clock_gettime(CLOCK_PROCESS_CPUTIME_ID,&t);return t.tv_sec+t.tv_nsec/1e9;}
static long peak_rss(void){
    /* Linux rusage may retain the Ruby client's pre-exec fork high-water mark.
     * proc status reports this executable's own post-exec resident peak. */
    FILE *file=fopen("/proc/self/status","r");if(!file)return -1;
    char line[128];long value=-1;
    while(fgets(line,sizeof(line),file))if(sscanf(line,"VmHWM: %ld kB",&value)==1)break;
    fclose(file);return value;
}
static void cancelled(int sig){(void)sig;rt_cancelled=1;}
int rt_http_main(const RTProgram *program,int argc,char **argv){
    if(argc!=5){fprintf(stderr,"usage: server heap|borrow|borrow-fast|borrow-keys|borrow-vectors|borrow-keys-vectors warmup requests stress\n");return 2;}
    size_t wcount,rcount;
    if((strcmp(argv[1],"heap") && strcmp(argv[1],"borrow") && strcmp(argv[1],"borrow-fast") && strcmp(argv[1],"borrow-keys") && strcmp(argv[1],"borrow-vectors") && strcmp(argv[1],"borrow-keys-vectors")) ||
       !decimal(argv[2],&wcount) || !decimal(argv[3],&rcount) || wcount>100000000 || !rcount || rcount>100000000 ||
       (strcmp(argv[4],"0") && strcmp(argv[4],"1")))return 2;
    int warm=(int)wcount,requests=(int)rcount;
    RTState *s=rt_create(program,1,1);if(!s || s->error){rt_destroy(s);return 2;}
    s->object_borrow_enabled=strcmp(argv[1],"heap")!=0;
    s->object_leaves_enabled=s->object_primitives_enabled=!strcmp(argv[1],"borrow-fast");s->gc_stress=atoi(argv[4]);
    struct sigaction action={0};action.sa_handler=cancelled;sigemptyset(&action.sa_mask);
    sigaction(SIGINT,&action,NULL);sigaction(SIGTERM,&action,NULL);signal(SIGPIPE,SIG_IGN);
    int listener=socket(AF_INET,SOCK_STREAM|SOCK_CLOEXEC,0);if(listener<0){rt_destroy(s);return 2;}
    struct sockaddr_in addr={.sin_family=AF_INET,.sin_addr.s_addr=htonl(INADDR_LOOPBACK),.sin_port=0};
    if(bind(listener,(struct sockaddr *)&addr,sizeof(addr)) || listen(listener,16)){close(listener);rt_destroy(s);return 2;}
    socklen_t size=sizeof(addr);getsockname(listener,(struct sockaddr *)&addr,&size);int port=ntohs(addr.sin_port);
    unsigned char *buffer=calloc(1,HEADER_MAX+BODY_MAX+1);if(!buffer){close(listener);rt_destroy(s);return 2;}
    HTTPOptions options={.cached_keys=strstr(argv[1],"keys")!=NULL,.vectors=strstr(argv[1],"vectors")!=NULL};
    for(int i=0;i<K_COUNT;++i)options.keys[i]=RT_NIL;
    RTRoot cache_root={s->roots,options.keys,K_COUNT};s->roots=&cache_root;
    if(options.cached_keys)cache_keys(s,&options);
    if(s->error){s->roots=cache_root.previous;free(buffer);close(listener);rt_destroy(s);return 2;}
    send_calls=send_octets=partial_sends=0;
    printf("{\"port\":%d}\n",port);fflush(stdout);
    uint64_t string_buffers=s->string_buffer_allocations,string_inline=s->string_inline_allocations,string_spills=s->string_spills;
    uint64_t allocations=s->allocations,collections=s->collections,borrows=s->object_borrow_calls,promotions=s->object_borrow_promotions;double start=cpu_time();int done=0,errors=0;
    while(done<warm+requests && !rt_cancelled){
        int fd=accept4(listener,NULL,NULL,SOCK_CLOEXEC);if(fd<0){if(errno==EINTR)continue;break;}
        struct timeval timeout={.tv_sec=2};setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof(timeout));setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,sizeof(timeout));
        int one=1;setsockopt(fd,IPPROTO_TCP,TCP_NODELAY,&one,sizeof(one));
        memset(buffer,0,HEADER_MAX+1);Request r={0};int status=request_read(fd,buffer,&r);s->operation_steps=0;
        if(status){simple(fd,status);errors++;}else if(respond(s,fd,&r,port,&options))errors++;
        close(fd);done++;
        if(done==warm){string_buffers=s->string_buffer_allocations;string_inline=s->string_inline_allocations;string_spills=s->string_spills;send_calls=send_octets=partial_sends=0;rt_collect(s);allocations=s->allocations;collections=s->collections;borrows=s->object_borrow_calls;promotions=s->object_borrow_promotions;start=cpu_time();errors=0;}
    }
    double cpu=cpu_time()-start;
    int roots_restored=s->roots==&cache_root && cache_root.previous==NULL;
    s->roots=cache_root.previous;
    printf("{\"requests\":%d,\"errors\":%d,\"cpu_seconds\":%.9f,\"allocations\":%" PRIu64 ",\"collections\":%" PRIu64 ",\"borrow_calls\":%" PRIu64 ",\"promotions\":%" PRIu64 ",\"inline_strings\":%d,\"string_buffer_allocations\":%" PRIu64 ",\"string_inline_allocations\":%" PRIu64 ",\"string_spills\":%" PRIu64 ",\"send_calls\":%" PRIu64 ",\"send_octets\":%" PRIu64 ",\"partial_sends\":%" PRIu64 ",\"peak_heap\":%zu,\"max_rss_kib\":%ld,\"depth\":%d,\"roots_restored\":%s}\n",done-warm,errors,cpu,s->allocations-allocations,s->collections-collections,s->object_borrow_calls-borrows,s->object_borrow_promotions-promotions,s->inline_strings,s->string_buffer_allocations-string_buffers,s->string_inline_allocations-string_inline,s->string_spills-string_spills,send_calls,send_octets,partial_sends,s->peak_heap_bytes,peak_rss(),s->depth,roots_restored?"true":"false");
    free(buffer);close(listener);rt_destroy(s);return done==warm+requests?0:1;
}
