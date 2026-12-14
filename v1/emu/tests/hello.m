/* An Intel Objective-C program for hpv1-x86: Foundation, as HP's filters use it. */
#import <Foundation/Foundation.h>

int main(int argc, char **argv)
{
    @autoreleasepool {
        NSMutableArray *a = [NSMutableArray array];
        for (int i = 0; i < 5; i++) [a addObject:[NSString stringWithFormat:@"item %d", i]];
        NSDictionary *d = @{ @"count": @(a.count), @"first": a[0] };
        printf("%s\n", [[d description] UTF8String]);
        NSData *hosts = [NSData dataWithContentsOfFile:@"/etc/hosts"];
        printf("/etc/hosts: %lu bytes\n", (unsigned long)hosts.length);
        NSLog(@"NSLog works, %@", [NSProcessInfo processInfo].operatingSystemVersionString);
    }
    return 0;
}
