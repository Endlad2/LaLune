// SPDX-License-Identifier: Apache-2.0
#pragma once
#include <stdint.h>

typedef struct LaluneTotsHandle LaluneTotsHandle;
typedef struct LaluneTotsNetwork {
    uint8_t tunnel_ipv4[4];
    uint8_t relay_ipv4[4];
    uint16_t mtu;
} LaluneTotsNetwork;

// The bridge duplicates fd; the caller retains ownership of fd.
LaluneTotsHandle *lalune_tots_start(const char *uri, int32_t fd);
// 0=starting, 1=ready, -1=failed. 'out' may be null.
int32_t lalune_tots_poll(LaluneTotsHandle *handle, LaluneTotsNetwork *out);
// Consumes handle. All calls on a given handle must be serialized.
void lalune_tots_stop(LaluneTotsHandle *handle);
