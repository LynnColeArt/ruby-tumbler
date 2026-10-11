#define main generated_cli
#include HTTP_PROGRAM
#undef main
#include "owned_activation.h"
#include <sys/socket.h>
#include <sys/uio.h>
#include <errno.h>
static size_t shim_limit;
static int shim_interrupt,shim_fail,shim_calls;
static ssize_t probe_sendmsg(int fd,const struct msghdr *message,int flags){
    shim_calls++;
    if(shim_interrupt){shim_interrupt--;errno=EINTR;return -1;}
    if(shim_fail && shim_calls==shim_fail){errno=EPIPE;return -1;}
    if(!shim_limit)return sendmsg(fd,message,flags);
    struct iovec parts[3];size_t count=0,left=shim_limit;
    for(size_t i=0;i<(size_t)message->msg_iovlen && left;++i){
        parts[count]=message->msg_iov[i];if(parts[count].iov_len>left)parts[count].iov_len=left;
        left-=parts[count].iov_len;count++;
    }
    struct msghdr bounded=*message;bounded.msg_iov=parts;bounded.msg_iovlen=count;
    return sendmsg(fd,&bounded,flags);
}
#define HTTP_SENDMSG probe_sendmsg
#include "../runtime/owned_http.c"
#include <assert.h>
#include <string.h>
static int is_text(RTValue v,const char *p){return rt_value_kind(v,RT_STRING) && ((RTObject *)v)->length==strlen(p) && !memcmp(((RTObject *)v)->as.string.bytes,p,strlen(p));}
static RTValue call(RTState *s,int slot,const char *name,int n,RTValue *a){return rt_send(s,s->retained[slot],rt_selector(s,name),n,a,1,RT_NIL);}
#include "owned_http_optimizations.inc"
int main(void){
    RTState *s=rt_create(&program,1,1);assert(s && !s->error);s->gc_stress=1;
    s->retained[0]=rt_string_new(s,(const unsigned char *)"ab\nc",4,0);
    s->retained[1]=rt_io_new(s,0,s->retained[0]);s->retained[0]=RT_NIL;rt_collect(s);
    s->retained[2]=rt_string_new(s,(const unsigned char *)"old",3,0);
    RTValue a[2]={rt_box(2),s->retained[2]};
    assert(call(s,1,"read",2,a)==s->retained[2]);assert(is_text(s->retained[2],"ab"));
    assert(is_text(call(s,1,"gets",0,NULL),"\n"));assert(is_text(call(s,1,"read",0,NULL),"c"));
    assert(call(s,1,"read",2,a)==RT_NIL);assert(is_text(s->retained[2],""));
    a[0]=rt_box(0);assert(is_text(call(s,1,"read",1,a),""));
    a[0]=RT_NIL;assert(is_text(call(s,1,"read",1,a),""));
    assert(call(s,1,"gets",0,NULL)==RT_NIL);
    call(s,1,"rewind",0,NULL);a[0]=rt_box(-1);call(s,1,"read",1,a);assert(s->error==2);s->error=0;
    a[0]=RT_TRUE;call(s,1,"read",1,a);assert(s->error==1);s->error=0;
    a[0]=rt_box(1);a[1]=RT_NIL;call(s,1,"read",2,a);assert(s->error==1);s->error=0;
    ((RTObject *)s->retained[2])->frozen=1;a[1]=s->retained[2];call(s,1,"read",2,a);assert(s->error==5);s->error=0;
    assert(is_text(call(s,1,"read",0,NULL),"ab\nc"));
    call(s,1,"rewind",0,NULL);s->retained[5]=rt_integer_parse(s,"4611686018427387904");a[0]=s->retained[5];
    assert(is_text(call(s,1,"read",1,a),"ab\nc"));
    s->retained[5]=rt_integer_parse(s,"9223372036854775808");a[0]=s->retained[5];call(s,1,"read",1,a);assert(s->error==10);s->error=0;
    s->retained[5]=rt_integer_parse(s,"-1208925819614629174706176");a[0]=s->retained[5];call(s,1,"read",1,a);assert(s->error==10);s->error=0;
    call(s,1,"close",0,NULL);call(s,1,"close",0,NULL);call(s,1,"read",0,NULL);assert(s->error==13);s->error=0;
    call(s,1,"rewind",0,NULL);assert(s->error==13);s->error=0;
    s->retained[0]=rt_string_new(s,(const unsigned char *)"",0,0);s->retained[3]=rt_io_new(s,1,s->retained[0]);
    a[0]=rt_box(12);call(s,3,"puts",1,a);assert(!s->error && is_text(s->retained[0],"12\n"));
    a[0]=rt_box(1);call(s,3,"write",1,a);assert(s->error==1);s->error=0;
    s->retained[4]=rt_string_new(s,(const unsigned char *)"end\n",4,0);a[0]=s->retained[4];call(s,3,"puts",1,a);
    assert(is_text(s->retained[0],"12\nend\n"));assert(call(s,3,"write",1,a)==rt_box(4));
    assert(call(s,3,"flush",0,NULL)==RT_NIL);assert(!s->error && !s->roots && !s->depth);
    int fd[2];assert(socketpair(AF_UNIX,SOCK_STREAM,0,fd)==0);
    Request request={.method="GET",.path="/backpressure",.query="",.body=(unsigned char *)""};
    s->operation_steps=UINT64_C(100000000)-500;
    assert(respond(s,fd[0],&request,1,NULL)==4);assert(!s->roots && !s->depth);close(fd[0]);close(fd[1]);
    s->operation_steps=0;s->retained[6]=rt_hash_new(s,1);env_text(s,s->retained[6],"PATH_INFO","/state");
    s->retained[7]=rt_send(s,s->entry_receiver,rt_selector(s,"call"),1,&s->retained[6],1,RT_NIL);
    assert(!s->error);RTValue body=((RTObject *)s->retained[7])->as.cells.items[2];
    assert(is_text(((RTObject *)body)->as.cells.items[0],"1:1"));
    s->retained[8]=rt_hash_new(s,1);char wire_headers[HEADER_MAX];size_t used=0;Writer writer={0};
    env_text(s,s->retained[8],"x-test","\x01");assert(!headers(s->retained[8],200,wire_headers,&used,&writer));
    env_text(s,s->retained[8],"x-test","\x7f");assert(!headers(s->retained[8],200,wire_headers,&used,&writer));
    env_text(s,s->retained[8],"x-test","\tvalid");assert(headers(s->retained[8],200,wire_headers,&used,&writer));
    assert(!rt_host_responds(s,s->entry_receiver,program.classes->selector_count));
    key_probe(s);vector_probe(s);optimized_budget_probe(s);rt_destroy(s);puts("{\"io_and_budget_probe\":true,\"key_cache_probe\":true,\"optimized_budget_probe\":true,\"vector_boundary_probe\":true,\"stress\":true}");return 0;
}
