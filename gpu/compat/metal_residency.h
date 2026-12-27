// The parts of Metal's residency sets (iOS 18) that MetalCL uses, for iPhoneOS SDKs that do not have them.
// Force-included by build_gpu.sh; an SDK that has MTLResidencySet.h uses Apple's own declarations.
#pragma once
#include <mach/mach.h>
#ifdef __OBJC__
#import <Metal/Metal.h>
#if !__has_include(<Metal/MTLResidencySet.h>)
#define MTLAllocation MTLResource // every resource is one, and has the allocatedSize that is asked of it
@protocol MTLResidencySet <NSObject>
- (void)addAllocation:(id<MTLAllocation>)allocation;
- (void)commit;
@end
@interface NSObject (FMResidencySets)
- (id<MTLResidencySet>)newResidencySetWithDescriptor:(id)desc error:(NSError **)error;
- (void)useResidencySet:(id<MTLResidencySet>)residencySet;
@end
#define MTLResidencySetDescriptor NSClassFromString(@"MTLResidencySetDescriptor") // not in the SDK's Metal to link to
#endif
#endif
