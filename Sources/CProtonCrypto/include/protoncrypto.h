#ifndef PROTONCRYPTO_H
#define PROTONCRYPTO_H
// Implemented in Go (crypto/main.go). Both strings are UTF-8 JSON.
// The returned string must be released with PMFree.
extern char *PMCall(char *method, char *args);
extern void PMFree(char *p);
#endif
