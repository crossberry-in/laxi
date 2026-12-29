#import <UIKit/UIKit.h>

/// One Laxi window per controller. Link the app's generated LaxiApp.h and
/// archive, this adapter, and mac/metal_mac.m. Main thread only.
@interface LaxiViewController : UIViewController
- (instancetype)initWithSnapshotURL:(NSURL *)url;
@end
