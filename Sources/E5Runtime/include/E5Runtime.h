#pragma once
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct E5Session E5Session;
enum { E5Dimension = 384 };
E5Session *E5Create(const char *weights, const char *tokenizer);
void E5Destroy(E5Session *session);
bool E5Encode(E5Session *session, const char *text, size_t byteCount, float *output);

#ifdef __cplusplus
}
#endif
