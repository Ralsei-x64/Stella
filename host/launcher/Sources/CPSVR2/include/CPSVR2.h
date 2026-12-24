#pragma once

// Start one private USB/IP endpoint for the lifetime of the VM process.
// Returns errno on failure. Status is delivered on the worker thread.
enum { PSVR2_WAITING, PSVR2_BUSY, PSVR2_CONNECTED };
// Counts of pose and status reports and total received MiB per second.
// No sensor readings or camera contents are included.
typedef void (*psvr2_rates)(double poses, double reports, double mib);
int psvr2_start(const char *socket_path, psvr2_rates rates, void (*status)(int));
