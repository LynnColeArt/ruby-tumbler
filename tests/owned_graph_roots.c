#include "owned_runtime.h"
#include <assert.h>
#include <string.h>

/* These operands deliberately have no VM or external roots. Each allocating
 * primitive must publish its own inputs before triggering collection. */
int main(void) {
    static const RTDefinition definition = {.name="probe"};
    static const RTNative native = {0};
    static const RTProgram program = {.method_count=1,.definitions=&definition,.native=&native,.owner="Probe"};
    for(int layout=0;layout<2;++layout) {
        RTState *s=rt_create(&program,0,0); assert(s); s->inline_cells=layout;
        RTValue owners[2]={rt_hash_new(s,1),RT_NIL};
        RTRoot root={s->roots,owners,2}; s->roots=&root;
        RTValue key=rt_string_new(s,(const unsigned char *)"dynamic-key",11,0);
        RTValue value=rt_string_new(s,(const unsigned char *)"value",5,0);
        s->gc_stress=1;
        rt_hash_set(s,owners[0],key,value); assert(!s->error);
        RTObject *hash=(RTObject *)owners[0];assert(hash->length==1);
        RTObject *copy=(RTObject *)hash->as.cells.items[0];
        assert(copy->frozen && copy->length==11 && !memcmp(copy->as.string.bytes,"dynamic-key",11));
        rt_collect(s);
        assert(((RTObject *)hash->as.cells.items[1])->length==5);
        s->gc_stress=0;
        RTValue items[2]={rt_string_new(s,(const unsigned char *)"a",1,0),rt_string_new(s,(const unsigned char *)"b",1,0)};
        s->gc_stress=1;
        owners[1]=rt_array_new(s,2,items);assert(!s->error);
        RTValue appended=rt_string_new(s,(const unsigned char *)"c",1,0);
        rt_builtin(s,RT_B_PUSH,owners[1],1,&appended);assert(!s->error);
        rt_collect(s);
        RTObject *array=(RTObject *)owners[1];assert(array->length==3);
        for(size_t i=0;i<3;++i)assert(((RTObject *)array->as.cells.items[i])->as.string.bytes[0]==(unsigned char)('a'+i));
        s->roots=root.previous;rt_destroy(s);
    }
    puts("{\"primitive_operand_roots\":\"passed\",\"layouts\":2}");
}
