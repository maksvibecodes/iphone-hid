// HID report map and SDP record (IOBluetooth dictionary format) for iphonehidd.
// iPhones cache the record when they pair, so change it only together with a re-pair.
#pragma once
#import <Foundation/Foundation.h>

// Report 2 keyboard (first collection: iOS takes the device type from it), report 1 absolute mouse,
// report 7 relative mouse with wheel.
static const uint8_t kMap[] = {
    0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x85, 0x02,                         // Keyboard, Report ID 2
    0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01,             //   modifiers
    0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
    0x95, 0x01, 0x75, 0x08, 0x81, 0x03,                                     //   reserved
    0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x26, 0xFF, 0x00,                   //   6 keys
    0x05, 0x07, 0x19, 0x00, 0x2A, 0xFF, 0x00, 0x81, 0x00,
    0xC0,
    0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x85, 0x01,                         // Mouse, Report ID 1 (absolute)
    0x09, 0x01, 0xA1, 0x00,
    0x05, 0x09, 0x19, 0x01, 0x29, 0x03, 0x15, 0x00, 0x25, 0x01, 0x95, 0x03, 0x75, 0x01, 0x81, 0x02,
    0x95, 0x01, 0x75, 0x05, 0x81, 0x03,
    0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x16, 0x00, 0x00, 0x26, 0xFF, 0x7F,
    0x75, 0x10, 0x95, 0x02, 0x81, 0x02,
    0xC0, 0xC0,
    0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x85, 0x07,                         // Mouse, Report ID 7 (relative)
    0x09, 0x01, 0xA1, 0x00,
    0x05, 0x09, 0x19, 0x01, 0x29, 0x03, 0x15, 0x00, 0x25, 0x01, 0x95, 0x03, 0x75, 0x01, 0x81, 0x02,
    0x95, 0x01, 0x75, 0x05, 0x81, 0x03,
    0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x09, 0x38, 0x15, 0x81, 0x25, 0x7F,
    0x75, 0x08, 0x95, 0x03, 0x81, 0x06,
    0xC0, 0xC0,
};

static NSDictionary *UINTE(unsigned v, int size) { return @{@"DataElementType" : @1, @"DataElementSize" : @(size), @"DataElementValue" : @(v)}; }
static NSDictionary *UUID16(unsigned v) {
    uint8_t b[2] = {(uint8_t)(v >> 8), (uint8_t)(v & 0xFF)};
    return @{@"DataElementType" : @3, @"DataElementSize" : @2, @"DataElementValue" : [NSData dataWithBytes:b length:2]};
}
static NSDictionary *BOOLE(BOOL v) { return @{@"DataElementType" : @5, @"DataElementSize" : @1, @"DataElementValue" : @(v)}; }
static NSDictionary *STRE(id v) { return @{@"DataElementType" : @4, @"DataElementValue" : v}; }

// NSDictionary that enumerates its keys in ascending order: bluetoothd rejects SDP records whose
// attributes are out of order, and IOBluetooth's converter walks the keys in enumeration order.
@interface SortedDict : NSDictionary
@property(strong) NSDictionary *inner;
@property(strong) NSArray *sortedKeys;
@end
@implementation SortedDict
- (instancetype)initWithDict:(NSDictionary *)d {
    if ((self = [super init])) {
        _inner = d;
        _sortedKeys = [d.allKeys sortedArrayUsingSelector:@selector(compare:)];
    }
    return self;
}
- (NSUInteger)count { return self.inner.count; }
- (id)objectForKey:(id)k { return self.inner[k]; }
- (NSEnumerator *)keyEnumerator { return self.sortedKeys.objectEnumerator; }
- (NSArray *)allKeys { return self.sortedKeys; }
- (void)enumerateKeysAndObjectsWithOptions:(NSEnumerationOptions)o usingBlock:(void (NS_NOESCAPE ^)(id, id, BOOL *))b {
    BOOL stop = NO;
    for (id k in self.sortedKeys) { b(k, self.inner[k], &stop); if (stop) break; }
}
- (void)enumerateKeysAndObjectsUsingBlock:(void (NS_NOESCAPE ^)(id, id, BOOL *))b { [self enumerateKeysAndObjectsWithOptions:0 usingBlock:b]; }
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)s objects:(id __unsafe_unretained[])buf count:(NSUInteger)n {
    return [self.sortedKeys countByEnumeratingWithState:s objects:buf count:n];
}
@end

static NSDictionary *HIDRecordDictionary(void) {
    NSData *map = [NSData dataWithBytes:kMap length:sizeof(kMap)];
    return [[SortedDict alloc] initWithDict:@{
        @"0001 - ServiceClassIDList" : @[ UUID16(0x1124) ],
        @"0004 - ProtocolDescriptorList" : @[ @[ UUID16(0x0100), UINTE(0x11, 2) ], @[ UUID16(0x0011) ] ],
        @"0005 - BrowseGroupList" : @[ UUID16(0x1002) ],
        @"0006 - LanguageBaseAttributeIDList" : @[ UINTE(0x656E, 2), UINTE(0x006A, 2), UINTE(0x0100, 2) ],
        @"0009 - BluetoothProfileDescriptorList" : @[ @[ UUID16(0x1124), UINTE(0x0101, 2) ] ],
        @"000D - AdditionalProtocolDescriptorLists" : @[ @[ @[ UUID16(0x0100), UINTE(0x13, 2) ], @[ UUID16(0x0011) ] ] ],
        @"0100 - ServiceName" : STRE(@"iPhone HID"),
        @"0101 - ServiceDescription" : STRE(@"Keyboard and mouse"),
        @"0102 - ProviderName" : STRE(@"iphone-hid"),
        @"0201 - HIDParserVersion" : UINTE(0x0111, 2),
        @"0202 - HIDDeviceSubclass" : UINTE(0xC0, 1),
        @"0203 - HIDCountryCode" : UINTE(0x00, 1),
        @"0204 - HIDVirtualCable" : BOOLE(YES),
        @"0205 - HIDReconnectInitiate" : BOOLE(YES),
        @"0206 - HIDDescriptorList" : @[ @[ UINTE(0x22, 1), STRE(map) ] ],
        @"0207 - HIDLANGIDBaseList" : @[ @[ UINTE(0x0409, 2), UINTE(0x0100, 2) ] ],
        @"0209 - HIDBatteryPower" : BOOLE(YES),
        @"020A - HIDRemoteWake" : BOOLE(YES),
        @"020B - HIDProfileVersion" : UINTE(0x0100, 2),
        @"020C - HIDSupervisionTimeout" : UINTE(0x0C80, 2),
        @"020D - HIDNormallyConnectable" : BOOLE(NO),
        @"020E - HIDBootDevice" : BOOLE(NO),
    }];
}
