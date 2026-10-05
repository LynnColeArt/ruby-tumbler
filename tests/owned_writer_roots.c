#define _GNU_SOURCE
#include "owned_runtime.h"
#include <assert.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
/* Exercise the generated writer, not a hand-written substitute. */
#define main writer_fixture_cli_main
#include "../build/owned-writer/program.c"
#undef main

static void cancel_write(int signal_number){(void)signal_number;rt_cancelled=1;}

int main(void){
    RTState *s=rt_create(&program,1,1);assert(s && !s->error);
    RTValue destination=rt_string_new(s,(const unsigned char *)"x",1,0);
    RTValue source=rt_string_new(s,(const unsigned char *)"abcdefghijklmnopqrstuv",22,0);
    s->gc_stress=1;
    rt_string_append_parts(s,destination,1,&source);assert(!s->error && !s->roots);
    s->retained[0]=destination;rt_collect(s);
    assert(((RTObject *)destination)->length==23);
    rt_string_append_parts(s,destination,1,&destination);assert(!s->error && ((RTObject *)destination)->length==46);
    s->gc_stress=0;
    RTValue literal=rt_string_new(s,(const unsigned char *)"y",1,0);
    RTValue multiple[]={destination,literal,destination};
    s->gc_stress=1;rt_string_append_parts(s,destination,3,multiple);
    assert(!s->error && ((RTObject *)destination)->length==139 && !s->roots);
    s->gc_stress=0;
    RTValue chunks[]={rt_string_new(s,(const unsigned char *)"first",5,0),rt_string_new(s,(const unsigned char *)"second",6,0)};
    RTValue body=rt_array_new(s,2,chunks),items[]={RT_NIL,RT_NIL,body};
    RTValue packet=rt_array_new(s,3,items),out=rt_string_new(s,(const unsigned char *)"",0,0);
    RTValue arguments[]={packet,out,rt_box(2)};
    s->gc_stress=1;
    assert(rt_invoke(s,rt_find_method(s,"emit"),3,arguments,1)==out && !s->error && !s->roots);
    assert(((RTObject *)out)->length==11 && !memcmp(((RTObject *)out)->as.string.bytes,"firstsecond",11));
    s->retained[1]=out;
    /* A real signal interrupts an allocating native loop. Whatever prefix was
     * committed remains present, complete in chunk units, and is not replayed. */
    s->gc_stress=0;
    unsigned char *bytes=malloc(65536);assert(bytes);memset(bytes,'z',65536);
    RTValue chunk=rt_string_new(s,bytes,65536,0);free(bytes);
    RTValue *many=malloc(2048*sizeof(RTValue));assert(many);
    for(int i=0;i<2048;++i)many[i]=chunk;
    body=rt_array_new(s,2048,many);free(many);
    items[2]=body;packet=rt_array_new(s,3,items);out=rt_string_new(s,(const unsigned char *)"",0,0);
    arguments[0]=packet;arguments[1]=out;arguments[2]=rt_box(2048);
    signal(SIGALRM,cancel_write);ualarm(1000,0);
    rt_invoke(s,rt_find_method(s,"emit"),3,arguments,1);ualarm(0,0);
    assert(s->error==8 && !s->roots && s->depth==0);
    RTObject *output=(RTObject *)out;size_t committed=output->length;
    assert(committed<2048*65536 && committed%65536==0);
    for(size_t i=0;i<committed;++i)assert(output->as.string.bytes[i]=='z');
    s->retained[2]=out;rt_collect(s);
    assert(output->length==committed);
    rt_cancelled=0;s->error=0;rt_destroy(s);
    printf("{\"writer_primitive_roots\":\"passed\",\"cancellation\":\"passed\",\"committed_prefix_bytes\":%zu}\n",committed);
}
