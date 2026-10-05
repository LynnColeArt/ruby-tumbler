#define _GNU_SOURCE
#include "owned_runtime.h"
#include <assert.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#define main escape_fixture_cli_main
#include "../build/owned-escape/program.c"
#undef main

static void cancel_write(int signal_number){(void)signal_number;rt_cancelled=1;}

int main(void){
    RTState *s=rt_create(&program,1,1);assert(s && !s->error);
    unsigned char *bytes=malloc(65536);assert(bytes);memset(bytes,'z',65536);
    RTValue chunk=rt_string_new(s,bytes,65536,0);free(bytes);
    s->retained[0]=chunk;
    RTValue *many=malloc(2048*sizeof(RTValue));assert(many);
    for(int i=0;i<2048;++i)many[i]=chunk;
    RTValue body=rt_array_new(s,2048,many);free(many);s->retained[1]=body;
    RTValue items[]={RT_NIL,RT_NIL,body};
    RTValue packet=rt_array_new(s,3,items);s->retained[2]=packet;
    RTValue out=rt_string_new(s,(const unsigned char *)"",0,0);s->retained[3]=out;
    RTValue arguments[]={packet,out,rt_box(2048)};
    signal(SIGALRM,cancel_write);ualarm(1000,0);
    rt_invoke(s,rt_find_method(s,"local_cleanup"),3,arguments,1);ualarm(0,0);
    assert(s->error==8 && !s->roots && s->depth==0 && s->cleanup_depth==0);
    RTObject *output=(RTObject *)out;size_t committed=output->length;
    const char *suffix="<p>[cleanup]</p>";size_t suffix_size=strlen(suffix);
    assert(committed>=suffix_size && committed-suffix_size<2048*65536 && (committed-suffix_size)%65536==0);
    for(size_t i=0;i<committed-suffix_size;++i)assert(output->as.string.bytes[i]=='z');
    assert(!memcmp(output->as.string.bytes+committed-suffix_size,suffix,suffix_size));
    rt_collect(s);assert(output->length==committed);
    rt_cancelled=0;s->error=0;
    /* Failure in cleanup replaces the original error, with all frames gone. */
    s->gc_stress=0;
    RTValue local_args[]={rt_string_new(s,(const unsigned char *)"xyz",3,0),RT_NIL,rt_box(4)};
    local_args[1]=rt_string_new(s,(const unsigned char *)"",0,0);
    s->gc_stress=1;
    RTValue local_result=rt_invoke(s,rt_find_method(s,"local_run"),3,local_args,1);
    assert(!s->error && !s->roots && s->depth==0 && s->cleanup_depth==0);
    assert(local_result==local_args[1] && ((RTObject *)local_result)->length==27);
    s->retained[4]=local_result;rt_collect(s);assert(((RTObject *)local_result)->length==27);
    RTValue arg=rt_string_new(s,(const unsigned char *)"",0,0);
    RTValue result=rt_invoke(s,rt_find_method(s,"ensure_error"),1,&arg,1);
    assert(!s->error && !s->roots && s->depth==0 && s->cleanup_depth==0);
    assert(((RTObject *)result)->length==24);
    rt_destroy(s);
    printf("{\"local_roots_and_unwind\":\"passed\",\"committed_prefix_bytes\":%zu,\"cleanup_bytes\":%zu}\n",committed-suffix_size,suffix_size);
}
