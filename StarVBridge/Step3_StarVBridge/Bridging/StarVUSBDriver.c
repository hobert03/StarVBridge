#include "StarVUSBDriver.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOMessage.h>
#include <IOKit/usb/IOUSBLib.h>
#include <IOKit/hid/IOHIDManager.h>

#include <ctype.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define STARV_MEIZU_VID 0x2A45
#define STARV_MAX_INTERFACES 4
#define STARV_MAX_IN_PIPES 8
#define STARV_URBS_PER_PIPE 4
#define STARV_MAX_PACKET_SIZE 256

typedef struct StarVInPipe StarVInPipe;

typedef struct {
    StarVInPipe *pipe;
    uint8_t buffer[STARV_MAX_PACKET_SIZE];
    bool in_flight;
} StarVAsyncTransfer;

struct StarVInPipe {
    StarVUSBDriver *driver;
    IOUSBInterfaceInterface300 **iface;
    uint8_t pipe_ref;
    uint8_t endpoint_addr;
    uint16_t max_packet_size;
    StarVAsyncTransfer transfers[STARV_URBS_PER_PIPE];
};

typedef struct {
    IOUSBInterfaceInterface300 **iface;
    CFRunLoopSourceRef async_source;
    uint8_t iface_number;
} StarVClaimedInterface;

struct StarVUSBDriver {
    uint16_t filter_vid;
    uint16_t filter_pid;

    void *context;
    StarVPacketCallback on_packet;
    StarVStateCallback on_state;
    StarVLogCallback on_log;

    pthread_t thread;
    bool thread_started;
    pthread_mutex_t lock;
    pthread_cond_t ready_cond;
    bool runloop_ready;

    CFRunLoopRef runloop;
    CFRunLoopSourceRef control_source;
    IONotificationPortRef notify_port;
    io_iterator_t match_iter;
    io_iterator_t term_iter;

    _Atomic bool running;
    _Atomic bool want_rescan;
    _Atomic bool want_stop;
    _Atomic bool connected;
    _Atomic int32_t in_flight_count;

    // Active IOKit USB state
    io_service_t active_usb_service;
    IOUSBDeviceInterface300 **usb_dev;
    StarVClaimedInterface claimed[STARV_MAX_INTERFACES];
    int claimed_count;
    IOUSBInterfaceInterface300 **out_iface;
    uint8_t out_pipe_ref;
    uint8_t out_pipe_transfer_type;
    StarVInPipe in_pipes[STARV_MAX_IN_PIPES];
    int in_pipe_count;

    // Active IOHID fallback state
    IOHIDManagerRef hid_manager;
    IOHIDDeviceRef hid_devices[STARV_MAX_INTERFACES];
    int hid_device_count;
    uint8_t hid_report_bufs[STARV_MAX_INTERFACES][STARV_MAX_PACKET_SIZE];

    StarVUSBDeviceInfo info;
};

// MARK: - Logging & String Helpers

static void driver_log(StarVUSBDriver *d, const char *fmt, ...) {
    if (!d || !d->on_log) return;
    char buf[512];
    va_list args;
    va_start(args, fmt);
    vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    d->on_log(d->context, buf);
}

static bool str_contains_ci(const char *haystack, const char *needle) {
    if (!haystack || !needle || !*needle) return false;
    size_t nlen = strlen(needle);
    for (const char *p = haystack; *p; p++) {
        size_t i = 0;
        while (i < nlen && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            i++;
        }
        if (i == nlen) return true;
    }
    return false;
}

static bool get_io_int_prop(io_registry_entry_t entry, CFStringRef key, int32_t *out_val) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    if (!ref) return false;
    bool ok = false;
    if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
        ok = CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt32Type, out_val);
    }
    CFRelease(ref);
    return ok;
}

static void get_io_str_prop(io_registry_entry_t entry, CFStringRef key, char *out_buf, size_t cap) {
    if (cap == 0) return;
    out_buf[0] = '\0';
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    if (!ref) return;
    if (CFGetTypeID(ref) == CFStringGetTypeID()) {
        CFStringGetCString((CFStringRef)ref, out_buf, (CFIndex)cap, kCFStringEncodingUTF8);
    }
    CFRelease(ref);
}

static void get_io_str_prop_fallback(io_registry_entry_t entry, CFStringRef key1, CFStringRef key2, char *out_buf, size_t cap) {
    get_io_str_prop(entry, key1, out_buf, cap);
    if (out_buf[0] == '\0' && key2 != NULL) {
        get_io_str_prop(entry, key2, out_buf, cap);
    }
}

static CFMutableDictionaryRef create_usb_device_matching(void) {
    // Modern macOS (Apple Silicon & Intel 10.11+) uses IOUSBHostDevice (same as libusb darwin_usb.c)
    CFMutableDictionaryRef m = IOServiceMatching("IOUSBHostDevice");
    return m ? m : IOServiceMatching(kIOUSBDeviceClassName);
}

