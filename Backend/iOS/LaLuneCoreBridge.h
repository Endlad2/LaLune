// SPDX-License-Identifier: Apache-2.0
//
// C ABI for the native iOS tunnel cores.

#ifndef LALUNE_CORE_BRIDGE_H
#define LALUNE_CORE_BRIDGE_H

#include <stdint.h>
#include <stdbool.h>

void *lalune_soar_start(const char *config_json, uint16_t listen_port);
void *lalune_soar_start_routed(const char *config_json, const char *policy_json);
uint16_t lalune_soar_port(void *handle);
void lalune_soar_stop(void *handle);
void *lalune_soar_tun_start(int32_t fd, uint16_t mtu, uint16_t port);
/* DNS IPv4 address in numeric network byte order. */
void *lalune_soar_tun_start_with_dns(int32_t fd, uint16_t mtu, uint16_t port, uint32_t dns_ipv4);
void *lalune_soar_tun_start_routed(int32_t fd, uint16_t mtu, uint16_t port, uint32_t dns_ipv4, const char *password);
bool lalune_soar_tun_running(const void *handle);
void lalune_soar_tun_stop(void *handle);

typedef void (*csqtt_log_callback)(const char* message);

void csqtt_set_log_callback(csqtt_log_callback callback);
const char* csqtt_get_logs(void);
void csqtt_free_logs(char* ptr);
void csqtt_clear_logs(void);

int csqtt_run(
    const char* peer, const char* vk, const char* password, const char* listen,
    int workers, const char* vk_hash_mode, const char* vk_auth_mode,
    const char* captcha_mode, const char* fingerprint, const char* client_ids,
    const char* obfs, const char* turn_transport, const char* srtp_mode,
    uint64_t generation, const char* salt, const char* turn,
    const char* custom_turn_ips, const char* port, bool validate_vk_hashes,
    const char* tun_uds, bool domain_routing, bool exclude_ru_zones,
    bool template_domains, bool domain_whitelist, const char* direct_domains,
    bool ip_routing, bool ip_whitelist, const char* direct_ips, bool exact_workers
);
int csqtt_stop(void);
int csqtt_status(void);

void csqtt219_set_log_callback(csqtt_log_callback callback);
int csqtt219_stop(void);
int csqtt219_run(
    const char* peer, const char* hashes, const char* password, const char* listen,
    int workers, const char* device_id, const char* vk_hash_mode, const char* vk_auth_mode,
    const char* captcha, const char* fingerprint, const char* client_ids, const char* obfs,
    const char* turn_transport, uint64_t generation, const char* salt, const char* turn,
    const char* port, bool allow_hash_redistribution, bool validate_vk_hashes, const char* tun_uds
);

void* jorey_client_start(const char* config_json);
void jorey_client_stop(void* client);

void csqttr_set_log_callback(csqtt_log_callback callback);
const char* csqttr_get_logs(void);
void csqttr_free_logs(char* ptr);
void csqttr_clear_logs(void);

int csqttr_run_extended(
    const char* peer, const char* vk, const char* password, const char* listen,
    int workers, const char* vk_hash_mode, const char* vk_auth_mode,
    const char* captcha_mode, const char* fingerprint, const char* client_ids,
    const char* obfs, const char* turn_transport, const char* srtp_mode,
    uint64_t generation, const char* salt, const char* turn,
    const char* custom_turn_ips, const char* port, bool validate_vk_hashes,
    const char* tun_uds, bool domain_routing, bool exclude_ru_zones,
    bool template_domains, bool domain_whitelist, const char* direct_domains,
    bool ip_routing, bool ip_whitelist, const char* direct_ips, bool exact_workers
);
int csqttr_stop(void);
int csqttr_status(void);

void rovs_set_log_callback(csqtt_log_callback callback);
const char* rovs_get_logs(void);
void rovs_free_logs(char* ptr);
void rovs_clear_logs(void);

int rovs_run_extended(
    const char* peer, const char* vk, const char* password, const char* listen,
    int workers, const char* vk_hash_mode, const char* vk_auth_mode,
    const char* captcha_mode, const char* fingerprint, const char* client_ids,
    const char* obfs, const char* turn_transport, const char* srtp_mode,
    uint64_t generation, const char* salt, const char* turn,
    const char* custom_turn_ips, const char* port, bool validate_vk_hashes,
    const char* tun_uds, bool domain_routing, bool exclude_ru_zones,
    bool template_domains, bool domain_whitelist, const char* direct_domains,
    bool ip_routing, bool ip_whitelist, const char* direct_ips, bool exact_workers
);
int rovs_stop(void);
int rovs_status(void);

int rovs_prepare_session(const char* token);

#endif
