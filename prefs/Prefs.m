#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <rootless.h>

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

- (id)value:(PSSpecifier *)s {
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:QC_PREFS];
    NSString *key = [s propertyForKey:@"key"];
    if ([s propertyForKey:@"isApp"]) return p[@"apps"][key] ?: @NO;
    return p[key] ?: ([key isEqualToString:@"length"] ? @30 : @YES);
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
    [p writeToFile:QC_PREFS atomically:YES];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.example.quickclip.prefs"), NULL, NULL, YES);
}
@end
