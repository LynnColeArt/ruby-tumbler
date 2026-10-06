#define _GNU_SOURCE
#include "owned_runtime.h"
#include <assert.h>
#include <string.h>
#include <stdlib.h>
#define main stream_fixture_cli
#ifndef TUMBLER_STREAM_PROGRAM
#define TUMBLER_STREAM_PROGRAM "../build/owned-stream/program.c"
#endif
#include TUMBLER_STREAM_PROGRAM
#undef main

/* A synchronous consumer acknowledgement is the backpressure boundary. This
 * local diagnostic transport is not a network server or a production ABI. */
static RTValue deliver(RTState *s, void *unused, int argc, const RTValue *args){
    (void)unused;assert(argc==1);
    printf("{\"delivery\":true,\"string\":%s,\"hex\":\"",rt_value_kind(args[0],RT_STRING)?"true":"false");
    if(rt_value_kind(args[0],RT_STRING)){
        RTObject *o=(RTObject *)args[0];
        for(size_t i=0;i<o->length;++i)printf("%02x",o->as.string.bytes[i]);
    }
    puts("\"}");fflush(stdout);
    char ack[64];
    if(!fgets(ack,sizeof(ack),stdin) || !strcmp(ack,"fail\n"))s->error=4;
    else if(!strcmp(ack,"collect\n"))rt_collect(s);
    else if(strcmp(ack,"ok\n"))s->error=4;
    return RT_NIL;
}
static void completion(RTState *s){
    RTObject *body=(RTObject *)s->retained[0];
    printf("{\"complete\":true,\"error\":%d,\"closed\":%lld,\"released\":%s,\"depth\":%d,\"roots\":%s,\"events\":[",s->error,(long long)rt_unbox(body->as.cells.items[0]),body->as.cells.items[2]==RT_NIL?"true":"false",s->depth,s->roots?"true":"false");
    RTObject *events=(RTObject *)body->as.cells.items[1];
    for(size_t i=0;i<events->length;++i){
        if(i)putchar(',');RTValue v=events->as.cells.items[i];
        if(rt_small(v))printf("%lld",(long long)rt_unbox(v));
        else{RTObject *o=(RTObject *)v;putchar('"');fwrite(o->as.string.bytes,1,o->length,stdout);putchar('"');}
    }
    puts("]}");fflush(stdout);
    s->error=0;s->error_name=NULL;
}
int main(int argc,char **argv){
    int native=argc<2 || strcmp(argv[1],"generic");
    RTState *s=rt_create(&program,native,1);assert(s && !s->error);
    s->escape_enabled=native && (argc<2 || strcmp(argv[1],"heap-closures"));
    s->borrow_enabled=s->escape_enabled && (argc<2 || strcmp(argv[1],"heap-calls"));
    s->activation_enabled=argc>1 && !strcmp(argv[1],"native-blocks")?1:argc>1 && (!strcmp(argv[1],"block-vm") || !strcmp(argv[1],"heap-calls") || !strcmp(argv[1],"heap-closures"))?0:2;
    s->inline_cells=argc>1 && !strcmp(argv[1],"inline")?1:argc>1 && !strcmp(argv[1],"inline-small")?2:0;
    s->gc_stress=argc>2;int fail=-1,close_fail=0;
    char *line=NULL;size_t capacity=0;
    while(getline(&line,&capacity,stdin)>0){
        char *cmd=strtok(line," \n");if(!cmd)continue;
        if(!strcmp(cmd,"quit"))break;
        if(!strcmp(cmd,"open")){
            char *hex=strtok(NULL," \n");char *n=strtok(NULL," \n");char *f=strtok(NULL," \n");char *c=strtok(NULL," \n");
            assert(hex && n && f && c);size_t size=strlen(hex)/2;unsigned char *bytes=malloc(size+1);assert(bytes);
            for(size_t i=0;i<size;++i){unsigned byte;assert(sscanf(hex+i*2,"%2x",&byte)==1);bytes[i]=(unsigned char)byte;}
            RTValue value=rt_string_new(s,bytes,size,0);free(bytes);
            s->retained[2]=value;
            RTValue args[]={value,rt_box(strtol(n,NULL,10))};s->retained[0]=rt_invoke(s,rt_find_method(s,"count"),2,args,1);s->retained[2]=RT_NIL;
            s->retained[1]=rt_host_callback_new(s,deliver,NULL,s->retained[0]);
            fail=atoi(f);close_fail=atoi(c);assert(!s->error);completion(s);
        }else if(!strcmp(cmd,"invalid")){
            RTValue item=rt_box(1);s->retained[2]=rt_array_new(s,1,&item);
            RTValue args[]={s->retained[2],rt_array_new(s,0,NULL)};
            s->retained[0]=rt_invoke(s,rt_find_method(s,"resource"),2,args,1);s->retained[2]=RT_NIL;
            s->retained[1]=rt_host_callback_new(s,deliver,NULL,s->retained[0]);completion(s);
        }else if(!strcmp(cmd,"each")){
            RTValue args[]={s->retained[0],rt_box(fail)};
            rt_invoke_block(s,rt_find_method(s,"bridge"),2,args,1,s->retained[1]);completion(s);
        }else if(!strcmp(cmd,"close")){
            RTValue args[]={s->retained[0],close_fail?RT_TRUE:RT_FALSE};
            rt_invoke(s,rt_find_method(s,"close"),2,args,1);rt_collect(s);completion(s);
        }else assert(0);
    }
    free(line);rt_destroy(s);return 0;
}
