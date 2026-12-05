#import <Foundation/Foundation.h>
#import "PDLoader.h"

/// Exported no-op: importing PDLoader from Swift keeps this object file in the dylib.
void PDLoaderForceLink(void) {}

/// LiveContainer's tweak loader loads this dylib into the selected guest process.
/// Defer startup to the main queue; PDHost waits until the guest application is active.
extern void PDHostStartImpl(void);

__attribute__((constructor))
static void PDInjectInitialize(void) {
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{
            PDHostStartImpl();
        });
    }
}
