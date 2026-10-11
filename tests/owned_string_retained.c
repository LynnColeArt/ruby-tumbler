#define _GNU_SOURCE
#include "owned_runtime.h"
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include <time.h>
static double cpu(void){struct timespec t;clock_gettime(CLOCK_PROCESS_CPUTIME_ID,&t);return t.tv_sec+t.tv_nsec/1e9;}
static long peak(void){FILE *f=fopen("/proc/self/status","r");assert(f);char line[128];long n=-1;while(fgets(line,sizeof(line),f))if(sscanf(line,"VmHWM: %ld kB",&n)==1)break;fclose(f);return n;}
int main(int argc,char **argv){
    assert(argc==2 && (!strcmp(argv[1],"fixed") || !strcmp(argv[1],"spill")));
    int spill=!strcmp(argv[1],"spill");const RTProgram program={.method_count=1};
    RTState *s=rt_create(&program,0,0);assert(s && !s->error);
    const int count=32768;RTValue *values=malloc((size_t)count*sizeof(*values));assert(values);
    for(int i=0;i<count;++i)values[i]=RT_NIL;
    s->retained[0]=rt_array_new(s,count,values);free(values);assert(!s->error);
    const unsigned char text[]="abcdefghijklmnopqrst";
    s->retained[2]=rt_string_new(s,text,sizeof(text)-1,1);assert(!s->error);
    rt_collect(s);size_t baseline=s->heap_bytes;long rss_before=peak();
    uint64_t allocated=s->allocations,buffers=s->string_buffer_allocations;double start=cpu();
    for(int i=0;i<count;++i){
        s->retained[1]=rt_string_new(s,text,spill?1:sizeof(text)-1,0);
        if(spill)rt_string_push(s,s->retained[1],s->retained[2]);
        assert(!s->error);((RTObject *)s->retained[0])->as.cells.items[i]=s->retained[1];
    }
    double elapsed=cpu()-start;s->retained[1]=RT_NIL;rt_collect(s);
    uint64_t checksum=0;
    for(int i=0;i<count;++i){
        RTObject *o=(RTObject *)((RTObject *)s->retained[0])->as.cells.items[i];assert(o->length==(size_t)(spill?21:20));
        if(spill)assert(o->as.string.bytes[0]=='a' && !memcmp(o->as.string.bytes+1,text,20));
        else assert(!memcmp(o->as.string.bytes,text,20));
        assert(!o->as.string.bytes[o->length]);checksum+=o->length;
    }
    size_t retained=s->heap_bytes-baseline;long rss=peak();
    printf("{\"workload\":\"%s\",\"inline_strings\":%d,\"strings\":%d,\"cpu_seconds\":%.9f,\"managed_allocations\":%llu,\"string_buffer_allocations\":%llu,\"string_spills\":%llu,\"retained_string_bytes\":%zu,\"max_rss_kib\":%ld,\"rss_before_kib\":%ld,\"checksum\":%llu",argv[1],s->inline_strings,count,elapsed,(unsigned long long)(s->allocations-allocated),(unsigned long long)(s->string_buffer_allocations-buffers),(unsigned long long)s->string_spills,retained,rss,rss_before,(unsigned long long)checksum);
    s->retained[0]=RT_NIL;rt_collect(s);assert(s->live_objects==1 && s->heap_bytes==sizeof(RTObject)+sizeof(text));
    assert(!s->roots && !s->depth);puts(",\"reclaimed\":true}");rt_destroy(s);return 0;
}
