#ifndef StarVUSBDriver_h
#define StarVUSBDriver_h

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct StarVUSBDriver StarVUSBDriver;

typedef enum {
    STARV_TRANSPORT_NONE = 0,
    STARV_TRANSPORT_IOKIT_USB_ASYNC = 1,
    STARV_TRANSPORT_IOKIT_HID = 2,
} StarVTransportKind;

typedef struct {
    uint16_t vendor_id;
    uint16_t product_id;
    uint8_t num_interfaces;
    uint8_t out_endpoint;
    uint8_t in_endpoint_count;
    uint8_t in_endpoints[8];
    StarVTransportKind transport;
    char product_name[128];
    char manufacturer_name[128];
} StarVUSBDeviceInfo;

typedef void (*StarVPacketCallback)(
    void * _Nullable context,
    uint8_t endpoint_addr,
    const uint8_t * _Nonnull data,
    size_t length
);

typedef void (*StarVStateCallback)(
    void * _Nullable context,
    bool connected,
    const StarVUSBDeviceInfo * _Nullable info,
    const char * _Nonnull message
);

typedef void (*StarVLogCallback)(
    void * _Nullable context,
    const char * _Nonnull message
);

/// Creates a native macOS IOKit USB/HID driver instance for Meizu / MYVU StarV View AR glasses.
/// Zero Python and zero libusb dependency: uses multi-buffered IOKit ReadPipeAsync (4 URBs/pipe)
/// for zero-drop 500Hz streaming, with automatic IOHIDManager fallback and USB hotplug notifications.
StarVUSBDriver * _Nullable starv_usb_create(
    uint16_t filter_vid, // 0 = auto-detect (Meizu 0x2A45 + StarV/MYVU/XGG keywords)
    uint16_t filter_pid, // 0 = any
    void * _Nullable context,
    StarVPacketCallback _Nullable on_packet,
    StarVStateCallback _Nullable on_state,
    StarVLogCallback _Nullable on_log
);

/// Starts the dedicated high-priority IOKit CFRunLoop thread, registers USB hotplug notifications,
/// and scans for already-attached StarV View glasses.
bool starv_usb_start(StarVUSBDriver * _Nonnull driver);

/// Triggers an immediate rescan and reconnect attempt (thread-safe).
void starv_usb_rescan(StarVUSBDriver * _Nonnull driver);

/// Writes a raw command packet (64-byte or 8-byte) to the active OUT endpoint / HID report.
/// Thread-safe; returns number of bytes written or -1 on error.
int32_t starv_usb_write(
    StarVUSBDriver * _Nonnull driver,
    const uint8_t * _Nonnull data,
    size_t length
);

/// Stops streaming, releases USB interfaces, tears down RunLoop thread, and frees memory.
void starv_usb_destroy(StarVUSBDriver * _Nonnull driver);

/// Enumerates currently attached USB devices into a formatted string (for CLI `--list` / debug).
/// Returns number of bytes written (excluding NUL).
size_t starv_usb_list_devices(char * _Nonnull out_buf, size_t out_cap);

#ifdef __cplusplus
}
#endif

#endif /* StarVUSBDriver_h */
