#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs the bounded, opt-in Metal 4 diagnostic and returns its machine-readable fields.
FOUNDATION_EXPORT NSDictionary<NSString *, id> *AegisMetal4DiagnosticRun(id<MTLDevice> _Nullable device);

NS_ASSUME_NONNULL_END
