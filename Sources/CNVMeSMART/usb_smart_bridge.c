#include "usb_smart_bridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOBSD.h>
#include <IOKit/usb/IOUSBLib.h>
#include <IOKit/usb/USB.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

#pragma pack(push, 1)
typedef struct {
    uint32_t dCBWSignature;          // 0x43425355 'USBC'
    uint32_t dCBWTag;
    uint32_t dCBWDataTransferLength;
    uint8_t bmCBWFlags;              // 0x80 = Data-In, 0x00 = Data-Out
    uint8_t bCBWLUN;
    uint8_t bCBWCBLength;
    uint8_t CBWCB[16];
} USB_BOT_CBW;

typedef struct {
    uint32_t dCSWSignature;          // 0x53425355 'USBS'
    uint32_t dCSWTag;
    uint32_t dCSWDataResidue;
    uint8_t bCSWStatus;              // 0 = Passed, 1 = Failed, 2 = Phase Error
} USB_BOT_CSW;
#pragma pack(pop)

#define USB_BOT_CBW_SIGNATURE 0x43425355u
#define USB_BOT_CSW_SIGNATURE 0x53425355u

typedef struct {
    IOUSBInterfaceInterface800 **intf;
    uint8_t intf_number;
    uint8_t bulk_in_pipe;
    uint8_t bulk_out_pipe;
    uint32_t tag_counter;
} USBTransport;

static void trim_ascii(char *str) {
    if (!str) return;
    size_t len = strlen(str);
    while (len > 0 && (str[len - 1] == ' ' || str[len - 1] == '\t' || str[len - 1] == '\r' || str[len - 1] == '\n')) {
        str[--len] = '\0';
    }
    char *start = str;
    while (*start == ' ' || *start == '\t') {
        start++;
    }
    if (start != str) {
        memmove(str, start, strlen(start) + 1);
    }
}

static void copy_ascii_field(const uint8_t *src, size_t src_len, char *dest, size_t dest_size) {
    if (!src || !dest || dest_size == 0) return;
    size_t n = src_len < (dest_size - 1) ? src_len : (dest_size - 1);
    memcpy(dest, src, n);
    dest[n] = '\0';
    trim_ascii(dest);
}

static void copy_ata_swapped_ascii(const uint8_t *words_bytes, size_t byte_len, char *dest, size_t dest_size) {
    if (!words_bytes || !dest || dest_size == 0) return;
    size_t max_copy = byte_len < (dest_size - 1) ? byte_len : (dest_size - 1);
    size_t i = 0;
    for (; i + 1 < max_copy; i += 2) {
        dest[i] = (char)words_bytes[i + 1];
        dest[i + 1] = (char)words_bytes[i];
    }
    if (i < max_copy) {
        dest[i] = (char)words_bytes[i];
        i++;
    }
    dest[i] = '\0';
    trim_ascii(dest);
}

static bool get_cf_u64(CFTypeRef ref, uint64_t *out) {
    if (!ref || !out) return false;
    if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
        int64_t val = 0;
        if (CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt64Type, &val)) {
            *out = (uint64_t)val;
            return true;
        }
    }
    return false;
}

static int run_diskutil_cmd(const char *subcmd, const char *disk_dev) {
    pid_t pid = 0;
    const char *argv[] = {"/usr/sbin/diskutil", subcmd, disk_dev, NULL};

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", 1, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", 1, 0);

    int spawn_err = posix_spawn(&pid, "/usr/sbin/diskutil", &actions, NULL, (char *const *)argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (spawn_err != 0) {
        return -1;
    }

    int status = 0;
    if (waitpid(pid, &status, 0) < 0) {
        return -1;
    }
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    return -1;
}

bool usb_resolve_device_for_bsd(
    const char *bsd_name,
    uint16_t *out_vid,
    uint16_t *out_pid,
    uint32_t *out_location_id
) {
    if (!bsd_name || bsd_name[0] == '\0') return false;

    CFMutableDictionaryRef matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsd_name);
    if (!matching) return false;

    io_registry_entry_t current = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (current == IO_OBJECT_NULL) return false;

    bool found = false;
    int depth = 0;
    while (current != IO_OBJECT_NULL && depth < 20) {
        io_name_t className;
        if (IOObjectGetClass(current, className) == KERN_SUCCESS) {
            if (strcmp(className, "IOUSBHostDevice") == 0 || strcmp(className, "IOUSBDevice") == 0) {
                CFMutableDictionaryRef props = NULL;
                if (IORegistryEntryCreateCFProperties(current, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props != NULL) {
                    uint64_t vid = 0, pid = 0, loc = 0;
                    bool has_loc = get_cf_u64(CFDictionaryGetValue(props, CFSTR("locationID")), &loc);
                    get_cf_u64(CFDictionaryGetValue(props, CFSTR("idVendor")), &vid);
                    get_cf_u64(CFDictionaryGetValue(props, CFSTR("idProduct")), &pid);
                    CFRelease(props);

                    if (has_loc && loc != 0) {
                        if (out_vid) *out_vid = (uint16_t)vid;
                        if (out_pid) *out_pid = (uint16_t)pid;
                        if (out_location_id) *out_location_id = (uint32_t)loc;
                        found = true;
                        IOObjectRelease(current);
                        break;
                    }
                }
            }
        }

        io_registry_entry_t parent = IO_OBJECT_NULL;
        kern_return_t kr = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent);
        IOObjectRelease(current);
        if (kr != KERN_SUCCESS || parent == IO_OBJECT_NULL) {
            break;
        }
        current = parent;
        depth++;
    }

    return found;
}

static io_service_t find_usb_service_by_location(uint32_t target_location_id) {
    const char *classes[] = {"IOUSBHostDevice", kIOUSBDeviceClassName};
    for (int c = 0; c < 2; c++) {
        CFMutableDictionaryRef matching = IOServiceMatching(classes[c]);
        if (!matching) continue;

        io_iterator_t iter = IO_OBJECT_NULL;
        kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter);
        if (kr != KERN_SUCCESS || iter == IO_OBJECT_NULL) continue;

        io_service_t svc;
        while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
            CFTypeRef locRef = IORegistryEntryCreateCFProperty(svc, CFSTR("locationID"), kCFAllocatorDefault, 0);
            uint64_t loc = 0;
            bool ok = get_cf_u64(locRef, &loc);
            if (locRef) CFRelease(locRef);
            if (ok && (uint32_t)loc == target_location_id) {
                IOObjectRelease(iter);
                return svc;
            }
            IOObjectRelease(svc);
        }
        IOObjectRelease(iter);
    }
    return IO_OBJECT_NULL;
}

