#ifndef TUMBLER_OWNED_HTTP_H
#define TUMBLER_OWNED_HTTP_H
#include "owned_runtime.h"
/* Prototype: one blocking localhost worker, HTTP/1.1 connection-close,
 * fixed-length buffered requests, enumerable Rack bodies. No deployment ABI. */
int rt_http_main(const RTProgram *,int,char **);
#endif
