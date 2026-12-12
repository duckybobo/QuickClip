#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <rootless.h>
#import <spawn.h>

extern char **environ;

#define QC_PREFS ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.example.quickclip.plist")

@interface NSObject (QCApps)
+ (id)defaultWorkspace;
- (NSArray *)allApplications;
- (NSString *)applicationIdentifier;
- (NSString *)localizedName;
- (NSURL *)bundleURL;
@end

@interface PSSpecifier (QuickClip)
- (void)setValues:(NSArray *)values titles:(NSArray *)titles;
- (void)setButtonAction:(SEL)action;
@end

@interface QCPListController : PSListController
@end

@implementation QCPListController

- (PSSpecifier *)row:(NSString *)name key:(NSString *)key cell:(PSCellType)cell {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self set:@selector(setValue:specifier:) get:@selector(value:) detail:nil cell:cell edit:nil];
    [s setProperty:key forKey:@"key"];
    return s;
}

- (NSArray *)specifiers {
    if (_specifiers) return _specifiers;
    NSMutableArray *list = [NSMutableArray new];
    [list addObject:[self row:@"Enabled" key:@"enabled" cell:PSSwitchCell]];
    [list addObject:[PSSpecifier groupSpecifierWithName:@"Clip length (seconds)"]];
    PSSpecifier *len = [self row:@"Length" key:@"length" cell:PSSegmentCell];
    [len setValues:@[@15, @30, @60, @120] titles:@[@"15", @"30", @"60", @"120"]];
    [list addObject:len];
    [list addObject:[PSSpecifier groupSpecifierWithName:@"Button size"]];
    PSSpecifier *size = [self row:@"Size" key:@"size" cell:PSSegmentCell];
    [size setValues:@[@40, @52, @64] titles:@[@"Small", @"Medium", @"Large"]];
    [list addObject:size];
    [list addObject:[PSSpecifier groupSpecifierWithName:@"Button opacity"]];
    PSSpecifier *opacity = [self row:@"Opacity" key:@"opacity" cell:PSSegmentCell];
    [opacity setValues:@[@0.25, @0.5, @0.75, @1.0] titles:@[@"25%", @"50%", @"75%", @"100%"]];
    [list addObject:opacity];
    [list addObject:[PSSpecifier groupSpecifierWithName:@"Extras"]];
    [list addObject:[self row:@"Microphone" key:@"mic" cell:PSSwitchCell]];
    [list addObject:[self row:@"Vibrate on clip" key:@"haptic" cell:PSSwitchCell]];
    [list addObject:[PSSpecifier emptyGroupSpecifier]];
    PSSpecifier *apply = [PSSpecifier preferenceSpecifierNamed:@"Apply (Respring)" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
    [apply setButtonAction:@selector(confirmRespring)];
    [list addObject:apply];
    [list addObject:[PSSpecifier groupSpecifierWithName:@"Apps"]];

    id workspace = [NSClassFromString(@"LSApplicationWorkspace") defaultWorkspace];
    NSArray *apps = [[workspace allApplications] sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        return [([a localizedName] ?: @"") localizedCaseInsensitiveCompare:([b localizedName] ?: @"")];
    }];
    for (id app in apps) {
        if (![[app bundleURL].path containsString:@"/containers/Bundle/Application/"]) continue;
        PSSpecifier *s = [self row:[app localizedName] ?: [app applicationIdentifier] key:[app applicationIdentifier] cell:PSSwitchCell];
        [s setProperty:@YES forKey:@"isApp"];
        [list addObject:s];
    }
    _specifiers = list;
    return _specifiers;
}

- (void)alert:(NSString *)title message:(NSString *)message action:(NSString *)action handler:(void (^)(void))handler {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    if (action) [a addAction:[UIAlertAction actionWithTitle:action style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) { handler(); }]];
    [a addAction:[UIAlertAction actionWithTitle:action ? @"Cancel" : @"OK" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)confirmRespring {
    [self alert:@"Respring now?" message:@"This closes your open apps." action:@"Respring" handler:^{
        pid_t pid;
        const char *args[] = {"sbreload", NULL};
        posix_spawn(&pid, ROOT_PATH("/usr/bin/sbreload"), NULL, NULL, (char *const *)args, environ);
    }];
}

- (id)value:(PSSpecifier *)s {
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:QC_PREFS];
    NSString *key = [s propertyForKey:@"key"];
    if ([s propertyForKey:@"isApp"]) return p[@"apps"][key] ?: @NO;
    NSDictionary *defaults = @{@"length": @30, @"size": @52, @"opacity": @0.75, @"mic": @NO};
    return p[key] ?: defaults[key] ?: @YES;
}

- (void)setValue:(id)value specifier:(PSSpecifier *)s {
    NSMutableDictionary *p = [NSMutableDictionary dictionaryWithContentsOfFile:QC_PREFS] ?: [NSMutableDictionary new];
    NSString *key = [s propertyForKey:@"key"];
    if ([s propertyForKey:@"isApp"]) {
        NSMutableDictionary *apps = [p[@"apps"] mutableCopy] ?: [NSMutableDictionary new];
        apps[key] = value;
        p[@"apps"] = apps;
    } else {
        p[key] = value;
    }
    [NSFileManager.defaultManager createDirectoryAtPath:[QC_PREFS stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    if (![p writeToFile:QC_PREFS atomically:YES]) {
        [self alert:@"Couldn't save setting" message:QC_PREFS action:nil handler:nil];
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.example.quickclip.prefs"), NULL, NULL, YES);
}
@end
