#include "owned_runtime.h"
#include <assert.h>
#define main stream_fixture_cli
#include "../build/owned-stream/program.c"
#undef main
static RTValue cancel_after_chunk(RTState *s,void *context,int argc,const RTValue *args){
    assert(argc==1); RTValue retained=*(RTValue *)context;
    rt_builtin(s,RT_B_PUSH,retained,1,args);rt_collect(s);
    rt_cancelled=1;return RT_NIL;
}
int main(void){
    for(int mode=0;mode<2;++mode){
        RTState *s=rt_create(&program,1,1);assert(s && !s->error);s->escape_enabled=mode;s->gc_stress=1;
        s->retained[2]=rt_string_new(s,(const unsigned char *)"abc",3,0);
        RTValue args[]={s->retained[2],rt_box(3)};
        s->retained[0]=rt_invoke(s,rt_find_method(s,"count"),2,args,1);assert(!s->error);
        s->retained[3]=rt_array_new(s,0,NULL);RTValue received=s->retained[3];
        s->retained[1]=rt_host_callback_new(s,cancel_after_chunk,&received,received);
        s->retained[2]=s->retained[3]=RT_NIL;
        RTValue body=s->retained[0];rt_invoke_block(s,rt_find_method(s,"delivered"),1,&body,1,s->retained[1]);
        assert(s->error==8 && !s->roots && !s->depth && !s->cleanup_depth);
        RTObject *resource=(RTObject *)body;
        assert(resource->as.cells.items[0]==rt_box(1) && resource->as.cells.items[2]==RT_NIL);
        rt_collect(s);RTObject *chunks=(RTObject *)received;assert(chunks->length==1);
        RTObject *chunk=(RTObject *)chunks->as.cells.items[0];assert(chunk->length==3 && chunk->as.string.bytes[0]=='a');
        rt_cancelled=0;s->error=0;s->retained[0]=s->retained[1]=RT_NIL;rt_collect(s);
        assert(s->live_objects==(size_t)program.literal_count);rt_destroy(s);
    }
    puts("{\"cancel_close_and_retained_chunk\":\"passed\",\"controls\":[\"heap\",\"stack\"]}");
}
