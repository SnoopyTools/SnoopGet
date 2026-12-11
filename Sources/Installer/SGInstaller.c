// On-device IPA installer built on idevice (https://github.com/jkcoxson/idevice).
#include "SGInstaller.h"
#include "idevice.h"

#include <arpa/inet.h>
#include <pthread.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHUNK (1024 * 1024)

void sg_free(char *p) { free(p); }

static char *errf(const char *what, IdeviceFfiError *e) {
    char *out = NULL;
    if (e) {
        asprintf(&out, "%s: [%d] %s", what, e->code, e->message ? e->message : "unknown error");
        idevice_error_free(e);
    } else {
        asprintf(&out, "%s", what);
    }
    return out;
}

static char *make_provider(const char *pairing_path, const char *device_ip,
                           IdeviceProviderHandle **provider) {
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons(LOCKDOWN_PORT);
    if (inet_pton(AF_INET, device_ip, &addr.sin_addr) != 1)
        return errf("Invalid device IP", NULL);

    IdevicePairingFile *pf = NULL;
    IdeviceFfiError *e = idevice_pairing_file_read(pairing_path, &pf);
    if (e) return errf("Couldn't read pairing file", e);

    e = idevice_tcp_provider_new((const idevice_sockaddr *)&addr, pf, "SnoopGet", provider);
    if (e) {
        idevice_pairing_file_free(pf);
        return errf("Couldn't create connection", e);
    }
    return NULL;
}

// ---- heartbeat --------------------------------------------------------
// Over network (VPN) connections lockdownd drops service connections unless
// the host keeps a heartbeat going - SideStore and StikDebug run one too.

static pthread_mutex_t hb_lock = PTHREAD_MUTEX_INITIALIZER;
static int hb_running = 0;

static void *hb_main(void *arg) {
    HeartbeatClientHandle *client = (HeartbeatClientHandle *)arg;
    uint64_t interval = 15;
    for (;;) {
        uint64_t next = 0;
        IdeviceFfiError *e = heartbeat_get_marco(client, interval, &next);
        if (e) { idevice_error_free(e); break; }
        interval = next + 5;
        e = heartbeat_send_polo(client);
        if (e) { idevice_error_free(e); break; }
    }
    heartbeat_client_free(client);
    pthread_mutex_lock(&hb_lock);
    hb_running = 0;
    pthread_mutex_unlock(&hb_lock);
    return NULL;
}

static char *ensure_heartbeat(const char *pairing_path, const char *device_ip) {
    pthread_mutex_lock(&hb_lock);
    if (hb_running) { pthread_mutex_unlock(&hb_lock); return NULL; }
    hb_running = 1;
    pthread_mutex_unlock(&hb_lock);

    IdeviceProviderHandle *provider = NULL;
    char *err = make_provider(pairing_path, device_ip, &provider);
    HeartbeatClientHandle *client = NULL;
    if (!err) {
        IdeviceFfiError *e = heartbeat_connect(provider, &client);
        if (e) err = errf("Couldn't start heartbeat (is the VPN on?)", e);
        idevice_provider_free(provider);
    }
    if (!err) {
        pthread_t t;
        if (pthread_create(&t, NULL, hb_main, client) != 0) {
            heartbeat_client_free(client);
            err = errf("Couldn't start heartbeat thread", NULL);
        } else {
            pthread_detach(t);
            usleep(500 * 1000); // let lockdownd register the host
            return NULL;
        }
    }
    pthread_mutex_lock(&hb_lock);
    hb_running = 0;
    pthread_mutex_unlock(&hb_lock);
    return err;
}

char *sg_check_connection(const char *pairing_path, const char *device_ip) {
    IdeviceProviderHandle *provider = NULL;
    char *err = ensure_heartbeat(pairing_path, device_ip);
    if (err) return err;
    err = make_provider(pairing_path, device_ip, &provider);
    if (err) return err;
    InstallationProxyClientHandle *ip = NULL;
    IdeviceFfiError *e = installation_proxy_connect(provider, &ip);
    if (e) err = errf("Can't reach the device (is the VPN on?)", e);
    if (ip) installation_proxy_client_free(ip);
    if (!err) {
        // Prove the file service actually answers, not just connects.
        AfcClientHandle *afc = NULL;
        e = afc_client_connect(provider, &afc);
        if (e) err = errf("Installer OK, but file service won't connect", e);
        else {
            AfcFileInfo info;
            memset(&info, 0, sizeof(info));
            e = afc_get_file_info(afc, "/", &info);
            if (e) err = errf("Installer OK, but file service dropped the request", e);
            else afc_file_info_free(&info);
            afc_client_free(afc);
        }
    }
    idevice_provider_free(provider);
    return err;
}

