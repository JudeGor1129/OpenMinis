#pragma once
// Negative = failure, otherwise returned byte count (no NUL required).
int MPIsolateRun(const char *code, const char *payload, char *out);
int MPIsolateRunDetailed(const char *code, const char *payload, char *out, int *line);
int MPIsolateTest(void);