static bool matches_starv_device(StarVUSBDriver *d, uint16_t vid, uint16_t pid, const char *prod, const char *mfg) {
    if (d->filter_vid != 0) {
        if (vid != d->filter_vid) return false;
        if (d->filter_pid != 0 && pid != d->filter_pid) return false;
        return true;
    }
    if (vid == STARV_MEIZU_VID) return true;
    static const char *kKeywords[] = {"starv", "meizu", "myvu", "xgg", "xr", "ar glasses", NULL};
    for (int i = 0; kKeywords[i] != NULL; i++) {
        if (str_contains_ci(prod, kKeywords[i]) || str_contains_ci(mfg, kKeywords[i])) {
            return true;
        }
    }
    return false;
}

// MARK: - Teardown Helpers (RunLoop Thread Only)

static void close_active_device(StarVUSBDriver *d, bool emit_disconnect, const char *reason) {
    bool was_connected = atomic_exchange(&d->connected, false);

    // 1. Abort all in-flight IOKit USB async transfers
    for (int i = 0; i < d->in_pipe_count; i++) {
        StarVInPipe *p = &d->in_pipes[i];
        if (p->iface && p->pipe_ref > 0) {
            (*p->iface)->AbortPipe(p->iface, p->pipe_ref);
        }
    }

    // Pump runloop briefly so aborted async callbacks complete before releasing interfaces
    if (d->runloop && atomic_load(&d->in_flight_count) > 0) {
        for (int tries = 0; tries < 20 && atomic_load(&d->in_flight_count) > 0; tries++) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
        }
    }

    pthread_mutex_lock(&d->lock);
    d->out_iface = NULL;
    d->out_pipe_ref = 0;
    d->out_pipe_transfer_type = 0;
    d->in_pipe_count = 0;

    // 2. Release IOKit USB interfaces
    for (int i = 0; i < d->claimed_count; i++) {
        if (d->claimed[i].async_source && d->runloop) {
            CFRunLoopRemoveSource(d->runloop, d->claimed[i].async_source, kCFRunLoopDefaultMode);
            CFRelease(d->claimed[i].async_source);
            d->claimed[i].async_source = NULL;
        }
        if (d->claimed[i].iface) {
            (*d->claimed[i].iface)->USBInterfaceClose(d->claimed[i].iface);
            (*d->claimed[i].iface)->Release(d->claimed[i].iface);
            d->claimed[i].iface = NULL;
        }
    }
    d->claimed_count = 0;

    if (d->usb_dev) {
        (*d->usb_dev)->USBDeviceClose(d->usb_dev);
        (*d->usb_dev)->Release(d->usb_dev);
        d->usb_dev = NULL;
    }
    if (d->active_usb_service != IO_OBJECT_NULL) {
        IOObjectRelease(d->active_usb_service);
        d->active_usb_service = IO_OBJECT_NULL;
    }

    // 3. Release IOHID fallback if active
    for (int i = 0; i < d->hid_device_count; i++) {
        if (d->hid_devices[i]) {
            IOHIDDeviceRegisterInputReportCallback(d->hid_devices[i], d->hid_report_bufs[i], 0, NULL, NULL);
            if (d->runloop) {
                IOHIDDeviceUnscheduleFromRunLoop(d->hid_devices[i], d->runloop, kCFRunLoopDefaultMode);
            }
            IOHIDDeviceClose(d->hid_devices[i], kIOHIDOptionsTypeNone);
            CFRelease(d->hid_devices[i]);
            d->hid_devices[i] = NULL;
        }
    }
    d->hid_device_count = 0;
    if (d->hid_manager) {
        if (d->runloop) {
            IOHIDManagerUnscheduleFromRunLoop(d->hid_manager, d->runloop, kCFRunLoopDefaultMode);
        }
        IOHIDManagerClose(d->hid_manager, kIOHIDOptionsTypeNone);
        CFRelease(d->hid_manager);
        d->hid_manager = NULL;
    }

    memset(&d->info, 0, sizeof(d->info));
    pthread_mutex_unlock(&d->lock);

    if (emit_disconnect && was_connected && d->on_state) {
        d->on_state(d->context, false, NULL, reason ? reason : "StarV View 已拔除，等待重新連接...");
    }
}

// MARK: - Multi-Buffered 500Hz Async USB Read Callback

static void submit_async_transfer(StarVAsyncTransfer *xfer);

static void async_read_callback(void *refCon, IOReturn result, void *arg0) {
    StarVAsyncTransfer *xfer = (StarVAsyncTransfer *)refCon;
    if (!xfer || !xfer->pipe || !xfer->pipe->driver) return;

    StarVInPipe *pipe = xfer->pipe;
    StarVUSBDriver *d = pipe->driver;

    xfer->in_flight = false;
    atomic_fetch_sub(&d->in_flight_count, 1);

    size_t bytes_read = (size_t)(uintptr_t)arg0;

    if (!atomic_load(&d->running) || !atomic_load(&d->connected)) {
        return;
    }

    if (result == kIOReturnSuccess) {
        if (bytes_read > 0 && d->on_packet) {
            d->on_packet(d->context, pipe->endpoint_addr, xfer->buffer, bytes_read);
        }
        submit_async_transfer(xfer);
    } else if (result == kIOUSBTransactionTimeout) {
        submit_async_transfer(xfer);
    } else if (result == kIOReturnAborted) {
        // Intentional shutdown / rescan
        return;
    } else if (result == kIOReturnNoDevice || result == kIOReturnNotResponding || result == kIOReturnNotAttached || result == kIOReturnNotOpen) {
        driver_log(d, "USB IN EP 0x%02x disconnected (IOReturn=0x%08x)", pipe->endpoint_addr, result);
        close_active_device(d, true, "StarV View USB 連線中斷，等待重新連接...");
    } else {
        // Transient stall or error -> clear stall and resubmit once
        if (pipe->iface) {
            (*pipe->iface)->ClearPipeStallBothEnds(pipe->iface, pipe->pipe_ref);
        }
        submit_async_transfer(xfer);
    }
}