static IOUSBDeviceInterface650 **create_usb_device_interface(io_service_t service, kern_return_t *out_kr) {
    IOCFPlugInInterface **plugIn = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(
        service,
        kIOUSBDeviceUserClientTypeID,
        kIOCFPlugInInterfaceID,
        &plugIn,
        &score
    );
    if (out_kr) *out_kr = kr;
    if (kr != kIOReturnSuccess || !plugIn) {
        return NULL;
    }

    IOUSBDeviceInterface650 **dev = NULL;
    HRESULT hr = (*plugIn)->QueryInterface(
        plugIn,
        CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID650),
        (LPVOID *)&dev
    );
    // Important (per libusb darwin_usb.c): Release plugin instead of IODestroyPlugInInterface
    (*plugIn)->Release(plugIn);
    if (hr != S_OK) {
        return NULL;
    }
    return dev;
}

static IOUSBInterfaceInterface800 **create_usb_interface_interface(
    io_service_t service,
    kern_return_t *out_kr,
    HRESULT *out_hr
) {
    IOCFPlugInInterface **plugIn = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(
        service,
        kIOUSBInterfaceUserClientTypeID,
        kIOCFPlugInInterfaceID,
        &plugIn,
        &score
    );
    if (out_kr) *out_kr = kr;
    if (kr != kIOReturnSuccess || !plugIn) {
        return NULL;
    }

    IOUSBInterfaceInterface800 **intf = NULL;
    HRESULT hr = (*plugIn)->QueryInterface(
        plugIn,
        CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID800),
        (LPVOID *)&intf
    );
    if (hr != S_OK || !intf) {
        hr = (*plugIn)->QueryInterface(
            plugIn,
            CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID700),
            (LPVOID *)&intf
        );
    }
    if (hr != S_OK || !intf) {
        hr = (*plugIn)->QueryInterface(
            plugIn,
            CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID650),
            (LPVOID *)&intf
        );
    }
    if (out_hr) *out_hr = hr;
    // Important (per libusb darwin_usb.c): Release plugin instead of IODestroyPlugInInterface
    (*plugIn)->Release(plugIn);
    if (hr != S_OK) {
        return NULL;
    }
    return intf;
}

static IOReturn bot_mass_storage_reset(USBTransport *t) {
    IOUSBDevRequestTO req;
    memset(&req, 0, sizeof(req));
    req.bmRequestType = 0x21; // Host-to-device, Class, Interface
    req.bRequest = 0xFF;      // Bulk-Only Mass Storage Reset
    req.wValue = 0;
    req.wIndex = t->intf_number;
    req.wLength = 0;
    req.pData = NULL;
    req.noDataTimeout = 3000;
    req.completionTimeout = 3000;

    IOReturn kr = (*t->intf)->ControlRequestTO(t->intf, 0, &req);
    (*t->intf)->ClearPipeStallBothEnds(t->intf, t->bulk_in_pipe);
    (*t->intf)->ClearPipeStallBothEnds(t->intf, t->bulk_out_pipe);
    return kr;
}

static bool bot_scsi_cmd(
    USBTransport *t,
    const uint8_t *cdb,
    uint8_t cdb_len,
    bool data_in,
    void *data_buf,
    uint32_t data_len,
    uint32_t *out_actual_len,
    uint8_t *out_csw_status
) {
    if (!t || !t->intf || !cdb || cdb_len == 0 || cdb_len > 16) return false;
    if (out_actual_len) *out_actual_len = 0;
    if (out_csw_status) *out_csw_status = 0xFF;

    USB_BOT_CBW cbw;
    memset(&cbw, 0, sizeof(cbw));
    cbw.dCBWSignature = USB_BOT_CBW_SIGNATURE;
    cbw.dCBWTag = ++t->tag_counter;
    cbw.dCBWDataTransferLength = data_len;
    cbw.bmCBWFlags = (data_len > 0 && data_in) ? 0x80 : 0x00;
    cbw.bCBWLUN = 0;
    cbw.bCBWCBLength = cdb_len;
    memcpy(cbw.CBWCB, cdb, cdb_len);

    IOReturn kr = (*t->intf)->WritePipeTO(t->intf, t->bulk_out_pipe, &cbw, sizeof(cbw), 5000, 5000);
    if (kr == kIOUSBPipeStalled) {
        (*t->intf)->ClearPipeStallBothEnds(t->intf, t->bulk_out_pipe);
        kr = (*t->intf)->WritePipeTO(t->intf, t->bulk_out_pipe, &cbw, sizeof(cbw), 5000, 5000);
    }
    if (kr != kIOReturnSuccess) {
        return false;
    }

    uint32_t transferred = 0;
    if (data_len > 0 && data_buf != NULL) {
        UInt32 req_len = data_len;
        if (data_in) {
            kr = (*t->intf)->ReadPipeTO(t->intf, t->bulk_in_pipe, data_buf, &req_len, 5000, 5000);
            if (kr == kIOUSBPipeStalled) {
                (*t->intf)->ClearPipeStallBothEnds(t->intf, t->bulk_in_pipe);
            } else if (kr == kIOReturnSuccess) {
                transferred = req_len;
            }
        } else {
            kr = (*t->intf)->WritePipeTO(t->intf, t->bulk_out_pipe, data_buf, req_len, 5000, 5000);
            if (kr == kIOUSBPipeStalled) {
                (*t->intf)->ClearPipeStallBothEnds(t->intf, t->bulk_out_pipe);
            } else if (kr == kIOReturnSuccess) {
                transferred = req_len;
            }
        }
    }

    if (out_actual_len) {
        *out_actual_len = transferred;
    }

    USB_BOT_CSW csw;
    memset(&csw, 0, sizeof(csw));
    UInt32 csw_len = sizeof(csw);
    kr = (*t->intf)->ReadPipeTO(t->intf, t->bulk_in_pipe, &csw, &csw_len, 5000, 5000);
    if (kr == kIOUSBPipeStalled) {
        (*t->intf)->ClearPipeStallBothEnds(t->intf, t->bulk_in_pipe);
        csw_len = sizeof(csw);
        kr = (*t->intf)->ReadPipeTO(t->intf, t->bulk_in_pipe, &csw, &csw_len, 5000, 5000);
    }

    if (kr != kIOReturnSuccess || csw_len < sizeof(csw) || csw.dCSWSignature != USB_BOT_CSW_SIGNATURE) {
        bot_mass_storage_reset(t);
        return false;
    }

    if (csw.bCSWStatus == 2) {
        bot_mass_storage_reset(t);
    }

    if (out_csw_status) {
        *out_csw_status = csw.bCSWStatus;
    }
    return true;
}

