#ifndef NVME_SMART_BRIDGE_H
#define NVME_SMART_BRIDGE_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char bsd_name[64];
    char model[128];
    char serial_number[128];
    char firmware_revision[64];
    char protocol_name[64];
    char location_name[64];
    uint64_t capacity_bytes;
    uint32_t block_size;
    bool is_internal;
    bool is_solid_state;
    bool is_removable;
    bool has_nvme_smart;

    // NVMe SMART Log Page 0x02 fields
    uint8_t critical_warning;
    uint16_t temperature_kelvin;
    uint8_t available_spare;
    uint8_t available_spare_threshold;
    uint8_t percentage_used;

    uint64_t data_units_read_lo;
    uint64_t data_units_read_hi;
    uint64_t data_units_written_lo;
    uint64_t data_units_written_hi;
    uint64_t host_read_commands_lo;
    uint64_t host_read_commands_hi;
    uint64_t host_write_commands_lo;
    uint64_t host_write_commands_hi;
    uint64_t controller_busy_time_lo;
    uint64_t controller_busy_time_hi;
    uint64_t power_cycles_lo;
    uint64_t power_cycles_hi;
    uint64_t power_on_hours_lo;
    uint64_t power_on_hours_hi;
    uint64_t unsafe_shutdowns_lo;
    uint64_t unsafe_shutdowns_hi;
    uint64_t media_errors_lo;
    uint64_t media_errors_hi;
    uint64_t error_info_log_entries_lo;
    uint64_t error_info_log_entries_hi;

    // Extended NVMe SMART fields from RESERVED2
    uint32_t warning_temp_time;
    uint32_t critical_temp_time;
    uint16_t temp_sensors_kelvin[8];

    // Extra info
    uint16_t pci_vendor_id;
    bool is_usb_mass_storage;
    uint16_t usb_vendor_id;
    uint16_t usb_product_id;
    uint32_t usb_location_id;
    char smart_error_message[256];
} NativeDiskInfo;

typedef struct {
    NativeDiskInfo *disks;
    int count;
} NativeDiskList;

/// Enumerate all whole physical disks via IOKit and read native NVMe SMART data where supported.
NativeDiskList native_enumerate_disks(void);

/// Free the list allocated by native_enumerate_disks.
void native_free_disk_list(NativeDiskList list);

#ifdef __cplusplus
}
#endif

#endif /* NVME_SMART_BRIDGE_H */