static void submit_async_transfer(StarVAsyncTransfer *xfer) {
    StarVInPipe *pipe = xfer->pipe;
    StarVUSBDriver *d = pipe->driver;
    if (!atomic_load(&d->running) || !atomic_load(&d->connected) || !pipe->iface) return;

    uint32_t req_len = pipe->max_packet_size;
    if (req_len == 0 || req_len > STARV_MAX_PACKET_SIZE) req_len = 64;

    xfer->in_flight = true;
    atomic_fetch_add(&d->in_flight_count, 1);

    IOReturn kr = (*pipe->iface)->ReadPipeAsync(
        pipe->iface,
        pipe->pipe_ref,
        xfer->buffer,
        req_len,
        async_read_callback,
        xfer
    );
    if (kr != kIOReturnSuccess) {
        xfer->in_flight = false;
        atomic_fetch_sub(&d->in_flight_count, 1);
        driver_log(d, "ReadPipeAsync(EP 0x%02x) failed: 0x%08x", pipe->endpoint_addr, kr);
    }
}

// MARK: - IOHIDManager Fallback Callback

static void hid_input_report_callback(
    void *context,
    IOReturn result,
    void *sender,
    IOHIDReportType type,
    uint32_t reportID,
    uint8_t *report,
    CFIndex reportLength
) {
    (void)sender;
    (void)type;
    (void)reportID;
    StarVUSBDriver *d = (StarVUSBDriver *)context;
    if (!d || result != kIOReturnSuccess || !atomic_load(&d->running) || !atomic_load(&d->connected)) {
        return;
    }
    if (report && reportLength > 0 && d->on_packet) {
        d->on_packet(d->context, 0x83, report, (size_t)reportLength);
    }
}

static bool try_open_hid_fallback(StarVUSBDriver *d, uint16_t vid, uint16_t pid, const char *prod, const char *mfg) {
    IOHIDManagerRef mgr = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    if (!mgr) return false;

    CFMutableDictionaryRef match = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    int32_t vid32 = (int32_t)vid;
    int32_t pid32 = (int32_t)pid;
    CFNumberRef vidNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &vid32);
    CFNumberRef pidNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pid32);
    CFDictionarySetValue(match, CFSTR(kIOHIDVendorIDKey), vidNum);
    CFDictionarySetValue(match, CFSTR(kIOHIDProductIDKey), pidNum);
    CFRelease(vidNum);
    CFRelease(pidNum);

    IOHIDManagerSetDeviceMatching(mgr, match);
    CFRelease(match);

    IOReturn kr = IOHIDManagerOpen(mgr, kIOHIDOptionsTypeNone);
    if (kr != kIOReturnSuccess) {
        CFRelease(mgr);
        return false;
    }

    CFSetRef devSet = IOHIDManagerCopyDevices(mgr);
    if (!devSet || CFSetGetCount(devSet) == 0) {
        if (devSet) CFRelease(devSet);
        IOHIDManagerClose(mgr, kIOHIDOptionsTypeNone);
        CFRelease(mgr);
        return false;
    }

    CFIndex count = CFSetGetCount(devSet);
    IOHIDDeviceRef *devs = (IOHIDDeviceRef *)calloc((size_t)count, sizeof(IOHIDDeviceRef));
    CFSetGetValues(devSet, (const void **)devs);

    int opened = 0;
    for (CFIndex i = 0; i < count && opened < STARV_MAX_INTERFACES; i++) {
        IOHIDDeviceRef hdev = devs[i];
        if (IOHIDDeviceOpen(hdev, kIOHIDOptionsTypeNone) == kIOReturnSuccess) {
            CFRetain(hdev);
            IOHIDDeviceScheduleWithRunLoop(hdev, d->runloop, kCFRunLoopDefaultMode);
            IOHIDDeviceRegisterInputReportCallback(
                hdev,
                d->hid_report_bufs[opened],
                STARV_MAX_PACKET_SIZE,
                hid_input_report_callback,
                d
            );
            d->hid_devices[opened++] = hdev;
        }
    }
    free(devs);
    CFRelease(devSet);

    if (opened == 0) {
        IOHIDManagerClose(mgr, kIOHIDOptionsTypeNone);
        CFRelease(mgr);
        return false;
    }

    pthread_mutex_lock(&d->lock);
    d->hid_manager = mgr;
    d->hid_device_count = opened;
    d->info.vendor_id = vid;
    d->info.product_id = pid;
    d->info.num_interfaces = (uint8_t)opened;
    d->info.out_endpoint = 0x03;
    d->info.in_endpoint_count = 1;
    d->info.in_endpoints[0] = 0x83;
    d->info.transport = STARV_TRANSPORT_IOKIT_HID;
    strncpy(d->info.product_name, prod, sizeof(d->info.product_name) - 1);
    strncpy(d->info.manufacturer_name, mfg, sizeof(d->info.manufacturer_name) - 1);
    StarVUSBDeviceInfo info_copy = d->info;
    pthread_mutex_unlock(&d->lock);

    atomic_store(&d->connected, true);
    driver_log(d, "Opened StarV via IOHIDManager fallback (%d HID interface(s))", opened);
    if (d->on_state) {
        d->on_state(d->context, true, &info_copy, "已透過 IOHID 連接 StarV View");
    }
    return true;
}

