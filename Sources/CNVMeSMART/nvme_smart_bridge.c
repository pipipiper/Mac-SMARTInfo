#include "nvme_smart_bridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOBSD.h>
#include <IOKit/storage/IOMedia.h>
#include <IOKit/storage/IOStorageDeviceCharacteristics.h>
#include <IOKit/storage/IOStorageProtocolCharacteristics.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

static void trim_string(char *str) {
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

static void copy_cfstring(CFTypeRef ref, char *dest, size_t dest_size) {
    if (!ref || !dest || dest_size == 0) return;
    if (CFGetTypeID(ref) == CFStringGetTypeID()) {
        CFStringGetCString((CFStringRef)ref, dest, (CFIndex)dest_size, kCFStringEncodingUTF8);
        trim_string(dest);
    }
}

static void copy_fixed_ascii(const uint8_t *src, size_t src_len, char *dest, size_t dest_size) {
    if (!src || !dest || dest_size == 0) return;
    size_t n = src_len < (dest_size - 1) ? src_len : (dest_size - 1);
    memcpy(dest, src, n);
    dest[n] = '\0';
    trim_string(dest);
}

static bool get_cfnumber_u64(CFTypeRef ref, uint64_t *out) {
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

static bool get_cfbool(CFTypeRef ref, bool *out) {
    if (!ref || !out) return false;
    if (CFGetTypeID(ref) == CFBooleanGetTypeID()) {
        *out = CFBooleanGetValue((CFBooleanRef)ref);
        return true;
    }
    return false;
}

static bool read_nvme_smart_from_service(io_service_t service, NativeDiskInfo *info) {
    IOCFPlugInInterface **plugInInterface = NULL;
    IONVMeSMARTInterface **smartInterface = NULL;
    SInt32 score = 0;

    kern_return_t kr = IOCreatePlugInInterfaceForService(
        service,
        kIONVMeSMARTUserClientTypeID,
        kIOCFPlugInInterfaceID,
        &plugInInterface,
        &score
    );

    if (kr != kIOReturnSuccess || plugInInterface == NULL) {
        snprintf(info->smart_error_message, sizeof(info->smart_error_message),
                 "IOCreatePlugInInterfaceForService failed (0x%08x)", kr);
        return false;
    }

    HRESULT hr = (*plugInInterface)->QueryInterface(
        plugInInterface,
        CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID),
        (LPVOID *)&smartInterface
    );

    if (hr != S_OK || smartInterface == NULL) {
        IODestroyPlugInInterface(plugInInterface);
        snprintf(info->smart_error_message, sizeof(info->smart_error_message),
                 "QueryInterface for IONVMeSMARTInterface failed (0x%08x)", (unsigned int)hr);
        return false;
    }

    NVMeSMARTData smartData;
    memset(&smartData, 0, sizeof(smartData));

    IOReturn err = (*smartInterface)->SMARTReadData(smartInterface, &smartData);
    if (err != kIOReturnSuccess && (*smartInterface)->GetLogPage != NULL) {
        // Fallback to NVMe Log Page 0x02 (SMART / Health Information, 512 bytes = 128 dwords, 0-based = 127)
        memset(&smartData, 0, sizeof(smartData));
        err = (*smartInterface)->GetLogPage(smartInterface, &smartData, 0x02, (uint32_t)(sizeof(NVMeSMARTData) / 4) - 1);
    }
    if (err == kIOReturnSuccess) {
        info->has_nvme_smart = true;
        info->critical_warning = smartData.CRITICAL_WARNING;
        info->temperature_kelvin = smartData.TEMPERATURE;
        info->available_spare = smartData.AVAILABLE_SPARE;
        info->available_spare_threshold = smartData.AVAILABLE_SPARE_THRESHOLD;
        info->percentage_used = smartData.PERCENTAGE_USED;

        info->data_units_read_lo = smartData.DATA_UNITS_READ[0];
        info->data_units_read_hi = smartData.DATA_UNITS_READ[1];
        info->data_units_written_lo = smartData.DATA_UNITS_WRITTEN[0];
        info->data_units_written_hi = smartData.DATA_UNITS_WRITTEN[1];
        info->host_read_commands_lo = smartData.HOST_READ_COMMANDS[0];
        info->host_read_commands_hi = smartData.HOST_READ_COMMANDS[1];
        info->host_write_commands_lo = smartData.HOST_WRITE_COMMANDS[0];
        info->host_write_commands_hi = smartData.HOST_WRITE_COMMANDS[1];
        info->controller_busy_time_lo = smartData.CONTROLLER_BUSY_TIME[0];
        info->controller_busy_time_hi = smartData.CONTROLLER_BUSY_TIME[1];
        info->power_cycles_lo = smartData.POWER_CYCLES[0];
        info->power_cycles_hi = smartData.POWER_CYCLES[1];
        info->power_on_hours_lo = smartData.POWER_ON_HOURS[0];
        info->power_on_hours_hi = smartData.POWER_ON_HOURS[1];
        info->unsafe_shutdowns_lo = smartData.UNSAFE_SHUTDOWNS[0];
        info->unsafe_shutdowns_hi = smartData.UNSAFE_SHUTDOWNS[1];
        info->media_errors_lo = smartData.MEDIA_ERRORS[0];
        info->media_errors_hi = smartData.MEDIA_ERRORS[1];
        info->error_info_log_entries_lo = smartData.NUM_ERROR_INFO_LOG_ENTRIES[0];
        info->error_info_log_entries_hi = smartData.NUM_ERROR_INFO_LOG_ENTRIES[1];

        // Parse NVMe 1.4 extended fields in RESERVED2 (offset 192..215)
        memcpy(&info->warning_temp_time, &smartData.RESERVED2[0], sizeof(uint32_t));
        memcpy(&info->critical_temp_time, &smartData.RESERVED2[4], sizeof(uint32_t));
        for (int i = 0; i < 8; i++) {
            uint16_t sensor_k = 0;
            memcpy(&sensor_k, &smartData.RESERVED2[8 + i * 2], sizeof(uint16_t));
            info->temp_sensors_kelvin[i] = sensor_k;
        }
    } else {
        snprintf(info->smart_error_message, sizeof(info->smart_error_message),
                 "SMARTReadData failed (0x%08x)", err);
    }

    // Also attempt to read Identify Controller data for accurate serial/model/firmware
    NVMeIdentifyControllerStruct identifyData;
    memset(&identifyData, 0, sizeof(identifyData));
    IOReturn idErr = (*smartInterface)->GetIdentifyData(smartInterface, &identifyData, 0);
    if (idErr == kIOReturnSuccess) {
        info->pci_vendor_id = identifyData.PCI_VID;
        char idModel[64] = {0};
        char idSerial[32] = {0};
        char idFw[16] = {0};
        copy_fixed_ascii(identifyData.MODEL_NUMBER, kNVMeIdentifyControllerModelNumberLen, idModel, sizeof(idModel));
        copy_fixed_ascii(identifyData.SERIAL_NUMBER, kNVMeIdentifyControllerSerialNumberLen, idSerial, sizeof(idSerial));
        copy_fixed_ascii(identifyData.FW_REVISION, kNVMeIdentifyControllerFirmwareRevisionLen, idFw, sizeof(idFw));

        if (idModel[0] != '\0' && info->model[0] == '\0') {
            strncpy(info->model, idModel, sizeof(info->model) - 1);
        }
        if (idSerial[0] != '\0') {
            strncpy(info->serial_number, idSerial, sizeof(info->serial_number) - 1);
        }
        if (idFw[0] != '\0') {
            strncpy(info->firmware_revision, idFw, sizeof(info->firmware_revision) - 1);
        }
    }

    (*smartInterface)->Release(smartInterface);
    IODestroyPlugInInterface(plugInInterface);
    return info->has_nvme_smart;
}

static void inspect_ancestors(io_registry_entry_t entry, NativeDiskInfo *info, bool *is_virtual_disk) {
    io_registry_entry_t current = entry;
    IOObjectRetain(current);

    int depth = 0;
    while (current != IO_OBJECT_NULL && depth < 16) {
        io_name_t className;
        if (IOObjectGetClass(current, className) == KERN_SUCCESS) {
            if (strstr(className, "AppleDiskImage") != NULL ||
                strstr(className, "IOHDIX") != NULL ||
                strstr(className, "AppleAPFSContainer") != NULL) {
                *is_virtual_disk = true;
            }
            if (strstr(className, "IOUSBMassStorage") != NULL) {
                info->is_usb_mass_storage = true;
            }
        }

        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(current, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props != NULL) {
            // Detect closest USB host device VID/PID/LocationID (ignore parent USB hubs once found)
            if (info->usb_location_id == 0 &&
                (strcmp(className, "IOUSBHostDevice") == 0 || strcmp(className, "IOUSBDevice") == 0)) {
                uint64_t vid = 0, pid = 0, loc = 0;
                if (get_cfnumber_u64(CFDictionaryGetValue(props, CFSTR("idVendor")), &vid)) {
                    info->usb_vendor_id = (uint16_t)vid;
                }
                if (get_cfnumber_u64(CFDictionaryGetValue(props, CFSTR("idProduct")), &pid)) {
                    info->usb_product_id = (uint16_t)pid;
                }
                if (get_cfnumber_u64(CFDictionaryGetValue(props, CFSTR("locationID")), &loc)) {
                    info->usb_location_id = (uint32_t)loc;
                }
                info->is_usb_mass_storage = true;
            }
            // Check Device Characteristics dictionary
            CFDictionaryRef devChars = (CFDictionaryRef)CFDictionaryGetValue(props, CFSTR(kIOPropertyDeviceCharacteristicsKey));
            if (devChars && CFGetTypeID(devChars) == CFDictionaryGetTypeID()) {
                if (info->model[0] == '\0') {
                    copy_cfstring(CFDictionaryGetValue(devChars, CFSTR(kIOPropertyProductNameKey)),
                                  info->model, sizeof(info->model));
                }
                if (info->serial_number[0] == '\0') {
                    copy_cfstring(CFDictionaryGetValue(devChars, CFSTR(kIOPropertyProductSerialNumberKey)),
                                  info->serial_number, sizeof(info->serial_number));
                }
                if (info->firmware_revision[0] == '\0') {
                    copy_cfstring(CFDictionaryGetValue(devChars, CFSTR(kIOPropertyProductRevisionLevelKey)),
                                  info->firmware_revision, sizeof(info->firmware_revision));
                }
                CFTypeRef mediumType = CFDictionaryGetValue(devChars, CFSTR(kIOPropertyMediumTypeKey));
                if (mediumType && CFGetTypeID(mediumType) == CFStringGetTypeID()) {
                    char mediumBuf[64] = {0};
                    copy_cfstring(mediumType, mediumBuf, sizeof(mediumBuf));
                    if (strstr(mediumBuf, "Solid State") != NULL) {
                        info->is_solid_state = true;
                    }
                }
            }

            // Check Protocol Characteristics dictionary
            CFDictionaryRef protoChars = (CFDictionaryRef)CFDictionaryGetValue(props, CFSTR(kIOPropertyProtocolCharacteristicsKey));
            if (protoChars && CFGetTypeID(protoChars) == CFDictionaryGetTypeID()) {
                if (info->protocol_name[0] == '\0') {
                    copy_cfstring(CFDictionaryGetValue(protoChars, CFSTR(kIOPropertyPhysicalInterconnectTypeKey)),
                                  info->protocol_name, sizeof(info->protocol_name));
                }
                if (info->location_name[0] == '\0') {
                    copy_cfstring(CFDictionaryGetValue(protoChars, CFSTR(kIOPropertyPhysicalInterconnectLocationKey)),
                                  info->location_name, sizeof(info->location_name));
                    if (strstr(info->location_name, "Internal") != NULL) {
                        info->is_internal = true;
                    }
                }
            }

            // Fallback direct string properties (common on Apple Silicon ANS2 / NVMe controllers)
            if (info->model[0] == '\0') {
                copy_cfstring(CFDictionaryGetValue(props, CFSTR("Model Number")), info->model, sizeof(info->model));
            }
            if (info->serial_number[0] == '\0') {
                copy_cfstring(CFDictionaryGetValue(props, CFSTR("Serial Number")), info->serial_number, sizeof(info->serial_number));
            }
            if (info->firmware_revision[0] == '\0') {
                copy_cfstring(CFDictionaryGetValue(props, CFSTR("Firmware Revision")), info->firmware_revision, sizeof(info->firmware_revision));
            }

            // Check if this ancestor is NVMe SMART Capable
            if (!info->has_nvme_smart) {
                CFTypeRef smartCapable = CFDictionaryGetValue(props, CFSTR(kIOPropertyNVMeSMARTCapableKey));
                bool isCapable = false;
                if (get_cfbool(smartCapable, &isCapable) && isCapable) {
                    read_nvme_smart_from_service(current, info);
                }
            }

            CFRelease(props);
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
}

NativeDiskList native_enumerate_disks(void) {
    NativeDiskList result = { NULL, 0 };

    CFMutableDictionaryRef matching = IOServiceMatching(kIOMediaClass);
    if (!matching) {
        return result;
    }

    // Only whole disks (disk0, disk1, ...), not partitions (disk0s1)
    CFDictionarySetValue(matching, CFSTR(kIOMediaWholeKey), kCFBooleanTrue);

    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator);
    if (kr != KERN_SUCCESS || iterator == IO_OBJECT_NULL) {
        return result;
    }

    int capacity = 8;
    result.disks = (NativeDiskInfo *)calloc((size_t)capacity, sizeof(NativeDiskInfo));
    if (!result.disks) {
        IOObjectRelease(iterator);
        return result;
    }

    io_object_t service;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        NativeDiskInfo info;
        memset(&info, 0, sizeof(info));

        CFMutableDictionaryRef props = NULL;
        bool isVirtual = false;

        if (IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props != NULL) {
            copy_cfstring(CFDictionaryGetValue(props, CFSTR(kIOBSDNameKey)), info.bsd_name, sizeof(info.bsd_name));
            get_cfnumber_u64(CFDictionaryGetValue(props, CFSTR(kIOMediaSizeKey)), &info.capacity_bytes);

            uint64_t blkSize = 0;
            if (get_cfnumber_u64(CFDictionaryGetValue(props, CFSTR(kIOMediaPreferredBlockSizeKey)), &blkSize)) {
                info.block_size = (uint32_t)blkSize;
            }
            get_cfbool(CFDictionaryGetValue(props, CFSTR(kIOMediaRemovableKey)), &info.is_removable);

            // Check if this is a synthesized APFS container / disk image
            CFTypeRef contentHint = CFDictionaryGetValue(props, CFSTR(kIOMediaContentKey));
            if (contentHint && CFGetTypeID(contentHint) == CFStringGetTypeID()) {
                char hint[128] = {0};
                copy_cfstring(contentHint, hint, sizeof(hint));
                if (strstr(hint, "Apple_APFS_ISC") != NULL) {
                    // keep physical disk if it has GUID_partition_scheme; APFS synthesized containers won't have physical hardware ancestors
                }
            }

            CFRelease(props);
        }

        // Skip entries without BSD name or 0 capacity
        if (info.bsd_name[0] == '\0' || info.capacity_bytes == 0) {
            IOObjectRelease(service);
            continue;
        }

        inspect_ancestors(service, &info, &isVirtual);

        // Skip virtual / synthesized disks (APFS virtual containers, DMG disk images)
        if (isVirtual || (info.protocol_name[0] == '\0' && info.model[0] == '\0' && !info.has_nvme_smart)) {
            IOObjectRelease(service);
            continue;
        }

        if (strcmp(info.protocol_name, "Virtual Interface") == 0 ||
            strcmp(info.protocol_name, "Disk Image") == 0) {
            IOObjectRelease(service);
            continue;
        }

        if (info.model[0] == '\0') {
            snprintf(info.model, sizeof(info.model), "Disk (%s)", info.bsd_name);
        }

        if (result.count >= capacity) {
            capacity *= 2;
            NativeDiskInfo *newBuf = (NativeDiskInfo *)realloc(result.disks, (size_t)capacity * sizeof(NativeDiskInfo));
            if (!newBuf) {
                IOObjectRelease(service);
                break;
            }
            result.disks = newBuf;
        }

        result.disks[result.count++] = info;
        IOObjectRelease(service);
    }

    IOObjectRelease(iterator);
    return result;
}

void native_free_disk_list(NativeDiskList list) {
    if (list.disks) {
        free(list.disks);
    }
}
