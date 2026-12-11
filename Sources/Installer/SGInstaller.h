#ifndef SG_INSTALLER_H
#define SG_INSTALLER_H

#include <stdint.h>

/// Progress callback: fraction 0...1, stage is a short static label.
typedef void (*sg_progress_fn)(double fraction, const char *stage, void *ctx);

/// Installs an IPA as-is (no re-signing) through the device's own
/// installation_proxy, reached over the loopback VPN with a pairing file -
/// the same route iMazing/ideviceinstaller use, but from the phone itself.
/// Returns NULL on success, or a malloc'd error string (free with sg_free).
char *sg_install_ipa(const char *ipa_path, const char *pairing_path,
                     const char *device_ip, const char *staging_name,
                     const char *bundle_id,
                     sg_progress_fn progress, void *ctx);

/// Quick check that the VPN + pairing file reach lockdown. NULL = OK.
char *sg_check_connection(const char *pairing_path, const char *device_ip);

void sg_free(char *p);

#endif
