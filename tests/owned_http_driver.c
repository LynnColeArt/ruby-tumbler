#define main generated_cli
#include HTTP_PROGRAM
#undef main
#include "owned_http.h"
int main(int argc,char **argv){return rt_http_main(&program,argc,argv);}