static bool scsi_request_sense(USBTransport *t, uint8_t *sense_buf, uint32_t sense_len, uint32_t *out_len) {
    uint8_t cdb[12] = {0};
    cdb[0] = 0x03; // REQUEST SENSE
    cdb[4] = (uint8_t)(sense_len > 255 ? 255 : sense_len);
    uint8_t status = 0xFF;
    return bot_scsi_cmd(t, cdb, 6, true, sense_buf, sense_len, out_len, &status) && status == 0;
}

static bool scsi_inquiry(USBTransport *t, char *vendor, size_t vendor_sz, char *product, size_t product_sz, char *rev, size_t rev_sz) {
    uint8_t buf[36] = {0};
    uint8_t cdb[12] = {0};
    cdb[0] = 0x12; // INQUIRY
    cdb[4] = sizeof(buf);
    uint32_t actual = 0;
    uint8_t status = 0xFF;
    if (!bot_scsi_cmd(t, cdb, 6, true, buf, sizeof(buf), &actual, &status) || status != 0 || actual < 36) {
        return false;
    }
    copy_ascii_field(buf + 8, 8, vendor, vendor_sz);
    copy_ascii_field(buf + 16, 16, product, product_sz);
    copy_ascii_field(buf + 32, 4, rev, rev_sz);
    return true;
}

static void populate_nvme_smart_fields(const NVMeSMARTData *smart, NativeDiskInfo *info) {
    info->has_nvme_smart = true;
    info->critical_warning = smart->CRITICAL_WARNING;
    info->temperature_kelvin = smart->TEMPERATURE;
    info->available_spare = smart->AVAILABLE_SPARE;
    info->available_spare_threshold = smart->AVAILABLE_SPARE_THRESHOLD;
    info->percentage_used = smart->PERCENTAGE_USED;

    info->data_units_read_lo = smart->DATA_UNITS_READ[0];
    info->data_units_read_hi = smart->DATA_UNITS_READ[1];
    info->data_units_written_lo = smart->DATA_UNITS_WRITTEN[0];
    info->data_units_written_hi = smart->DATA_UNITS_WRITTEN[1];
    info->host_read_commands_lo = smart->HOST_READ_COMMANDS[0];
    info->host_read_commands_hi = smart->HOST_READ_COMMANDS[1];
    info->host_write_commands_lo = smart->HOST_WRITE_COMMANDS[0];
    info->host_write_commands_hi = smart->HOST_WRITE_COMMANDS[1];
    info->controller_busy_time_lo = smart->CONTROLLER_BUSY_TIME[0];
    info->controller_busy_time_hi = smart->CONTROLLER_BUSY_TIME[1];
    info->power_cycles_lo = smart->POWER_CYCLES[0];
    info->power_cycles_hi = smart->POWER_CYCLES[1];
    info->power_on_hours_lo = smart->POWER_ON_HOURS[0];
    info->power_on_hours_hi = smart->POWER_ON_HOURS[1];
    info->unsafe_shutdowns_lo = smart->UNSAFE_SHUTDOWNS[0];
    info->unsafe_shutdowns_hi = smart->UNSAFE_SHUTDOWNS[1];
    info->media_errors_lo = smart->MEDIA_ERRORS[0];
    info->media_errors_hi = smart->MEDIA_ERRORS[1];
    info->error_info_log_entries_lo = smart->NUM_ERROR_INFO_LOG_ENTRIES[0];
    info->error_info_log_entries_hi = smart->NUM_ERROR_INFO_LOG_ENTRIES[1];

    memcpy(&info->warning_temp_time, &smart->RESERVED2[0], sizeof(uint32_t));
    memcpy(&info->critical_temp_time, &smart->RESERVED2[4], sizeof(uint32_t));
    for (int i = 0; i < 8; i++) {
        uint16_t sensor_k = 0;
        memcpy(&sensor_k, &smart->RESERVED2[8 + i * 2], sizeof(uint16_t));
        info->temp_sensors_kelvin[i] = sensor_k;
    }
}