// MARK: - IOKit USB Device Discovery & Claiming (Matches libsv_hid.so / mac_starv_imu.py)

static bool open_usb_service(StarVUSBDriver *d, io_service_t usb_service, uint16_t vid, uint16_t pid, const char *prod, const char *mfg) {
    IOCFPlugInInterface **plugIn = NULL;
    SInt32 score = 0;
    IOReturn kr = IOCreatePlugInInterfaceForService(
        usb_service, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugIn, &score
    );
    if (kr != kIOReturnSuccess || !plugIn) {
        driver_log(d, "IOCreatePlugInInterfaceForService(Device) failed: 0x%08x", kr);
        return false;
    }

    IOUSBDeviceInterface300 **dev = NULL;
    HRESULT hr = (*plugIn)->QueryInterface(
        plugIn, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID300), (LPVOID *)&dev
    );
    (*plugIn)->Release(plugIn);
    if (hr != S_OK || !dev) {
        driver_log(d, "QueryInterface(IOUSBDeviceInterface300) failed");
        return false;
    }

    // Open device briefly if needed to ensure configuration; ignore exclusive error because
    // macOS allows enumerating & opening individual vendor/HID interfaces without owning the whole device.
    bool dev_opened = ((*dev)->USBDeviceOpen(dev) == kIOReturnSuccess);
    if (dev_opened) {
        UInt8 numConf = 0;
        if ((*dev)->GetNumberOfConfigurations(dev, &numConf) == kIOReturnSuccess && numConf > 0) {
            UInt8 curConf = 0;
            if ((*dev)->GetConfiguration(dev, &curConf) == kIOReturnSuccess && curConf == 0) {
                IOUSBConfigurationDescriptorPtr confDesc = NULL;
                if ((*dev)->GetConfigurationDescriptorPtr(dev, 0, &confDesc) == kIOReturnSuccess && confDesc) {
                    (*dev)->SetConfiguration(dev, confDesc->bConfigurationValue);
                }
            }
        }
    }

    // Count total interfaces first (matches create_device() logic in libsv_hid.so)
    IOUSBFindInterfaceRequest req;
    req.bInterfaceClass = kIOUSBFindInterfaceDontCare;
    req.bInterfaceSubClass = kIOUSBFindInterfaceDontCare;
    req.bInterfaceProtocol = kIOUSBFindInterfaceDontCare;
    req.bAlternateSetting = kIOUSBFindInterfaceDontCare;

    io_iterator_t iface_iter = IO_OBJECT_NULL;
    kr = (*dev)->CreateInterfaceIterator(dev, &req, &iface_iter);
    if (kr != kIOReturnSuccess || iface_iter == IO_OBJECT_NULL) {
        if (dev_opened) (*dev)->USBDeviceClose(dev);
        (*dev)->Release(dev);
        return false;
    }

    io_service_t all_ifaces[16];
    uint8_t all_iface_nums[16];
    uint8_t all_iface_classes[16];
    int total_ifaces = 0;
    io_service_t s;
    while ((s = IOIteratorNext(iface_iter)) != IO_OBJECT_NULL) {
        if (total_ifaces < 16) {
            int32_t inum = total_ifaces;
            int32_t icls = 0;
            get_io_int_prop(s, CFSTR(kUSBInterfaceNumber), &inum);
            get_io_int_prop(s, CFSTR(kUSBInterfaceClass), &icls);
            all_ifaces[total_ifaces] = s;
            all_iface_nums[total_ifaces] = (uint8_t)inum;
            all_iface_classes[total_ifaces] = (uint8_t)icls;
            total_ifaces++;
        } else {
            IOObjectRelease(s);
        }
    }
    IOObjectRelease(iface_iter);

    // Match libsv_hid.so / mac_starv_imu.py:
    // >= 2 interfaces -> claim interfaces 3 & 4, OUT EP 0x03; < 2 -> claim interface 0, OUT EP 0x01
    uint8_t desired_out_ep = (total_ifaces >= 2) ? 0x03 : 0x01;
    driver_log(d, "Found StarV USB VID=0x%04x PID=0x%04x (%s) ifaces=%d", vid, pid, prod, total_ifaces);

    bool had_exclusive_error = false;

    for (int pass = 0; pass < 2; pass++) {
        // Pass 0: target interfaces (3 & 4, or 0)
        // Pass 1: fallback to any HID (0x03) or Vendor-Specific (0xFF) interface if Pass 0 didn't get OUT+IN
        if (pass == 1 && d->out_iface != NULL && d->in_pipe_count > 0) break;

        for (int i = 0; i < total_ifaces && d->claimed_count < STARV_MAX_INTERFACES; i++) {
            uint8_t inum = all_iface_nums[i];
            uint8_t icls = all_iface_classes[i];

            if (pass == 0) {
                if (total_ifaces >= 2) {
                    if (inum != 3 && inum != 4) continue;
                } else {
                    if (inum != 0) continue;
                }
            } else {
                if (icls != 0x03 && icls != 0xFF) continue;
                bool already = false;
                for (int c = 0; c < d->claimed_count; c++) {
                    if (d->claimed[c].iface_number == inum) { already = true; break; }
                }
                if (already) continue;
            }

            IOCFPlugInInterface **iPlug = NULL;
            SInt32 iScore = 0;
            if (IOCreatePlugInInterfaceForService(
                    all_ifaces[i], kIOUSBInterfaceUserClientTypeID, kIOCFPlugInInterfaceID, &iPlug, &iScore
                ) != kIOReturnSuccess || !iPlug) {
                continue;
            }

            IOUSBInterfaceInterface300 **intf = NULL;
            HRESULT ihr = (*iPlug)->QueryInterface(
                iPlug, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID300), (LPVOID *)&intf
            );
            (*iPlug)->Release(iPlug);
            if (ihr != S_OK || !intf) continue;

            IOReturn openRes = (*intf)->USBInterfaceOpen(intf);
            if (openRes == kIOReturnExclusiveAccess) {
                // Try seize once (safe for vendor/custom IMU interfaces on macOS)
                openRes = (*intf)->USBInterfaceOpenSeize(intf);
            }
            if (openRes != kIOReturnSuccess) {
                if (openRes == kIOReturnExclusiveAccess) had_exclusive_error = true;
                driver_log(d, "Interface %u (class=0x%02x) open failed: 0x%08x", inum, icls, openRes);
                (*intf)->Release(intf);
                continue;
            }

            CFRunLoopSourceRef asyncSrc = NULL;
            if ((*intf)->CreateInterfaceAsyncEventSource(intf, &asyncSrc) == kIOReturnSuccess && asyncSrc) {
                CFRunLoopAddSource(d->runloop, asyncSrc, kCFRunLoopDefaultMode);
            }

            d->claimed[d->claimed_count].iface = intf;
            d->claimed[d->claimed_count].async_source = asyncSrc;
            d->claimed[d->claimed_count].iface_number = inum;
            d->claimed_count++;

            UInt8 numEndpoints = 0;
            (*intf)->GetNumEndpoints(intf, &numEndpoints);
            for (UInt8 pipeRef = 1; pipeRef <= numEndpoints; pipeRef++) {
                UInt8 direction = 0, number = 0, transferType = 0, interval = 0;
                UInt16 maxPacketSize = 0;
                if ((*intf)->GetPipeProperties(intf, pipeRef, &direction, &number, &transferType, &maxPacketSize, &interval) != kIOReturnSuccess) {
                    continue;
                }
                uint8_t epAddr = number | ((direction == kUSBIn) ? 0x80 : 0x00);
                driver_log(d, "  IF%u pipe=%u EP=0x%02x(%s) type=%u maxPkt=%u interval=%u",
                           inum, pipeRef, epAddr, (direction == kUSBIn) ? "IN" : "OUT",
                           transferType, maxPacketSize, interval);

                if (direction == kUSBOut) {
                    if (epAddr == desired_out_ep || d->out_iface == NULL) {
                        d->out_iface = intf;
                        d->out_pipe_ref = pipeRef;
                        d->out_pipe_transfer_type = transferType;
                        d->info.out_endpoint = epAddr;
                    }
                } else if (direction == kUSBIn && d->in_pipe_count < STARV_MAX_IN_PIPES) {
                    StarVInPipe *p = &d->in_pipes[d->in_pipe_count++];
                    memset(p, 0, sizeof(*p));
                    p->driver = d;
                    p->iface = intf;
                    p->pipe_ref = pipeRef;
                    p->endpoint_addr = epAddr;
                    p->max_packet_size = (maxPacketSize > 0 && maxPacketSize <= STARV_MAX_PACKET_SIZE) ? maxPacketSize : 64;
                    for (int u = 0; u < STARV_URBS_PER_PIPE; u++) {
                        p->transfers[u].pipe = p;
                    }
                }
            }
        }
    }

    for (int i = 0; i < total_ifaces; i++) {
        IOObjectRelease(all_ifaces[i]);
    }

    if (d->out_iface == NULL || d->in_pipe_count == 0) {
        if (dev_opened) (*dev)->USBDeviceClose(dev);
        (*dev)->Release(dev);
        close_active_device(d, false, NULL);
        if (had_exclusive_error) {
            driver_log(d, "USB interfaces held exclusively by kernel HID; trying IOHIDManager fallback...");
            return try_open_hid_fallback(d, vid, pid, prod, mfg);
        }
        return false;
    }

    // Clear stalls on OUT and IN pipes
    (*d->out_iface)->ClearPipeStallBothEnds(d->out_iface, d->out_pipe_ref);
    for (int i = 0; i < d->in_pipe_count; i++) {
        (*d->in_pipes[i].iface)->ClearPipeStallBothEnds(d->in_pipes[i].iface, d->in_pipes[i].pipe_ref);
    }

    IOObjectRetain(usb_service);
    pthread_mutex_lock(&d->lock);
    d->active_usb_service = usb_service;
    d->usb_dev = dev_opened ? dev : NULL;
    if (!dev_opened) (*dev)->Release(dev);
    d->info.vendor_id = vid;
    d->info.product_id = pid;
    d->info.num_interfaces = (uint8_t)total_ifaces;
    d->info.in_endpoint_count = (uint8_t)d->in_pipe_count;
    for (int i = 0; i < d->in_pipe_count; i++) {
        d->info.in_endpoints[i] = d->in_pipes[i].endpoint_addr;
    }
    d->info.transport = STARV_TRANSPORT_IOKIT_USB_ASYNC;
    strncpy(d->info.product_name, prod, sizeof(d->info.product_name) - 1);
    strncpy(d->info.manufacturer_name, mfg, sizeof(d->info.manufacturer_name) - 1);
    StarVUSBDeviceInfo info_copy = d->info;
    pthread_mutex_unlock(&d->lock);

    atomic_store(&d->connected, true);

    // Queue 4 concurrent async URBs per IN pipe for true zero-drop 500Hz streaming
    for (int i = 0; i < d->in_pipe_count; i++) {
        for (int u = 0; u < STARV_URBS_PER_PIPE; u++) {
            submit_async_transfer(&d->in_pipes[i].transfers[u]);
        }
    }

    driver_log(d, "Started IOKit USB Async 500Hz pipeline (%d IN pipe(s) × %d URBs)",
               d->in_pipe_count, STARV_URBS_PER_PIPE);
    if (d->on_state) {
        d->on_state(d->context, true, &info_copy, "已透過原生 IOKit USB 連接 StarV View");
    }
    return true;
}

