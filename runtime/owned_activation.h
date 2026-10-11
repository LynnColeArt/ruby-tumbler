#ifndef TUMBLER_OWNED_ACTIVATION_H
#define TUMBLER_OWNED_ACTIVATION_H
#include "owned_runtime.h"
/* Compiler-private bridges shared by bytecode and native instruction lowering.
 * They preserve live dispatch and may collect or raise; generated frames root
 * live values before calling them. No bridge may replay completed effects. */
void rt_fail(RTState *, int, const char *);
RTValue rt_operator(RTState *, int, RTValue, RTValue);
RTValue rt_environment(RTState *, unsigned, int, const RTValue *);
RTValue rt_callback(RTState *, RTValue, int, const RTValue *);
RTValue rt_block_proc(RTState *, RTValue);
RTValue *rt_binding(RTValue *);
RTValue rt_borrowed_invoke(RTState *, const RTInstruction *, RTValue *, RTValue);
RTValue rt_borrowed_call(RTState *, const RTInstruction *, RTValue **, const RTValue *, RTValue);
RTValue rt_borrowed_send(RTState *, const RTInstruction *, RTValue, RTValue **, const RTValue *, RTValue);
int rt_object_leaf_steps(RTState *, int, const int *);
#endif