static bool try_realtek_nvme_passthrough(USBTransport *t, USBSmartResult *res) {
    NVMeIdentifyControllerStruct identifyData;
    memset(&identifyData, 0, sizeof(identifyData));
    uint8_t id_cdb[16] = {0};
    id_cdb[0] = 0xE4;
    id_cdb[1] = (uint8_t)(sizeof(identifyData) & 0xFF);
    id_cdb[2] = (uint8_t)((sizeof(identifyData) >> 8) & 0xFF);
    id_cdb[3] = 0x06; // Identify
    id_cdb[4] = 0x01; // CNS = Identify Controller

    uint32_t actual = 0;
    uint8_t status = 0xFF;
    if (bot_scsi_cmd(t, id_cdb, 16, true, &identifyData, sizeof(identifyData), &actual, &status) &&
        status == 0 && actual >= 512) {
        res->nvme_info.pci_vendor_id = identifyData.PCI_VID;
        char idModel[64] = {0};
        char idSerial[32] = {0};
        char idFw[16] = {0};
        copy_ascii_field(identifyData.MODEL_NUMBER, kNVMeIdentifyControllerModelNumberLen, idModel, sizeof(idModel));
        copy_ascii_field(identifyData.SERIAL_NUMBER, kNVMeIdentifyControllerSerialNumberLen, idSerial, sizeof(idSerial));
        copy_ascii_field(identifyData.FW_REVISION, kNVMeIdentifyControllerFirmwareRevisionLen, idFw, sizeof(idFw));

        if (idModel[0] != '\0') snprintf(res->model, sizeof(res->model), "%s", idModel);
        if (idSerial[0] != '\0') snprintf(res->serial_number, sizeof(res->serial_number), "%s", idSerial);
        if (idFw[0] != '\0') snprintf(res->firmware_revision, sizeof(res->firmware_revision), "%s", idFw);
    } else if (status == 1) {
        uint8_t sense[32] = {0};
        uint32_t sense_len = 0;
        scsi_request_sense(t, sense, sizeof(sense), &sense_len);
    }

    NVMeSMARTData smartData;
    memset(&smartData, 0, sizeof(smartData));
    uint8_t smart_cdb[16] = {0};
    smart_cdb[0] = 0xE4;
    smart_cdb[1] = (uint8_t)(sizeof(smartData) & 0xFF);
    smart_cdb[2] = (uint8_t)((sizeof(smartData) >> 8) & 0xFF);
    smart_cdb[3] = 0x02; // Get Log Page
    smart_cdb[4] = 0x02; // Log ID 0x02 (SMART/Health)

    actual = 0;
    status = 0xFF;
    if (!bot_scsi_cmd(t, smart_cdb, 16, true, &smartData, sizeof(smartData), &actual, &status) ||
        status != 0 || actual < 200) {
        if (status == 1) {
            uint8_t sense[32] = {0};
            uint32_t sense_len = 0;
            scsi_request_sense(t, sense, sizeof(sense), &sense_len);
        }
        return false;
    }

    if (smartData.TEMPERATURE != 0 && (smartData.TEMPERATURE < 200 || smartData.TEMPERATURE > 450)) {
        return false;
    }

    populate_nvme_smart_fields(&smartData, &res->nvme_info);
    res->is_nvme = true;
    res->success = true;
    snprintf(res->bridge_protocol, sizeof(res->bridge_protocol), "Realtek NVMe Pass-Through (0xE4)");
    return true;
}

static bool sat_ata_passthrough_16(
    USBTransport *t,
    uint8_t protocol_byte,
    uint8_t flags_byte,
    uint8_t features,
    uint8_t sector_count,
    uint8_t lba_low,
    uint8_t lba_mid,
    uint8_t lba_high,
    uint8_t device,
    uint8_t command,
    bool data_in,
    void *buf,
    uint32_t len,
    uint8_t *out_sense,
    uint32_t *out_sense_len
) {
    uint8_t cdb[16] = {0};
    cdb[0] = 0x85; // ATA PASS-THROUGH (16)
    cdb[1] = protocol_byte;
    cdb[2] = flags_byte;
    cdb[4] = features;
    cdb[6] = sector_count;
    cdb[8] = lba_low;
    cdb[10] = lba_mid;
    cdb[12] = lba_high;
    cdb[13] = device;
    cdb[14] = command;

    uint32_t actual = 0;
    uint8_t status = 0xFF;
    bool ok = bot_scsi_cmd(t, cdb, 16, data_in, buf, len, &actual, &status);
    if (!ok) return false;

    if (status == 1) {
        uint8_t sense[32] = {0};
        uint32_t s_len = 0;
        scsi_request_sense(t, sense, sizeof(sense), &s_len);
        if (out_sense && out_sense_len) {
            uint32_t copy_n = s_len < 32 ? s_len : 32;
            memcpy(out_sense, sense, copy_n);
            *out_sense_len = copy_n;
        }
        uint8_t resp_code = sense[0] & 0x7F;
        uint8_t sense_key = (resp_code == 0x72 || resp_code == 0x73) ? (sense[1] & 0x0F) : (sense[2] & 0x0F);
        if ((flags_byte & 0x20) && (sense_key == 0 || sense_key == 1)) {
            return len == 0 || actual > 0;
        }
        return false;
    }

    return status == 0 && (len == 0 || actual >= len);
}

static bool try_sat_ata_passthrough(USBTransport *t, USBSmartResult *res) {
    uint8_t identify[512] = {0};
    if (sat_ata_passthrough_16(t, 0x08, 0x0E, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0xEC, true, identify, sizeof(identify), NULL, NULL)) {
        char serial[32] = {0};
        char fw[16] = {0};
        char model[64] = {0};
        copy_ata_swapped_ascii(identify + 20, 20, serial, sizeof(serial));
        copy_ata_swapped_ascii(identify + 46, 8, fw, sizeof(fw));
        copy_ata_swapped_ascii(identify + 54, 40, model, sizeof(model));
        if (model[0] != '\0') snprintf(res->model, sizeof(res->model), "%s", model);
        if (serial[0] != '\0') snprintf(res->serial_number, sizeof(res->serial_number), "%s", serial);
        if (fw[0] != '\0') snprintf(res->firmware_revision, sizeof(res->firmware_revision), "%s", fw);
    }

    uint8_t smart_data[512] = {0};
    if (!sat_ata_passthrough_16(t, 0x08, 0x0E, 0xD0, 0x01, 0x00, 0x4F, 0xC2, 0x00, 0xB0, true, smart_data, sizeof(smart_data), NULL, NULL)) {
        return false;
    }

    uint8_t thresh_data[512] = {0};
    bool has_thresh = sat_ata_passthrough_16(t, 0x08, 0x0E, 0xD1, 0x01, 0x00, 0x4F, 0xC2, 0x00, 0xB0, true, thresh_data, sizeof(thresh_data), NULL, NULL);

    uint8_t status_sense[32] = {0};
    uint32_t status_sense_len = 0;
    if (sat_ata_passthrough_16(t, 0x06, 0x20, 0xDA, 0x00, 0x00, 0x4F, 0xC2, 0x00, 0xB0, true, NULL, 0, status_sense, &status_sense_len)) {
        if ((status_sense[0] & 0x7F) == 0x72 && status_sense_len >= 22 && status_sense[8] == 0x09) {
            uint8_t lba_mid = status_sense[17];
            uint8_t lba_high = status_sense[19];
            if (lba_mid == 0x4F && lba_high == 0xC2) {
                res->ata_smart_passed_known = true;
                res->ata_smart_passed = true;
            } else if (lba_mid == 0xF4 && lba_high == 0x2C) {
                res->ata_smart_passed_known = true;
                res->ata_smart_passed = false;
            }
        }
    }

    int count = 0;
    for (int i = 0; i < 30 && count < 64; i++) {
        const uint8_t *e = smart_data + 2 + i * 12;
        uint8_t id = e[0];
        if (id == 0) continue;

        USBSmartATAEntry entry;
        memset(&entry, 0, sizeof(entry));
        entry.id = id;
        entry.flags = (uint16_t)e[1] | ((uint16_t)e[2] << 8);
        entry.current_value = e[3];
        entry.worst_value = e[4];
        memcpy(entry.raw_bytes, e + 5, 6);
        entry.raw_u48 = 0;
        for (int b = 0; b < 6; b++) {
            entry.raw_u48 |= ((uint64_t)entry.raw_bytes[b]) << (b * 8);
        }

        if (has_thresh) {
            for (int j = 0; j < 30; j++) {
                const uint8_t *te = thresh_data + 2 + j * 12;
                if (te[0] == id) {
                    entry.threshold = te[1];
                    break;
                }
            }
        }

        res->ata_attrs[count++] = entry;
    }

    if (count == 0) {
        return false;
    }

    res->ata_attr_count = count;
    res->is_ata = true;
    res->success = true;
    snprintf(res->bridge_protocol, sizeof(res->bridge_protocol), "SAT ATA Pass-Through (0x85)");
    return true;
}

