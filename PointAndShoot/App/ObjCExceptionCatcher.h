#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block` and returns the Objective-C exception it raised, if any. AVFoundation raises
/// NSInvalidArgumentException (uncatchable in Swift: an instant crash) on photo settings it
/// doesn't accept; experimental capture paths go through this so a bad combination falls
/// back instead of crashing.
NSException * _Nullable PSCatchException(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