static void scan_and_connect(StarVUSBDriver *d) {
    if (atomic_load(&d->connected)) return;

    CFMutableDictionaryRef match = create_usb_device_matching();
    if (!match) return;

    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) != kIOReturnSuccess) {
        return;
    }

    bool found = false;
    io_service_t service;
    while ((service = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        int32_t vid = 0, pid = 0;
        char prod[128] = {0}, mfg[128] = {0};
        get_io_int_prop(service, CFSTR(kUSBVendorID), &vid);
        get_io_int_prop(service, CFSTR(kUSBProductID), &pid);
        get_io_str_prop_fallback(service, CFSTR("USB Product Name"), CFSTR("kUSBProductString"), prod, sizeof(prod));
        get_io_str_prop_fallback(service, CFSTR("USB Vendor Name"), CFSTR("kUSBVendorString"), mfg, sizeof(mfg));

        if (matches_starv_device(d, (uint16_t)vid, (uint16_t)pid, prod, mfg)) {
            if (open_usb_service(d, service, (uint16_t)vid, (uint16_t)pid, prod, mfg)) {
                found = true;
                IOObjectRelease(service);
                break;
            }
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iter);

    if (!found && d->on_state) {
        d->on_state(d->context, false, NULL, "等待 StarV View USB IMU（支援熱插拔自動連接）");
    }
}

// MARK: - USB Hotplug Callbacks

static void usb_device_matched_cb(void *refCon, io_iterator_t iterator) {
    StarVUSBDriver *d = (StarVUSBDriver *)refCon;
    bool should_scan = false;
    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        if (d && !atomic_load(&d->connected)) {
            int32_t vid = 0, pid = 0;
            char prod[128] = {0}, mfg[128] = {0};
            get_io_int_prop(service, CFSTR(kUSBVendorID), &vid);
            get_io_int_prop(service, CFSTR(kUSBProductID), &pid);
            get_io_str_prop_fallback(service, CFSTR("USB Product Name"), CFSTR("kUSBProductString"), prod, sizeof(prod));
            get_io_str_prop_fallback(service, CFSTR("USB Vendor Name"), CFSTR("kUSBVendorString"), mfg, sizeof(mfg));
            if (matches_starv_device(d, (uint16_t)vid, (uint16_t)pid, prod, mfg)) {
                should_scan = true;
            }
        }
        IOObjectRelease(service);
    }
    if (d && should_scan && atomic_load(&d->running)) {
        // Brief settle wait so USB interfaces finish enumerating after hotplug
        usleep(120000);
        scan_and_connect(d);
    }
}

