/*
 * The memory that malloc holds free. haskoin_store_memory.h says why
 * and how to use it.
 */

#include <stdlib.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif

#include "haskoin_store_memory.h"

void haskoin_store_give_back_free_memory(void)
{
#ifdef __GLIBC__
    malloc_trim(0);
#endif
}
