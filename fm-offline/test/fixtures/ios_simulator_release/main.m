#import <Flutter/Flutter.h>
#import <UIKit/UIKit.h>

@interface ProbeDelegate : NSObject <UIApplicationDelegate>
@property(nonatomic, strong) FlutterEngine* engine;
@end

@interface ProbeSceneDelegate : NSObject <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow* window;
@end

@implementation ProbeDelegate
- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)options {
  self.engine = [[FlutterEngine alloc] initWithName:@"fm-release-simulator"];
  BOOL started = [self.engine run];
  fprintf(stderr, "FM_SIM_RELEASE_NATIVE_RUN=%d\n", started);
  [self.engine.binaryMessenger setMessageHandlerOnChannel:@"fm/release-probe"
      binaryMessageHandler:^(NSData* message, FlutterBinaryReply reply) {
        fprintf(stderr, "FM_SIM_RELEASE_NATIVE_CHANNEL\n");
        reply(message);
      }];
  return started;
}
- (UISceneConfiguration*)application:(UIApplication*)application
    configurationForConnectingSceneSession:(UISceneSession*)session options:(UISceneConnectionOptions*)options {
  UISceneConfiguration* config = [[UISceneConfiguration alloc] initWithName:@"Probe" sessionRole:session.role];
  config.delegateClass = ProbeSceneDelegate.class;
  return config;
}
@end

@implementation ProbeSceneDelegate
- (void)scene:(UIScene*)scene willConnectToSession:(UISceneSession*)session options:(UISceneConnectionOptions*)options {
  ProbeDelegate* delegate = (ProbeDelegate*)UIApplication.sharedApplication.delegate;
  self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene*)scene];
  self.window.rootViewController = [[FlutterViewController alloc] initWithEngine:delegate.engine nibName:nil bundle:nil];
  [self.window makeKeyAndVisible];
}
@end

int main(int argc, char** argv) {
  @autoreleasepool {
    return UIApplicationMain(argc, argv, nil, NSStringFromClass(ProbeDelegate.class));
  }
}