static void usb_device_terminated_cb(void *refCon, io_iterator_t iterator) {
    StarVUSBDriver *d = (StarVUSBDriver *)refCon;
    bool active_removed = false;
    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        if (d && d->active_usb_service != IO_OBJECT_NULL && IOObjectIsEqualTo(service, d->active_usb_service)) {
            active_removed = true;
        }
        IOObjectRelease(service);
    }
    if (d && active_removed) {
        driver_log(d, "Hotplug: StarV View USB detached");
        close_active_device(d, true, "StarV View 已拔除，等待重新連接...");
    }
}

static void control_source_perform(void *info) {
    StarVUSBDriver *d = (StarVUSBDriver *)info;
    if (!d) return;
    if (atomic_load(&d->want_stop)) {
        close_active_device(d, false, NULL);
        CFRunLoopStop(d->runloop);
        return;
    }
    if (atomic_exchange(&d->want_rescan, false)) {
        close_active_device(d, false, NULL);
        scan_and_connect(d);
    }
}

// MARK: - Dedicated High-Priority IOKit RunLoop Thread

static void *usb_thread_main(void *arg) {
    StarVUSBDriver *d = (StarVUSBDriver *)arg;

    // Elevate thread QoS for low-jitter 500Hz IMU callbacks
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_setname_np("com.starv.usb.imu500hz");

    d->runloop = CFRunLoopGetCurrent();
    CFRetain(d->runloop);

    CFRunLoopSourceContext srcCtx = {0};
    srcCtx.info = d;
    srcCtx.perform = control_source_perform;
    d->control_source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &srcCtx);
    CFRunLoopAddSource(d->runloop, d->control_source, kCFRunLoopDefaultMode);

    // Register USB attach/detach hotplug notifications
    d->notify_port = IONotificationPortCreate(kIOMainPortDefault);
    if (d->notify_port) {
        CFRunLoopSourceRef nSrc = IONotificationPortGetRunLoopSource(d->notify_port);
        CFRunLoopAddSource(d->runloop, nSrc, kCFRunLoopDefaultMode);

        CFMutableDictionaryRef m1 = create_usb_device_matching();
        if (m1) {
            if (IOServiceAddMatchingNotification(d->notify_port, kIOFirstMatchNotification, m1, usb_device_matched_cb, d, &d->match_iter) == kIOReturnSuccess) {
                // Drain initial iterator without blocking; explicit scan_and_connect runs next
                io_service_t s;
                while ((s = IOIteratorNext(d->match_iter)) != IO_OBJECT_NULL) {
                    IOObjectRelease(s);
                }
            }
        }
        CFMutableDictionaryRef m2 = create_usb_device_matching();
        if (m2) {
            if (IOServiceAddMatchingNotification(d->notify_port, kIOTerminatedNotification, m2, usb_device_terminated_cb, d, &d->term_iter) == kIOReturnSuccess) {
                io_service_t s;
                while ((s = IOIteratorNext(d->term_iter)) != IO_OBJECT_NULL) {
                    IOObjectRelease(s);
                }
            }
        }
    }

    pthread_mutex_lock(&d->lock);
    d->runloop_ready = true;
    pthread_cond_signal(&d->ready_cond);
    pthread_mutex_unlock(&d->lock);

    // Initial scan for already-connected glasses
    scan_and_connect(d);

    CFRunLoopRun();

    // Cleanup RunLoop resources
    close_active_device(d, false, NULL);

    if (d->match_iter != IO_OBJECT_NULL) {
        IOObjectRelease(d->match_iter);
        d->match_iter = IO_OBJECT_NULL;
    }
    if (d->term_iter != IO_OBJECT_NULL) {
        IOObjectRelease(d->term_iter);
        d->term_iter = IO_OBJECT_NULL;
    }
    if (d->notify_port) {
        IONotificationPortDestroy(d->notify_port);
        d->notify_port = NULL;
    }
    if (d->control_source) {
        CFRunLoopRemoveSource(d->runloop, d->control_source, kCFRunLoopDefaultMode);
        CFRelease(d->control_source);
        d->control_source = NULL;
    }
    CFRelease(d->runloop);
    d->runloop = NULL;
    return NULL;
}

