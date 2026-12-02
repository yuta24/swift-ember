// Found only through HEADER_SEARCH_PATHS = Vendor/include, a path relative
// to the project directory that a patch compiled elsewhere must not lose.
#ifndef PROBE_CONFIG_H
#define PROBE_CONFIG_H

// Defined only through GCC_PREPROCESSOR_DEFINITIONS. The value is checked as
// well, because a wrong one would otherwise compile without complaint.
#ifndef PROBE_FLAVOR
#error "PROBE_FLAVOR is not defined: GCC_PREPROCESSOR_DEFINITIONS did not reach this compile"
#elif PROBE_FLAVOR != 2
#error "PROBE_FLAVOR does not have the value the project defines"
#endif

#define PROBE_FLAVOR_VALUE PROBE_FLAVOR

static inline int probe_limit(void) { return PROBE_FLAVOR * 10; }

#endif
