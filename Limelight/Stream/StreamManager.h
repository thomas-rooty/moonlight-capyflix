//
//  StreamManager.h
//  Moonlight
//
//  Created by Diego Waxemberg on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "StreamConfiguration.h"
#import "Connection.h"

@interface StreamManager : NSOperation

- (id) initWithConfig:(StreamConfiguration*)config renderView:(UIView*)view connectionCallbacks:(id<ConnectionCallbacks>)callback;

// Streams through the copy of moonlight-common-c of the given slot (see LiApi.h).
// Slot 0 is the regular copy, used by the initializer above. Slot 1 exists on tvOS only.
- (id) initWithConfig:(StreamConfiguration*)config renderView:(UIView*)view connectionCallbacks:(id<ConnectionCallbacks>)callback slot:(int)slot;

// The library copy this stream runs on, for calls that depend on the state of its connection
- (const LI_API*) api;

- (void) stopStream;

- (NSString*) getStatsOverlayText;

@end