// MARK: - Public C API

StarVUSBDriver *starv_usb_create(
    uint16_t filter_vid,
    uint16_t filter_pid,
    void *context,
    StarVPacketCallback on_packet,
    StarVStateCallback on_state,
    StarVLogCallback on_log
) {
    StarVUSBDriver *d = (StarVUSBDriver *)calloc(1, sizeof(StarVUSBDriver));
    if (!d) return NULL;
    d->filter_vid = filter_vid;
    d->filter_pid = filter_pid;
    d->context = context;
    d->on_packet = on_packet;
    d->on_state = on_state;
    d->on_log = on_log;
    pthread_mutex_init(&d->lock, NULL);
    pthread_cond_init(&d->ready_cond, NULL);
    return d;
}

bool starv_usb_start(StarVUSBDriver *d) {
    if (!d || d->thread_started) return false;
    atomic_store(&d->running, true);
    atomic_store(&d->want_stop, false);
    atomic_store(&d->want_rescan, false);

    if (pthread_create(&d->thread, NULL, usb_thread_main, d) != 0) {
        atomic_store(&d->running, false);
        return false;
    }
    d->thread_started = true;

    pthread_mutex_lock(&d->lock);
    while (!d->runloop_ready) {
        pthread_cond_wait(&d->ready_cond, &d->lock);
    }
    pthread_mutex_unlock(&d->lock);
    return true;
}

