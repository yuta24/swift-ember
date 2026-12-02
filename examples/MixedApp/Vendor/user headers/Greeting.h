// Found only through USER_HEADER_SEARCH_PATHS, whose directory name has a
// space in it.
#ifndef GREETING_H
#define GREETING_H

// GREETING is a string literal that reaches this header only through
// GCC_PREPROCESSOR_DEFINITIONS, written there with quotes and escapes. A value
// that is split, re-quoted or truncated on its way to a patch fails here
// instead of compiling into a different string.
#ifndef GREETING
#error "GREETING is not defined: GCC_PREPROCESSOR_DEFINITIONS did not reach this compile"
#endif
_Static_assert(sizeof(GREETING) == sizeof("hi there"),
               "GREETING does not have the value the project defines");

static inline const char *greeting_text(void) { return GREETING; }

#endif
