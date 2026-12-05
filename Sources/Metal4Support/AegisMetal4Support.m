#import "AegisMetal4Support.h"

#include <Availability.h>
#include <string.h>

/* Runtime availability cannot make declarations absent from an older SDK typecheck. */
#if defined(__MAC_OS_X_VERSION_MAX_ALLOWED) \
    && __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000 \
    && __has_include(<Metal/MTL4CommandQueue.h>) \
    && __has_include(<Metal/MTL4CommandBuffer.h>) \
    && __has_include(<Metal/MTL4ComputeCommandEncoder.h>)
#define AEGIS_METAL4_SDK_AVAILABLE 1
#else
#define AEGIS_METAL4_SDK_AVAILABLE 0
#endif

#if AEGIS_METAL4_SDK_AVAILABLE
#import <Metal/MTL4CommandBuffer.h>
#import <Metal/MTL4CommandQueue.h>
#import <Metal/MTL4ComputeCommandEncoder.h>
#endif

static NSDictionary<NSString *, id> *AegisReport(NSString *status,
                                                 NSString *sdkAPI,
                                                 NSString *osAPI,
                                                 NSString *device,
                                                 NSString *metal4Family,
                                                 NSString *commandQueue,
                                                 NSString *explicitResidency,
                                                 NSString *sharedEventCompletion,
                                                 NSString *gpuReadback,
                                                 NSInteger matchedByteCount,
                                                 NSString * _Nullable failureCode) {
    return @{
        @"schemaVersion": @1,
        @"backend": @"metal4",
        @"status": status,
        @"scope": @"one_shot_4kib_fill",
        @"qualification": @"not_qualified",
        @"completionTimeoutMilliseconds": @3000,
        @"sdkAPI": sdkAPI,
        @"osAPI": osAPI,
        @"device": device,
        @"metal4Family": metal4Family,
        @"commandQueue": commandQueue,
        @"explicitResidency": explicitResidency,
        @"sharedEventCompletion": sharedEventCompletion,
        @"gpuReadback": gpuReadback,
        @"matchedByteCount": matchedByteCount >= 0 ? @(matchedByteCount) : [NSNull null],
        @"failureCode": failureCode ?: [NSNull null]
    };
}

static NSDictionary<NSString *, id> *AegisFinishReport(NSDictionary<NSString *, id> *report,
                                                        void (^ _Nullable completionHandler)(void)) {
    if (completionHandler) {
        completionHandler();
    }
    return report;
}

#if AEGIS_METAL4_SDK_AVAILABLE
static void AegisRetainResourcesUntilCompletion(id<MTL4CommandQueue> queue,
                                                 id<MTL4CommandBuffer> commandBuffer,
                                                 id<MTL4CommandAllocator> allocator,
                                                 id<MTLResidencySet> residency,
                                                 id<MTLSharedEvent> event,
                                                 id<MTLBuffer> buffer,
                                                 id<MTL4ComputeCommandEncoder> encoder,
                                                 void (^ _Nullable completionHandler)(void)) API_AVAILABLE(macos(26.0)) {
    MTLSharedEventListener *listener = [[MTLSharedEventListener alloc] init];
    [event notifyListener:listener atValue:1 block:^(id<MTLSharedEvent> signaledEvent, uint64_t value) {
        (void)signaledEvent;
        (void)value;
        (void)queue;
        (void)commandBuffer;
        (void)allocator;
        (void)residency;
        (void)event;
        (void)buffer;
        (void)encoder;
        (void)listener;
        if (completionHandler) {
            completionHandler();
        }
    }];
}