void starv_usb_rescan(StarVUSBDriver *d) {
    if (!d || !d->thread_started) return;
    atomic_store(&d->want_rescan, true);
    if (d->control_source && d->runloop) {
        CFRunLoopSourceSignal(d->control_source);
        CFRunLoopWakeUp(d->runloop);
    }
}

int32_t starv_usb_write(StarVUSBDriver *d, const uint8_t *data, size_t length) {
    if (!d || !data || length == 0) return -1;
    pthread_mutex_lock(&d->lock);
    if (d->info.transport == STARV_TRANSPORT_IOKIT_USB_ASYNC && d->out_iface != NULL && d->out_pipe_ref > 0) {
        IOUSBInterfaceInterface300 **iface = d->out_iface;
        uint8_t pipeRef = d->out_pipe_ref;
        uint8_t xferType = d->out_pipe_transfer_type;
        uint8_t copy[STARV_MAX_PACKET_SIZE];
        size_t clamped = length > STARV_MAX_PACKET_SIZE ? STARV_MAX_PACKET_SIZE : length;
        memcpy(copy, data, clamped);
        IOReturn kr;
        if (xferType == kUSBBulk) {
            kr = (*iface)->WritePipeTO(iface, pipeRef, copy, (UInt32)clamped, 1000, 1500);
            if (kr == kIOReturnBadArgument) {
                kr = (*iface)->WritePipe(iface, pipeRef, copy, (UInt32)clamped);
            }
        } else {
            kr = (*iface)->WritePipe(iface, pipeRef, copy, (UInt32)clamped);
        }
        if (kr == kIOUSBPipeStalled) {
            (*iface)->ClearPipeStallBothEnds(iface, pipeRef);
            kr = (xferType == kUSBBulk)
                ? (*iface)->WritePipeTO(iface, pipeRef, copy, (UInt32)clamped, 1000, 1500)
                : (*iface)->WritePipe(iface, pipeRef, copy, (UInt32)clamped);
        }
        pthread_mutex_unlock(&d->lock);
        return (kr == kIOReturnSuccess) ? (int32_t)clamped : -1;
    } else if (d->info.transport == STARV_TRANSPORT_IOKIT_HID && d->hid_device_count > 0) {
        int32_t ok_len = -1;
        for (int i = 0; i < d->hid_device_count; i++) {
            if (!d->hid_devices[i]) continue;
            IOReturn kr = IOHIDDeviceSetReport(
                d->hid_devices[i], kIOHIDReportTypeOutput, data[0], data, (CFIndex)length
            );
            if (kr != kIOReturnSuccess) {
                kr = IOHIDDeviceSetReport(
                    d->hid_devices[i], kIOHIDReportTypeOutput, 0, data, (CFIndex)length
                );
            }
            if (kr == kIOReturnSuccess) {
                ok_len = (int32_t)length;
                break;
            }
        }
        pthread_mutex_unlock(&d->lock);
        return ok_len;
    }
    pthread_mutex_unlock(&d->lock);
    return -1;
}

void starv_usb_destroy(StarVUSBDriver *d) {
    if (!d) return;
    atomic_store(&d->running, false);
    atomic_store(&d->want_stop, true);
    if (d->thread_started) {
        if (d->control_source && d->runloop) {
            CFRunLoopSourceSignal(d->control_source);
            CFRunLoopWakeUp(d->runloop);
        }
        pthread_join(d->thread, NULL);
        d->thread_started = false;
    }
    pthread_cond_destroy(&d->ready_cond);
    pthread_mutex_destroy(&d->lock);
    free(d);
}

size_t starv_usb_list_devices(char *out_buf, size_t out_cap) {
    if (!out_buf || out_cap == 0) return 0;
    out_buf[0] = '\0';

    CFMutableDictionaryRef match = create_usb_device_matching();
    if (!match) return 0;
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) != kIOReturnSuccess) {
        return 0;
    }

    size_t pos = 0;
    io_service_t service;
    while ((service = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        int32_t vid = 0, pid = 0;
        char prod[128] = {0}, mfg[128] = {0};
        get_io_int_prop(service, CFSTR(kUSBVendorID), &vid);
        get_io_int_prop(service, CFSTR(kUSBProductID), &pid);
        get_io_str_prop_fallback(service, CFSTR("USB Product Name"), CFSTR("kUSBProductString"), prod, sizeof(prod));
        get_io_str_prop_fallback(service, CFSTR("USB Vendor Name"), CFSTR("kUSBVendorString"), mfg, sizeof(mfg));
        IOObjectRelease(service);

        if (vid == 0 && pid == 0) continue;
        int n = snprintf(out_buf + pos, out_cap - pos, "  VID=0x%04x PID=0x%04x  %s %s\n",
                         vid & 0xFFFF, pid & 0xFFFF, mfg, prod);
        if (n > 0) {
            size_t avail = out_cap - pos - 1;
            pos += ((size_t)n < avail) ? (size_t)n : avail;
            if (pos >= out_cap - 1) break;
        }
    }
    IOObjectRelease(iter);
    return pos;
}
