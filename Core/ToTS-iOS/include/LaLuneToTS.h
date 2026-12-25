// SPDX-License-Identifier: Apache-2.0
#pragma once
#include <stdint.h>

typedef struct LaluneTotsHandle LaluneTotsHandle;
typedef struct LaluneTotsNetwork {
    uint8_t tunnel_ipv4[4];
    uint16_t route_count;
    uint8_t routes[256][4];
    uint16_t mtu;
} LaluneTotsNetwork;

// The bridge duplicates fd; the caller retains ownership of fd.
LaluneTotsHandle *lalune_tots_start(const char *uri, const char *settings, int32_t fd);
// Start with a pre-derived 32-byte packet key (host-side Argon2id).
LaluneTotsHandle *lalune_tots_start_with_key(const char *uri, const char *settings, int32_t fd, const uint8_t *key);
// Derives the 32-byte packet key in the host process. Returns 0 on success.
int32_t lalune_tots_derive_key(const char *uri, uint8_t *out);
// Reads the tunnel IPv4/MTU without starting workers. Returns 0 on success.
int32_t lalune_tots_inspect(const char *uri, const char *settings, LaluneTotsNetwork *out);
// 0=starting, 1=ready, -1=failed. 'out' may be null.
int32_t lalune_tots_poll(LaluneTotsHandle *handle, LaluneTotsNetwork *out);
// Consumes handle. All calls on a given handle must be serialized.
void lalune_tots_stop(LaluneTotsHandle *handle);
// Returns and clears buffered ToTS diagnostics. Free with lalune_tots_logs_free.
char *lalune_tots_take_logs(void);
void lalune_tots_logs_free(char *logs);

static inline uint32_t lalune_tots_route(const LaluneTotsNetwork *network, uint16_t index) {
    const uint8_t *ip = network->routes[index];
    return ((uint32_t)ip[0] << 24) | ((uint32_t)ip[1] << 16) | ((uint32_t)ip[2] << 8) | ip[3];
}
