// Deliberately private to the Rust bridge. No credential read/write ABI is
// exposed in the Swift header.
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

static CFMutableDictionaryRef item_query(const uint8_t *slot) {
    CFStringRef account = CFStringCreateWithBytes(kCFAllocatorDefault, slot, 64,
                                                 kCFStringEncodingASCII, false);
    if (!account) return NULL;
    CFMutableDictionaryRef query =
        CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                                 &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (query) {
        CFDictionarySetValue(query, kSecClass, kSecClassGenericPassword);
        CFDictionarySetValue(query, kSecAttrService,
                             CFSTR("dev.agentwechat.xiaomei.remembered.v1"));
        CFDictionarySetValue(query, kSecAttrAccount, account);
        CFDictionarySetValue(query, kSecAttrSynchronizable, kCFBooleanFalse);
    }
    CFRelease(account);
    return query;
}

__attribute__((visibility("hidden")))
int32_t xm_vault_status(const uint8_t *slot) {
    CFMutableDictionaryRef query = item_query(slot);
    if (!query) return errSecAllocate;
    // Never request credential bytes for an existence check.
    CFDictionarySetValue(query, kSecReturnAttributes, kCFBooleanTrue);
    CFDictionarySetValue(query, kSecMatchLimit, kSecMatchLimitOne);
    CFTypeRef attributes = NULL;
    OSStatus result = SecItemCopyMatching(query, &attributes);
    if (attributes) CFRelease(attributes);
    CFRelease(query);
    return result;
}

__attribute__((visibility("hidden")))
int32_t xm_vault_load(const uint8_t *slot, uint8_t *output, size_t capacity, size_t *written) {
    CFMutableDictionaryRef query = item_query(slot);
    if (!query) return errSecAllocate;
    CFDictionarySetValue(query, kSecReturnData, kCFBooleanTrue);
    CFDictionarySetValue(query, kSecMatchLimit, kSecMatchLimitOne);
    CFTypeRef value = NULL;
    OSStatus result = SecItemCopyMatching(query, &value);
    CFRelease(query);
    *written = 0;
    if (result == errSecSuccess) {
        if (!value || CFGetTypeID(value) != CFDataGetTypeID()) {
            result = errSecDecode;
        } else {
            CFIndex size = CFDataGetLength((CFDataRef)value);
            if (size <= 0 || (size_t)size > capacity) {
                result = errSecDecode;
            } else {
                memcpy(output, CFDataGetBytePtr((CFDataRef)value), (size_t)size);
                *written = (size_t)size;
            }
        }
    }
    if (value) CFRelease(value);
    return result;
}

__attribute__((visibility("hidden")))
int32_t xm_vault_save(const uint8_t *slot, const uint8_t *value, size_t size) {
    CFMutableDictionaryRef query = item_query(slot);
    if (!query) return errSecAllocate;
    CFDataRef data = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, value, (CFIndex)size,
                                                kCFAllocatorNull);
    if (!data) {
        CFRelease(query);
        return errSecAllocate;
    }
    const void *keys[] = { kSecAttrAccessible, kSecValueData };
    const void *values[] = { kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, data };
    CFDictionaryRef updates = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 2,
                                  &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    OSStatus result = updates ? SecItemUpdate(query, updates) : errSecAllocate;
    if (result == errSecItemNotFound) {
        CFDictionarySetValue(query, kSecAttrAccessible, values[0]);
        CFDictionarySetValue(query, kSecValueData, data);
        result = SecItemAdd(query, NULL);
    }
    if (updates) CFRelease(updates);
    CFRelease(query);
    CFRelease(data);
    return result;
}

__attribute__((visibility("hidden")))
int32_t xm_vault_delete(const uint8_t *slot) {
    CFMutableDictionaryRef query = item_query(slot);
    if (!query) return errSecAllocate;
    OSStatus result = SecItemDelete(query);
    CFRelease(query);
    return result;
}