static io_service_t find_usb_mass_storage_interface_by_location(uint32_t target_location_id) {
    const char *classes[] = {"IOUSBHostInterface", kIOUSBInterfaceClassName};
    io_service_t fallback = IO_OBJECT_NULL;

    for (int c = 0; c < 2; c++) {
        CFMutableDictionaryRef matching = IOServiceMatching(classes[c]);
        if (!matching) continue;

        io_iterator_t iter = IO_OBJECT_NULL;
        kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter);
        if (kr != KERN_SUCCESS || iter == IO_OBJECT_NULL) continue;

        io_service_t svc;
        while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
            CFTypeRef locRef = IORegistryEntrySearchCFProperty(
                svc,
                kIOServicePlane,
                CFSTR("locationID"),
                kCFAllocatorDefault,
                kIORegistryIterateRecursively | kIORegistryIterateParents
            );
            uint64_t loc = 0;
            bool ok = get_cf_u64(locRef, &loc);
            if (locRef) CFRelease(locRef);

            if (ok && (uint32_t)loc == target_location_id) {
                CFTypeRef clsRef = IORegistryEntryCreateCFProperty(svc, CFSTR("bInterfaceClass"), kCFAllocatorDefault, 0);
                CFTypeRef subRef = IORegistryEntryCreateCFProperty(svc, CFSTR("bInterfaceSubClass"), kCFAllocatorDefault, 0);
                uint64_t icls = 0, isub = 0;
                get_cf_u64(clsRef, &icls);
                get_cf_u64(subRef, &isub);
                if (clsRef) CFRelease(clsRef);
                if (subRef) CFRelease(subRef);

                if (icls == 8 && isub == 6) {
                    if (fallback != IO_OBJECT_NULL) IOObjectRelease(fallback);
                    IOObjectRelease(iter);
                    return svc;
                }
                if (fallback == IO_OBJECT_NULL) {
                    fallback = svc;
                } else {
                    IOObjectRelease(svc);
                }
            } else {
                IOObjectRelease(svc);
            }
        }
        IOObjectRelease(iter);
    }
    return fallback;
}

static bool write_ready_json_atomic(
    const char *ready_path,
    bool ready,
    uint16_t vid,
    uint16_t pid,
    uint32_t loc,
    const char *err_msg
) {
    if (!ready_path || ready_path[0] == '\0') return false;
    char tmp_path[1024] = {0};
    snprintf(tmp_path, sizeof(tmp_path), "%s.tmp", ready_path);

    FILE *fp = fopen(tmp_path, "wb");
    if (!fp) return false;

    if (ready) {
        fprintf(fp, "{\"ready\":true,\"vid\":%u,\"pid\":%u,\"locationID\":%u}\n",
                (unsigned int)vid, (unsigned int)pid, (unsigned int)loc);
    } else {
        // Escape quotes/backslashes minimally
        char safe[512] = {0};
        size_t j = 0;
        const char *src = err_msg ? err_msg : "capture failed";
        for (size_t i = 0; src[i] != '\0' && j + 2 < sizeof(safe); i++) {
            if (src[i] == '"' || src[i] == '\\') {
                safe[j++] = '\\';
            }
            if ((unsigned char)src[i] >= 0x20) {
                safe[j++] = src[i];
            }
        }
        safe[j] = '\0';
        fprintf(fp, "{\"ready\":false,\"error\":\"%s\"}\n", safe);
    }
    fclose(fp);
    chmod(tmp_path, 0644);
    if (rename(tmp_path, ready_path) != 0) {
        unlink(tmp_path);
        return false;
    }
    return true;
}

