// Acceptance host only: exercise the same C suite inside an application
// sandbox.
#import <UIKit/UIKit.h>
#include <stdio.h>
extern int dm_checks_main(void);
@interface DmChecksDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation DmChecksDelegate

- (BOOL)application:(UIApplication*)application
    didFinishLaunchingWithOptions:(NSDictionary*)options {
  (void)application;
  (void)options;
  return YES;
}

- (UISceneConfiguration*)application:(UIApplication*)application
    configurationForConnectingSceneSession:(UISceneSession*)session
                                   options:(UISceneConnectionOptions*)options {
  (void)application;
  (void)session;
  (void)options;
  UISceneConfiguration* configuration = [[UISceneConfiguration alloc]
      initWithName:@"Default"
       sessionRole:UIWindowSceneSessionRoleApplication];
  configuration.delegateClass = NSClassFromString(@"DmChecksSceneDelegate");
  return configuration;
}

@end
@interface DmChecksSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow* window;
@end
@implementation DmChecksSceneDelegate

- (void)scene:(UIScene*)scene
    willConnectToSession:(UISceneSession*)session
                 options:(UISceneConnectionOptions*)options {
  (void)session;
  (void)options;
  self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene*)scene];
  UIViewController* controller = [UIViewController new];
  controller.view.backgroundColor = UIColor.systemBackgroundColor;
  self.window.rootViewController = controller;
  [self.window makeKeyAndVisible];
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    @autoreleasepool {
      NSString* folder = NSSearchPathForDirectoriesInDomains(
                             NSDocumentDirectory, NSUserDomainMask, YES)
                             .firstObject;
      freopen([[folder stringByAppendingPathComponent:@"checks.log"]
                  fileSystemRepresentation],
              "w", stdout);
      setvbuf(stdout, NULL, _IONBF, 0);
      int result = dm_checks_main();
      NSString* message =
          [NSString stringWithFormat:@"DM_APP_CHECKS=%d\n", result];
      [message writeToFile:[folder stringByAppendingPathComponent:@"result.txt"]
                atomically:YES
                  encoding:NSUTF8StringEncoding
                     error:nil];
    }
  });
}

@end

int main(int argc, char** argv) {
  @autoreleasepool {
    return UIApplicationMain(argc, argv, nil,
                             NSStringFromClass(DmChecksDelegate.class));
  }
}