static NSDictionary<NSString *, id> *AegisRunMetal4(
    id<MTLDevice> _Nullable device,
    void (^ _Nullable completionHandler)(void)) API_AVAILABLE(macos(26.0)) {
    if (!device) {
        return AegisFinishReport(AegisReport(@"unavailable", @"available", @"available", @"unavailable",
                                             @"not_checked", @"not_checked", @"not_checked", @"not_checked",
                                             @"not_checked", -1, nil), completionHandler);
    }
    if (![device supportsFamily:MTLGPUFamilyMetal4]) {
        return AegisFinishReport(AegisReport(@"unsupported", @"available", @"available", @"available",
                                             @"unsupported", @"not_checked", @"not_checked", @"not_checked",
                                             @"not_checked", -1, nil), completionHandler);
    }

    id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
    if (!queue) {
        return AegisFinishReport(AegisReport(@"unavailable", @"available", @"available", @"available",
                                             @"supported", @"unavailable", @"not_checked", @"not_checked",
                                             @"not_checked", -1, @"metal4_queue_unavailable"), completionHandler);
    }

    id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
    if (!allocator) {
        return AegisFinishReport(AegisReport(@"failed", @"available", @"available", @"available",
                                             @"supported", @"available", @"not_checked", @"not_checked",
                                             @"not_checked", -1, @"command_allocator_unavailable"), completionHandler);
    }
    id<MTL4CommandBuffer> commandBuffer = [device newCommandBuffer];
    if (!commandBuffer) {
        return AegisFinishReport(AegisReport(@"failed", @"available", @"available", @"available",
                                             @"supported", @"available", @"not_checked", @"not_checked",
                                             @"not_checked", -1, @"command_buffer_unavailable"), completionHandler);
    }
    id<MTLSharedEvent> event = [device newSharedEvent];
    if (!event) {
        return AegisFinishReport(AegisReport(@"failed", @"available", @"available", @"available",
                                             @"supported", @"available", @"not_checked", @"failed",
                                             @"not_checked", -1, @"shared_event_unavailable"), completionHandler);
    }
    const NSUInteger byteCount = 4096;
    id<MTLBuffer> buffer = [device newBufferWithLength:byteCount options:MTLResourceStorageModeShared];
    if (!buffer) {
        return AegisFinishReport(AegisReport(@"failed", @"available", @"available", @"available",
                                             @"supported", @"available", @"not_checked", @"not_checked",
                                             @"not_checked", -1, @"buffer_unavailable"), completionHandler);
    }

    MTLResidencySetDescriptor *residencyDescriptor = [[MTLResidencySetDescriptor alloc] init];
    residencyDescriptor.initialCapacity = 1;
    NSError *residencyError = nil;
    id<MTLResidencySet> residency = [device newResidencySetWithDescriptor:residencyDescriptor
                                                                     error:&residencyError];
    if (!residency) {
        return AegisFinishReport(AegisReport(@"failed", @"available", @"available", @"available",
                                             @"supported", @"available", @"failed", @"not_checked",
                                             @"not_checked", -1, @"residency_set_creation_failed"), completionHandler);
    }

    memset(buffer.contents, 0, byteCount);
    [residency addAllocation:buffer];
    [residency commit];

    [commandBuffer beginCommandBufferWithAllocator:allocator];
    [commandBuffer useResidencySet:residency];
    id<MTL4ComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
    if (!encoder) {
        [commandBuffer endCommandBuffer];
        return AegisFinishReport(AegisReport(@"failed", @"available", @"available", @"available",
                                             @"supported", @"available", @"available", @"not_checked",
                                             @"not_checked", -1, @"compute_encoder_unavailable"), completionHandler);
    }

    [encoder fillBuffer:buffer range:NSMakeRange(0, byteCount) value:0xA5];
    [encoder endEncoding];
    [commandBuffer endCommandBuffer];

    id<MTL4CommandBuffer> commandBuffers[] = {commandBuffer};
    [queue commit:commandBuffers count:1];
    [queue signalEvent:event value:1];
    if (![event waitUntilSignaledValue:1 timeoutMS:3000]) {
        AegisRetainResourcesUntilCompletion(queue, commandBuffer, allocator, residency, event, buffer, encoder,
                                            completionHandler);
        return AegisReport(@"failed", @"available", @"available", @"available",
                           @"supported", @"available", @"available", @"timed_out",
                           @"not_checked", -1, @"completion_timeout");
    }

    const uint8_t *bytes = buffer.contents;
    NSInteger matchedByteCount = 0;
    for (NSUInteger index = 0; index < byteCount; ++index) {
        if (bytes[index] == 0xA5) {
            ++matchedByteCount;
        }
    }
    if (matchedByteCount != byteCount) {
        return AegisFinishReport(AegisReport(@"failed", @"available", @"available", @"available",
                                             @"supported", @"available", @"available", @"passed",
                                             @"failed", matchedByteCount, @"gpu_readback_mismatch"), completionHandler);
    }

    return AegisFinishReport(AegisReport(@"passed", @"available", @"available", @"available",
                                         @"supported", @"available", @"passed", @"passed",
                                         @"passed", matchedByteCount, nil), completionHandler);
}
#endif

NSDictionary<NSString *, id> *AegisMetal4DiagnosticRun(
    id<MTLDevice> _Nullable device,
    void (^ _Nullable completionHandler)(void)) {
#if AEGIS_METAL4_SDK_AVAILABLE
    NSString *deviceStatus = device ? @"available" : @"unavailable";
    if (@available(macOS 26.0, *)) {
        return AegisRunMetal4(device, completionHandler);
    }
    return AegisFinishReport(AegisReport(@"unavailable", @"available", @"unavailable", deviceStatus,
                                         @"not_checked", @"not_checked", @"not_checked", @"not_checked",
                                         @"not_checked", -1, nil), completionHandler);
#else
    return AegisFinishReport(AegisReport(@"unavailable", @"unavailable", @"not_checked",
                                         device ? @"available" : @"unavailable", @"not_checked",
                                         @"not_checked", @"not_checked", @"not_checked", @"not_checked",
                                         -1, nil), completionHandler);
#endif
}