static void query_smart_over_usb_interface(
    IOUSBInterfaceInterface800 **intf,
    uint16_t vid,
    uint16_t pid,
    USBSmartResult *res
) {
    IOReturn ifOpenKr = (*intf)->USBInterfaceOpen(intf);
    if (ifOpenKr != kIOReturnSuccess) {
        ifOpenKr = (*intf)->USBInterfaceOpenSeize(intf);
    }
    if (ifOpenKr != kIOReturnSuccess) {
        snprintf(res->error_message, sizeof(res->error_message),
                 "打开 USB 存储接口失败 (USBInterfaceOpen=0x%08x)", ifOpenKr);
        return;
    }

    // Switch to Bulk-Only Transport (altSetting 0, protocol 0x50) if currently UASP (0x62)
    UInt8 intfProto = 0;
    (*intf)->GetInterfaceProtocol(intf, &intfProto);
    if (intfProto != 0x50) {
        (*intf)->SetAlternateInterface(intf, 0);
        usleep(50000);
        (*intf)->GetInterfaceProtocol(intf, &intfProto);
    }

    UInt8 intfNum = 0, numEp = 0;
    (*intf)->GetInterfaceNumber(intf, &intfNum);
    (*intf)->GetNumEndpoints(intf, &numEp);

    uint8_t bulkIn = 0, bulkOut = 0;
    for (UInt8 p = 1; p <= numEp; p++) {
        UInt8 dir = 0, num = 0, ttype = 0, interval = 0;
        UInt16 maxPkt = 0;
        if ((*intf)->GetPipeProperties(intf, p, &dir, &num, &ttype, &maxPkt, &interval) == kIOReturnSuccess) {
            if (ttype == kUSBBulk) {
                if (dir == kUSBIn && bulkIn == 0) bulkIn = p;
                else if (dir == kUSBOut && bulkOut == 0) bulkOut = p;
            }
        }
    }

    if (bulkIn == 0 || bulkOut == 0) {
        snprintf(res->error_message, sizeof(res->error_message),
                 "未找到 Bulk IN/OUT 管道 (proto=0x%02x, numEp=%u)", intfProto, numEp);
        (*intf)->USBInterfaceClose(intf);
        return;
    }

    USBTransport transport;
    memset(&transport, 0, sizeof(transport));
    transport.intf = intf;
    transport.intf_number = intfNum;
    transport.bulk_in_pipe = bulkIn;
    transport.bulk_out_pipe = bulkOut;
    transport.tag_counter = 1;

    char scsiVendor[32] = {0}, scsiProduct[32] = {0}, scsiRev[16] = {0};
    scsi_inquiry(&transport, scsiVendor, sizeof(scsiVendor), scsiProduct, sizeof(scsiProduct), scsiRev, sizeof(scsiRev));
    if (scsiProduct[0] != '\0') {
        snprintf(res->model, sizeof(res->model), "%s", scsiProduct);
    }
    if (scsiRev[0] != '\0') {
        snprintf(res->firmware_revision, sizeof(res->firmware_revision), "%s", scsiRev);
    }

    bool ok = false;
    if (vid == 0x0BDA) {
        ok = try_realtek_nvme_passthrough(&transport, res);
        if (!ok) {
            ok = try_sat_ata_passthrough(&transport, res);
        }
    } else {
        ok = try_sat_ata_passthrough(&transport, res);
        if (!ok) {
            ok = try_realtek_nvme_passthrough(&transport, res);
        }
    }

    if (!ok && res->error_message[0] == '\0') {
        snprintf(res->error_message, sizeof(res->error_message),
                 "USB 桥接芯片 (%04X:%04X) 未响应 Realtek NVMe (0xE4) 或标准 SAT (0x85) S.M.A.R.T. 透传指令。",
                 vid, pid);
    }

    (*intf)->USBInterfaceClose(intf);
}

USBSmartResult usb_read_smart_on_captured_location(
    uint32_t location_id,
    uint16_t hint_vid,
    uint16_t hint_pid
) {
    USBSmartResult res;
    memset(&res, 0, sizeof(res));
    res.usb_vendor_id = hint_vid;
    res.usb_product_id = hint_pid;
    res.usb_location_id = location_id;

    if (location_id == 0) {
        snprintf(res.error_message, sizeof(res.error_message), "无效的 USB locationID");
        return res;
    }

    IOUSBInterfaceInterface800 **intf = NULL;
    kern_return_t ifPluginKr = kIOReturnSuccess;
    HRESULT ifQueryHr = S_OK;

    for (int attempt = 0; attempt < 25 && !intf; attempt++) {
        io_service_t ifSvc = find_usb_mass_storage_interface_by_location(location_id);
        if (ifSvc == IO_OBJECT_NULL) {
            usleep(100000);
            continue;
        }
        intf = create_usb_interface_interface(ifSvc, &ifPluginKr, &ifQueryHr);
        IOObjectRelease(ifSvc);
        if (!intf) {
            usleep(100000);
        }
    }

    if (!intf) {
        if (ifPluginKr == kIOReturnNoResources || ifPluginKr == kIOReturnNotPermitted) {
            snprintf(res.error_message, sizeof(res.error_message),
                     "macOS 拒绝打开 USB 存储接口 (plugin=0x%08x, euid=%u)。请在「系统设置 → 隐私与安全性 → 文件与文件夹」中允许 SMART Info 访问「可移动宗卷」后重试。",
                     ifPluginKr, (unsigned int)geteuid());
        } else {
            snprintf(res.error_message, sizeof(res.error_message),
                     "用户态创建 IOUSBInterfaceInterface 失败 (plugin=0x%08x, query=0x%08x, euid=%u)",
                     ifPluginKr, (unsigned int)ifQueryHr, (unsigned int)geteuid());
        }
        return res;
    }

    query_smart_over_usb_interface(intf, hint_vid, hint_pid, &res);
    (*intf)->Release(intf);
    return res;
}

