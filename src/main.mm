#import <Cocoa/Cocoa.h>

@interface MVistaAppDelegate : NSObject <NSApplicationDelegate>
@end

int main(int argc, const char* argv[])
{
    @autoreleasepool {
        NSApplication* application = [NSApplication sharedApplication];
        MVistaAppDelegate* delegate = [[MVistaAppDelegate alloc] init];
        application.delegate = delegate;
        return NSApplicationMain(argc, argv);
    }
}
