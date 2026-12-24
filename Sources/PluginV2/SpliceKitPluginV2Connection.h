#import <Foundation/Foundation.h>

@class SpliceKitConnectionV2;

SpliceKitConnectionV2 *SpliceKitV2CurrentRequestConnection(void);
NSDictionary *SpliceKitV2WithRequestConnection(SpliceKitConnectionV2 *connection,
    NSDictionary *(^execute)(void));
BOOL SpliceKitV2SetDisconnectHook(SpliceKitConnectionV2 *connection,
    void (^hook)(SpliceKitConnectionV2 *));