typedef struct { sg_progress_fn fn; void *ctx; } cb_ctx;

static void install_cb(uint64_t percent, void *c) {
    cb_ctx *cc = (cb_ctx *)c;
    if (cc->fn) cc->fn(0.8 + 0.2 * ((double)percent / 100.0), "Installing", cc->ctx);
}

char *sg_install_ipa(const char *ipa_path, const char *pairing_path,
                     const char *device_ip, const char *staging_name,
                     const char *bundle_id,
                     sg_progress_fn progress, void *ctx) {
    IdeviceProviderHandle *provider = NULL;
    AfcClientHandle *afc = NULL;
    AfcFileHandle *file = NULL;
    InstallationProxyClientHandle *inst = NULL;
    FILE *in = NULL;
    uint8_t *buf = NULL;
    char *err = NULL;
    IdeviceFfiError *e = NULL;
    plist_t opts = NULL;
    char dest[512];
    // AFC paths are relative to the Media jail (no leading slash), as idevice does.
    snprintf(dest, sizeof(dest), "PublicStaging/%s", staging_name);

    if ((err = ensure_heartbeat(pairing_path, device_ip))) goto done;
    if ((err = make_provider(pairing_path, device_ip, &provider))) goto done;

    if (progress) progress(0, "Connecting", ctx);
    e = afc_client_connect(provider, &afc);
    if (e) { err = errf("Can't reach the device's file service (is the VPN on?)", e); goto done; }

    // Only create PublicStaging if it's missing; a failed mkdir can leave the
    // AFC stream unusable.
    {
        AfcFileInfo info;
        memset(&info, 0, sizeof(info));
        e = afc_get_file_info(afc, "PublicStaging", &info);
        if (e) {
            idevice_error_free(e);
            e = afc_make_directory(afc, "PublicStaging");
            if (e) { err = errf("Couldn't create PublicStaging", e); goto done; }
        } else {
            afc_file_info_free(&info);
        }
    }

    in = fopen(ipa_path, "rb");
    if (!in) { err = errf("Couldn't open the IPA", NULL); goto done; }
    fseek(in, 0, SEEK_END);
    long total = ftell(in);
    fseek(in, 0, SEEK_SET);

    e = afc_file_open(afc, dest, AfcWrOnly, &file);
    if (e) {
        // Retry once on a fresh AFC connection.
        idevice_error_free(e);
        afc_client_free(afc);
        afc = NULL;
        e = afc_client_connect(provider, &afc);
        if (e) { err = errf("Can't reconnect to the device's file service", e); goto done; }
        e = afc_file_open(afc, dest, AfcWrOnly, &file);
        if (e) { err = errf("Couldn't create staging file", e); goto done; }
    }

    buf = malloc(CHUNK);
    if (!buf) { err = errf("Out of memory", NULL); goto done; }
    long sent = 0;
    size_t n;
    while ((n = fread(buf, 1, CHUNK, in)) > 0) {
        e = afc_file_write(file, buf, n);
        if (e) { err = errf("Upload failed", e); goto done; }
        sent += (long)n;
        if (progress && total > 0) progress(0.8 * (double)sent / (double)total, "Copying", ctx);
    }
    e = afc_file_close(file);
    file = NULL;
    if (e) { err = errf("Upload failed while closing", e); goto done; }

    if (progress) progress(0.8, "Installing", ctx);
    e = installation_proxy_connect(provider, &inst);
    if (e) { err = errf("Can't reach the installer service", e); goto done; }

    if (bundle_id && *bundle_id) {
        opts = plist_new_dict();
        plist_dict_set_item(opts, "CFBundleIdentifier", plist_new_string(bundle_id));
    }
    cb_ctx cc = { progress, ctx };
    e = installation_proxy_install_with_callback(inst, dest, opts, install_cb, &cc);
    if (e) { err = errf("iOS refused the install", e); goto done; }
    if (progress) progress(1, "Installed", ctx);

done:
    if (file) { IdeviceFfiError *x = afc_file_close(file); if (x) idevice_error_free(x); }
    if (afc) {
        IdeviceFfiError *x = afc_remove_path(afc, dest);
        if (x) idevice_error_free(x);
        afc_client_free(afc);
    }
    if (inst) installation_proxy_client_free(inst);
    if (provider) idevice_provider_free(provider);
    if (in) fclose(in);
    if (opts) plist_free(opts);
    free(buf);
    return err;
}
