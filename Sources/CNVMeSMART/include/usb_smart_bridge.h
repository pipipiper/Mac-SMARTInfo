#ifndef USB_SMART_BRIDGE_H
#define USB_SMART_BRIDGE_H

#include "nvme_smart_bridge.h"
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint8_t id;
    uint16_t flags;
    uint8_t current_value;
    uint8_t worst_value;
    uint8_t threshold;
    uint8_t raw_bytes[6];
    uint64_t raw_u48;
} USBSmartATAEntry;

typedef struct {
    bool success;
    bool is_nvme;
    bool is_ata;
    char bridge_protocol[64];

    uint16_t usb_vendor_id;
    uint16_t usb_product_id;
    uint32_t usb_location_id;

    char model[128];
    char serial_number[128];
    char firmware_revision[64];

    // Populated when is_nvme == true
    NativeDiskInfo nvme_info;

    // Populated when is_ata == true
    bool ata_smart_passed_known;
    bool ata_smart_passed;
    int ata_attr_count;
    USBSmartATAEntry ata_attrs[64];

    char error_message[512];
} USBSmartResult;

/// Resolve USB VID, PID, and Location ID from a BSD disk name (e.g. "disk4").
bool usb_resolve_device_for_bsd(
    const char *bsd_name,
    uint16_t *out_vid,
    uint16_t *out_pid,
    uint32_t *out_location_id
);

/// Read S.M.A.R.T. health data from a USB mass-storage disk by temporarily unmounting,
/// capturing the USB device via IOKit, querying NVMe (Realtek) or SATA (SAT) passthrough
/// over USB Bulk-Only Transport, and releasing the device back to macOS.
/// Requires root privileges (or com.apple.vm.device-access entitlement).
USBSmartResult usb_read_smart_for_disk(const char *bsd_name, uint32_t hint_location_id);

/// Privileged half of split-privilege USB S.M.A.R.T. passthrough:
/// Unmounts all volumes on bsd_name, captures the USB device (detaching macOS storage driver),
/// writes a JSON readiness file to ready_path, waits until done_path appears (or timeout_sec),
/// and unconditionally re-enumerates the device back to macOS kernel drivers.
/// Returns 0 on normal capture+release, non-zero on error (with message in err_buf).
int usb_capture_and_hold_for_disk(
    const char *bsd_name,
    uint32_t hint_location_id,
    const char *ready_path,
    const char *done_path,
    int timeout_sec,
    char *err_buf,
    size_t err_buf_len
);

/// User-session half of split-privilege USB S.M.A.R.T. passthrough:
/// Opens the already-captured IOUSBHostInterface in the caller's GUI user session (auid=501)
/// so macOS TCC kTCCServiceSystemPolicyRemovableVolumes can prompt/authorize cleanly,
/// reads NVMe (Realtek 0xE4) or SATA (SAT 0x85) S.M.A.R.T. data, and closes the interface.
USBSmartResult usb_read_smart_on_captured_location(
    uint32_t location_id,
    uint16_t hint_vid,
    uint16_t hint_pid
);

#ifdef __cplusplus
}
#endif

#endif /* USB_SMART_BRIDGE_H */
