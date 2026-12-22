#import <Foundation/Foundation.h>
int ShimTargetFPS(void) { NSInteger v=[NSUserDefaults.standardUserDefaults integerForKey:@"SKTargetFPS"]; return v==120?120:v==30?30:60; }