int usb_capture_and_hold_for_disk(
    const char *bsd_name,
    uint32_t hint_location_id,
    const char *ready_path,
    const char *done_path,
    int timeout_sec,
    char *err_buf,
    size_t err_buf_len
) {
    if (err_buf && err_buf_len > 0) err_buf[0] = '\0';
    if (!bsd_name || bsd_name[0] == '\0' || !ready_path || !done_path) {
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "无效的捕获参数");
        return -1;
    }

    uint16_t vid = 0, pid = 0;
    uint32_t loc = hint_location_id;
    if (!usb_resolve_device_for_bsd(bsd_name, &vid, &pid, &loc) && loc == 0) {
        char msg[256];
        snprintf(msg, sizeof(msg), "未能在 IORegistry 中找到 %s 对应的 USB 设备节点", bsd_name);
        write_ready_json_atomic(ready_path, false, 0, 0, 0, msg);
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "%s", msg);
        return -2;
    }

    char dev_path[96] = {0};
    snprintf(dev_path, sizeof(dev_path), "/dev/%s", bsd_name);
    if (run_diskutil_cmd("unmountDisk", dev_path) != 0) {
        char msg[256];
        snprintf(msg, sizeof(msg), "无法安全卸载 %s 的挂载卷（可能有文件正在读写或被占用），已中止直通读取。", dev_path);
        write_ready_json_atomic(ready_path, false, vid, pid, loc, msg);
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "%s", msg);
        return -3;
    }

    io_service_t dev_svc = find_usb_service_by_location(loc);
    if (dev_svc == IO_OBJECT_NULL) {
        run_diskutil_cmd("mountDisk", dev_path);
        char msg[256];
        snprintf(msg, sizeof(msg), "未找到 USB 设备 (locationID=0x%08x)", loc);
        write_ready_json_atomic(ready_path, false, vid, pid, loc, msg);
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "%s", msg);
        return -4;
    }

    kern_return_t devPluginKr = kIOReturnSuccess;
    IOUSBDeviceInterface650 **dev = create_usb_device_interface(dev_svc, &devPluginKr);
    IOObjectRelease(dev_svc);
    if (!dev) {
        run_diskutil_cmd("mountDisk", dev_path);
        char msg[256];
        snprintf(msg, sizeof(msg), "创建 IOUSBDeviceInterface 失败 (0x%08x)", devPluginKr);
        write_ready_json_atomic(ready_path, false, vid, pid, loc, msg);
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "%s", msg);
        return -5;
    }

    IOReturn openKr = (*dev)->USBDeviceOpenSeize(dev);
    if (openKr != kIOReturnSuccess) {
        openKr = (*dev)->USBDeviceOpen(dev);
    }

    IOReturn capKr = (*dev)->USBDeviceReEnumerate(dev, kUSBReEnumerateCaptureDeviceMask);
    if (capKr != kIOReturnSuccess) {
        if (openKr == kIOReturnSuccess) {
            (*dev)->USBDeviceClose(dev);
        }
        (*dev)->Release(dev);
        run_diskutil_cmd("mountDisk", dev_path);
        char msg[256];
        snprintf(msg, sizeof(msg), "接管 USB 设备失败 (open=0x%08x, capture=0x%08x)", openKr, capKr);
        write_ready_json_atomic(ready_path, false, vid, pid, loc, msg);
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "%s", msg);
        return -6;
    }

    if (openKr == kIOReturnSuccess) {
        (*dev)->USBDeviceClose(dev);
    }

    openKr = (*dev)->USBDeviceOpenSeize(dev);
    if (openKr != kIOReturnSuccess) {
        openKr = (*dev)->USBDeviceOpen(dev);
    }

    if (vid == 0) (*dev)->GetDeviceVendor(dev, &vid);
    if (pid == 0) (*dev)->GetDeviceProduct(dev, &pid);

    // Ensure the USB interface is present after capture before signaling GUI
    IOUSBFindInterfaceRequest ifReq;
    ifReq.bInterfaceClass = kIOUSBFindInterfaceDontCare;
    ifReq.bInterfaceSubClass = kIOUSBFindInterfaceDontCare;
    ifReq.bInterfaceProtocol = kIOUSBFindInterfaceDontCare;
    ifReq.bAlternateSetting = kIOUSBFindInterfaceDontCare;
    bool setCfgTried = false;
    for (int i = 0; i < 10; i++) {
        io_iterator_t ifIter = IO_OBJECT_NULL;
        bool hasIf = false;
        if ((*dev)->CreateInterfaceIterator(dev, &ifReq, &ifIter) == kIOReturnSuccess && ifIter != IO_OBJECT_NULL) {
            io_service_t first = IOIteratorNext(ifIter);
            if (first != IO_OBJECT_NULL) {
                hasIf = true;
                IOObjectRelease(first);
            }
            IOObjectRelease(ifIter);
        }
        if (hasIf) break;
        if (!setCfgTried) {
            setCfgTried = true;
            UInt8 cfgVal = 1;
            IOUSBConfigurationDescriptorPtr cfgDesc = NULL;
            if ((*dev)->GetConfigurationDescriptorPtr(dev, 0, &cfgDesc) == kIOReturnSuccess && cfgDesc && cfgDesc->bConfigurationValue != 0) {
                cfgVal = cfgDesc->bConfigurationValue;
            }
            (*dev)->SetConfiguration(dev, cfgVal);
        }
        usleep(50000);
    }

    // Signal the GUI process (auid=501) that the device is captured and ready for interface I/O
    write_ready_json_atomic(ready_path, true, vid, pid, loc, NULL);

    // Wait for GUI to finish reading SMART (or timeout) before returning device to macOS
    if (timeout_sec <= 0 || timeout_sec > 60) timeout_sec = 30;
    int max_iters = timeout_sec * 20; // 50ms per iteration
    for (int i = 0; i < max_iters; i++) {
        if (access(done_path, F_OK) == 0) {
            break;
        }
        usleep(50000);
    }

    // Unconditionally return device to macOS kernel drivers so volumes auto-remount
    (*dev)->USBDeviceReEnumerate(dev, 0);
    if (openKr == kIOReturnSuccess) {
        (*dev)->USBDeviceClose(dev);
    }
    (*dev)->Release(dev);

    usleep(500000);
    return 0;
}

USBSmartResult usb_read_smart_for_disk(const char *bsd_name, uint32_t hint_location_id) {
    USBSmartResult res;
    memset(&res, 0, sizeof(res));

    if (!bsd_name || bsd_name[0] == '\0') {
        snprintf(res.error_message, sizeof(res.error_message), "无效的磁盘设备标识");
        return res;
    }

    uint16_t vid = 0, pid = 0;
    uint32_t loc = hint_location_id;
    if (!usb_resolve_device_for_bsd(bsd_name, &vid, &pid, &loc) && loc == 0) {
        snprintf(res.error_message, sizeof(res.error_message), "未能在 IORegistry 中找到 %s 对应的 USB 设备节点", bsd_name);
        return res;
    }

    res.usb_vendor_id = vid;
    res.usb_product_id = pid;
    res.usb_location_id = loc;

    // 1. Cleanly unmount all volumes/APFS containers on /dev/<bsd_name>
    char dev_path[96] = {0};
    snprintf(dev_path, sizeof(dev_path), "/dev/%s", bsd_name);
    if (run_diskutil_cmd("unmountDisk", dev_path) != 0) {
        snprintf(res.error_message, sizeof(res.error_message),
                 "无法安全卸载 %s 的挂载卷（可能有文件正在读写或被占用），已中止直通读取。", dev_path);
        return res;
    }

    // 2. Open IOUSBDeviceInterface650 on the target USB device (libusb darwin_usb.c sequence)
    io_service_t dev_svc = find_usb_service_by_location(loc);
    if (dev_svc == IO_OBJECT_NULL) {
        run_diskutil_cmd("mountDisk", dev_path);
        snprintf(res.error_message, sizeof(res.error_message), "未找到 USB 设备 (locationID=0x%08x)", loc);
        return res;
    }

    kern_return_t devPluginKr = kIOReturnSuccess;
    IOUSBDeviceInterface650 **dev = create_usb_device_interface(dev_svc, &devPluginKr);
    IOObjectRelease(dev_svc);
    if (!dev) {
        run_diskutil_cmd("mountDisk", dev_path);
        snprintf(res.error_message, sizeof(res.error_message), "创建 IOUSBDeviceInterface 失败 (0x%08x)", devPluginKr);
        return res;
    }

    // Open device (Seize) before calling USBDeviceReEnumerate with capture mask (per libusb)
    IOReturn openKr = (*dev)->USBDeviceOpenSeize(dev);
    if (openKr != kIOReturnSuccess) {
        openKr = (*dev)->USBDeviceOpen(dev);
    }

    IOReturn capKr = (*dev)->USBDeviceReEnumerate(dev, kUSBReEnumerateCaptureDeviceMask);
    if (capKr != kIOReturnSuccess) {
        if (openKr == kIOReturnSuccess) {
            (*dev)->USBDeviceClose(dev);
        }
        (*dev)->Release(dev);
        run_diskutil_cmd("mountDisk", dev_path);
        snprintf(res.error_message, sizeof(res.error_message),
                 "接管 USB 设备失败 (open=0x%08x, capture=0x%08x)", openKr, capKr);
        return res;
    }

    // Capture mode does not re-enumerate, but requires immediate close + re-open on the SAME device handle (exact libusb sequence)
    if (openKr == kIOReturnSuccess) {
        (*dev)->USBDeviceClose(dev);
    }

    openKr = (*dev)->USBDeviceOpenSeize(dev);
    if (openKr != kIOReturnSuccess) {
        openKr = (*dev)->USBDeviceOpen(dev);
    }

    if (vid == 0) (*dev)->GetDeviceVendor(dev, &vid);
    if (pid == 0) (*dev)->GetDeviceProduct(dev, &pid);
    res.usb_vendor_id = vid;
    res.usb_product_id = pid;

    // 3. Find and instantiate IOUSBInterfaceInterface800 (matching libusb darwin_claim_interface, with retry during driver detach)
    IOUSBInterfaceInterface800 **intf = NULL;
    IOUSBFindInterfaceRequest ifReq;
    ifReq.bInterfaceClass = kIOUSBFindInterfaceDontCare;
    ifReq.bInterfaceSubClass = kIOUSBFindInterfaceDontCare;
    ifReq.bInterfaceProtocol = kIOUSBFindInterfaceDontCare;
    ifReq.bAlternateSetting = kIOUSBFindInterfaceDontCare;

    kern_return_t ifPluginKr = kIOReturnSuccess;
    HRESULT ifQueryHr = S_OK;
    bool setCfgTried = false;

    for (int attempt = 0; attempt < 25 && !intf; attempt++) {
        io_service_t ifSvc = IO_OBJECT_NULL;
        io_iterator_t ifIter = IO_OBJECT_NULL;
        if ((*dev)->CreateInterfaceIterator(dev, &ifReq, &ifIter) == kIOReturnSuccess && ifIter != IO_OBJECT_NULL) {
            io_service_t cand;
            while ((cand = IOIteratorNext(ifIter)) != IO_OBJECT_NULL) {
                CFTypeRef clsRef = IORegistryEntryCreateCFProperty(cand, CFSTR("bInterfaceClass"), kCFAllocatorDefault, 0);
                CFTypeRef subRef = IORegistryEntryCreateCFProperty(cand, CFSTR("bInterfaceSubClass"), kCFAllocatorDefault, 0);
                uint64_t icls = 0, isub = 0;
                get_cf_u64(clsRef, &icls);
                get_cf_u64(subRef, &isub);
                if (clsRef) CFRelease(clsRef);
                if (subRef) CFRelease(subRef);

                if (icls == 8 && isub == 6) {
                    ifSvc = cand;
                    break;
                }
                if (ifSvc == IO_OBJECT_NULL) {
                    ifSvc = cand;
                } else {
                    IOObjectRelease(cand);
                }
            }
            IOObjectRelease(ifIter);
        }

        if (ifSvc == IO_OBJECT_NULL) {
            if (!setCfgTried) {
                setCfgTried = true;
                UInt8 cfgVal = 1;
                IOUSBConfigurationDescriptorPtr cfgDesc = NULL;
                if ((*dev)->GetConfigurationDescriptorPtr(dev, 0, &cfgDesc) == kIOReturnSuccess && cfgDesc && cfgDesc->bConfigurationValue != 0) {
                    cfgVal = cfgDesc->bConfigurationValue;
                }
                (*dev)->SetConfiguration(dev, cfgVal);
            }
            usleep(100000);
            continue;
        }

        intf = create_usb_interface_interface(ifSvc, &ifPluginKr, &ifQueryHr);
        IOObjectRelease(ifSvc);
        if (!intf) {
            usleep(100000);
        }
    }

    if (!intf) {
        snprintf(res.error_message, sizeof(res.error_message),
                 "创建 IOUSBInterfaceInterface 失败 (plugin=0x%08x, query=0x%08x, open=0x%08x, euid=%u)",
                 ifPluginKr, (unsigned int)ifQueryHr, openKr, (unsigned int)geteuid());
        goto release_device;
    }

    query_smart_over_usb_interface(intf, vid, pid, &res);

release_interface:
    (*intf)->Release(intf);
release_device:
    // Return device to macOS kernel drivers (per libusb darwin_attach_kernel_driver_locked)
    (*dev)->USBDeviceReEnumerate(dev, 0);
    (*dev)->USBDeviceClose(dev);
    (*dev)->Release(dev);

    usleep(800000);
    return res;
}
