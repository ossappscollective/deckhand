// Deckhand's view inspector for iOS simulators.
//
// Deckhand puts this library in DYLD_INSERT_LIBRARIES of a simulator, so every app that starts there loads it. In an app it
// connects to Deckhand over a unix socket (the path is in DECKHAND_INSPECTOR_SOCKET), and answers four requests: the tree of
// views, the properties of one view, a change to one, and putting changes back. It never listens: only the app that started it
// can reach it. In anything that is not a UIKit app (daemons, launchctl) it does nothing.
//
// UIKit is not linked: the library is loaded into every process of the simulator, and linking would load UIKit into the
// daemons. Classes are looked up by name, and views are used through the declarations of the headers.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <unistd.h>

static int const kProtocolVersion = 1;
static int const kMaxDepth = 80;

static int gSocket = -1;
static dispatch_queue_t gWriteQueue;
/// The views of the last tree sent, by the address that names them in the messages. Weak: a view that is gone is not there.
static NSMapTable<NSString *, UIView *> *gViews;
/// What a changed property was before the first change, by "ref|key", as the JSON value it is set back from.
static NSMutableDictionary<NSString *, id> *gOriginals;

#pragma mark - Helpers

static Class cls(NSString *name) { return NSClassFromString(name); }
static BOOL isKind(id object, NSString *name) { Class c = cls(name); return c && [object isKindOfClass:c]; }
static NSString *refOf(id object) { return [NSString stringWithFormat:@"%p", object]; }

static id orNull(id value) { return value ?: [NSNull null]; }

static NSString *hexOfColor(UIColor *color, UIView *view) {
    if (!color) return nil;
    UIColor *resolved = color;
    if ([color respondsToSelector:@selector(resolvedColorWithTraitCollection:)] && view) {
        resolved = [color resolvedColorWithTraitCollection:view.traitCollection];
    }
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![resolved getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat white = 0;
        if ([resolved getWhite:&white alpha:&a]) { r = g = b = white; } else { return nil; }
    }
    return [NSString stringWithFormat:@"#%02X%02X%02X%02X", (int)lround(r * 255), (int)lround(g * 255), (int)lround(b * 255), (int)lround(a * 255)];
}

static UIColor *colorOfHex(id value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *hex = [(NSString *)value stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if (hex.length != 6 && hex.length != 8) return nil;
    unsigned int number = 0;
    if (![[NSScanner scannerWithString:hex] scanHexInt:&number]) return nil;
    CGFloat r, g, b, a = 1;
    if (hex.length == 8) { r = (number >> 24) & 0xFF; g = (number >> 16) & 0xFF; b = (number >> 8) & 0xFF; a = (number & 0xFF) / 255.0; }
    else { r = (number >> 16) & 0xFF; g = (number >> 8) & 0xFF; b = number & 0xFF; }
    return [cls(@"UIColor") colorWithRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:a];
}

static NSArray *rectArray(CGRect rect) {
    return @[@(rect.origin.x), @(rect.origin.y), @(rect.size.width), @(rect.size.height)];
}

/// The text a view shows, where it has some.
static NSString *textOf(UIView *view) {
    if (isKind(view, @"UILabel") || isKind(view, @"UITextField") || isKind(view, @"UITextView")) {
        return [view valueForKey:@"text"];
    }
    if (isKind(view, @"UIButton")) return [(UIButton *)view titleForState:UIControlStateNormal];
    return nil;
}

#pragma mark - Tree

/// Whether the view puts something on the screen itself, as a background, an image, text or a layer of its own, and is not
/// only a container: what picking a view on the picture should land on.
static BOOL drawsContent(UIView *view) {
    UIColor *background = view.backgroundColor;
    if (background) {
        CGFloat alpha = 1;
        if (![background getRed:NULL green:NULL blue:NULL alpha:&alpha] && ![background getWhite:NULL alpha:&alpha]) return YES;
        if (alpha > 0.01) return YES;
    }
    if (view.layer.borderWidth > 0) return YES;
    // a layer of its own kind (shape, gradient, backdrop, Metal) draws by itself
    if (![view.layer isMemberOfClass:cls(@"CALayer")]) return YES;
    if (view.layer.contents != nil) return YES;
    if (isKind(view, @"UILabel")) return ((UILabel *)view).text.length > 0 || ((UILabel *)view).attributedText.length > 0;
    if (isKind(view, @"UIImageView")) return ((UIImageView *)view).image != nil;
    return isKind(view, @"UIControl") || isKind(view, @"UITextView") || isKind(view, @"UIVisualEffectView");
}

static NSDictionary *describeView(UIView *view, int depth, BOOL parentShown, id<UICoordinateSpace> space) {
    NSString *ref = refOf(view);
    [gViews setObject:view forKey:ref];
    CGRect frame = space ? [view convertRect:view.bounds toCoordinateSpace:space] : view.frame;
    BOOL shown = parentShown && !view.hidden && view.alpha > 0.01;
    NSMutableArray *traits = [NSMutableArray array];
    if (!view.userInteractionEnabled) [traits addObject:@"interaction off"];
    if (view.clipsToBounds) [traits addObject:@"clips"];
    if (isKind(view, @"UIControl") && !((UIControl *)view).enabled) [traits addObject:@"disabled"];
    if (view.isFirstResponder) [traits addObject:@"focused"];
    // something a finger does something to: a control, or a view with a tap recognizer
    BOOL tappable = isKind(view, @"UIControl");
    if (!tappable) for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
        if (recognizer.enabled && [recognizer isKindOfClass:cls(@"UITapGestureRecognizer")]) { tappable = YES; break; }
    }
    if (tappable && view.userInteractionEnabled) [traits addObject:@"clickable"];
    NSMutableArray *children = [NSMutableArray array];
    if (depth < kMaxDepth) {
        for (UIView *sub in view.subviews) [children addObject:describeView(sub, depth + 1, shown, space)];
    }
    NSMutableDictionary *node = [@{
        @"ref": ref,
        @"class": NSStringFromClass(view.class),
        @"frame": rectArray(frame),
        @"hidden": @(view.hidden),
        @"alpha": @(view.alpha),
        @"draws": @(drawsContent(view)),
        @"traits": traits,
        @"children": children,
    } mutableCopy];
    if (view.accessibilityIdentifier.length) node[@"id"] = view.accessibilityIdentifier;
    NSString *label = view.accessibilityLabel.length ? view.accessibilityLabel : textOf(view);
    if (label.length) node[@"label"] = label;
    return node;
}

static NSDictionary *describeTree(void) {
    [gViews removeAllObjects];
    UIApplication *app = [(id)cls(@"UIApplication") sharedApplication];
    NSMutableArray *windows = [NSMutableArray array];
    CGSize screenSize = CGSizeZero;
    CGFloat scale = 1;
    NSArray<UIWindow *> *all = [[[app valueForKey:@"connectedScenes"] allObjects] valueForKeyPath:@"@unionOfArrays.windows"];
    // lowest first, the order they are drawn in
    all = [all sortedArrayUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        return a.windowLevel < b.windowLevel ? NSOrderedAscending : (a.windowLevel > b.windowLevel ? NSOrderedDescending : NSOrderedSame);
    }];
    for (UIWindow *window in all) {
        id<UICoordinateSpace> space = window.screen.coordinateSpace;
        if (screenSize.width == 0) { screenSize = window.screen.bounds.size; scale = window.screen.scale; }
        [windows addObject:describeView(window, 0, YES, space)];
    }
    return @{ @"screen": @{ @"w": @(screenSize.width), @"h": @(screenSize.height), @"scale": @(scale) }, @"windows": windows };
}

#pragma mark - Properties

typedef NS_ENUM(NSInteger, PropertyKind) { KindBool, KindNumber, KindColor, KindString, KindRect, KindInfo };

static NSMutableDictionary *property(NSString *key, NSString *title, NSString *group, NSString *type, id value, BOOL readonly) {
    return [@{ @"key": key, @"title": title, @"group": group, @"type": type, @"value": orNull(value), @"readonly": @(readonly) } mutableCopy];
}

static NSDictionary *numberProperty(NSString *key, NSString *title, NSString *group, double value, double min, double max, double step) {
    NSMutableDictionary *p = property(key, title, group, @"number", @(value), NO);
    p[@"min"] = @(min); p[@"max"] = @(max); p[@"step"] = @(step);
    return p;
}

static NSArray<NSString *> *superclasses(Class c) {
    NSMutableArray *names = [NSMutableArray array];
    for (Class s = c; s; s = class_getSuperclass(s)) [names addObject:NSStringFromClass(s)];
    return names;
}

static NSArray *propertiesOf(UIView *view) {
    NSMutableArray *list = [NSMutableArray array];
    [list addObject:property(@"class", @"Class", @"Identity", @"info", NSStringFromClass(view.class), YES)];
    NSArray *chain = superclasses(class_getSuperclass(view.class));
    [list addObject:property(@"superclasses", @"Inherits from", @"Identity", @"info",
                             [[chain subarrayWithRange:NSMakeRange(0, MIN(6, chain.count))] componentsJoinedByString:@" › "], YES)];
    [list addObject:property(@"address", @"Address", @"Identity", @"info", refOf(view), YES)];
    if (view.accessibilityIdentifier.length) [list addObject:property(@"id", @"Identifier", @"Identity", @"info", view.accessibilityIdentifier, YES)];
    [list addObject:property(@"hidden", @"Hidden", @"Visibility", @"bool", @(view.hidden), NO)];
    [list addObject:numberProperty(@"alpha", @"Alpha", @"Visibility", view.alpha, 0, 1, 0.05)];
    [list addObject:property(@"userInteractionEnabled", @"User interaction", @"Visibility", @"bool", @(view.userInteractionEnabled), NO)];
    [list addObject:property(@"clipsToBounds", @"Clips to bounds", @"Visibility", @"bool", @(view.clipsToBounds), NO)];
    [list addObject:property(@"frame", @"Frame (in the parent)", @"Layout", @"rect", rectArray(view.frame), NO)];
    [list addObject:property(@"backgroundColor", @"Background", @"Appearance", @"color", hexOfColor(view.backgroundColor, view), NO)];
    [list addObject:property(@"tintColor", @"Tint", @"Appearance", @"color", hexOfColor(view.tintColor, view), NO)];
    [list addObject:numberProperty(@"cornerRadius", @"Corner radius", @"Appearance", view.layer.cornerRadius, 0, 200, 1)];
    [list addObject:numberProperty(@"borderWidth", @"Border width", @"Appearance", view.layer.borderWidth, 0, 20, 0.5)];
    [list addObject:property(@"borderColor", @"Border color", @"Appearance", @"color",
                             view.layer.borderColor ? hexOfColor([cls(@"UIColor") colorWithCGColor:view.layer.borderColor], view) : nil, NO)];
    if (isKind(view, @"UIControl")) {
        [list addObject:property(@"enabled", @"Enabled", @"Control", @"bool", @(((UIControl *)view).enabled), NO)];
    }
    if (isKind(view, @"UILabel")) {
        UILabel *label = (UILabel *)view;
        [list addObject:property(@"text", @"Text", @"Text", @"string", label.text, NO)];
        [list addObject:property(@"textColor", @"Text color", @"Text", @"color", hexOfColor(label.textColor, view), NO)];
        [list addObject:numberProperty(@"fontSize", @"Font size", @"Text", label.font.pointSize, 4, 120, 1)];
        [list addObject:numberProperty(@"numberOfLines", @"Lines", @"Text", label.numberOfLines, 0, 20, 1)];
    } else if (isKind(view, @"UITextField")) {
        UITextField *field = (UITextField *)view;
        [list addObject:property(@"text", @"Text", @"Text", @"string", field.text, NO)];
        [list addObject:property(@"textColor", @"Text color", @"Text", @"color", hexOfColor(field.textColor, view), NO)];
        [list addObject:numberProperty(@"fontSize", @"Font size", @"Text", field.font.pointSize, 4, 120, 1)];
    } else if (isKind(view, @"UITextView")) {
        UITextView *text = (UITextView *)view;
        [list addObject:property(@"text", @"Text", @"Text", @"string", text.text, NO)];
        [list addObject:property(@"textColor", @"Text color", @"Text", @"color", hexOfColor(text.textColor, view), NO)];
        [list addObject:numberProperty(@"fontSize", @"Font size", @"Text", text.font.pointSize, 4, 120, 1)];
    } else if (isKind(view, @"UIButton")) {
        [list addObject:property(@"text", @"Title", @"Text", @"string", [(UIButton *)view titleForState:UIControlStateNormal], NO)];
    } else if (isKind(view, @"UIImageView")) {
        [list addObject:property(@"image", @"Image", @"Image", @"info", ((UIImageView *)view).image ? [NSString stringWithFormat:@"%.0f × %.0f pt", ((UIImageView *)view).image.size.width, ((UIImageView *)view).image.size.height] : @"none", YES)];
    }
    NSString *prefix = [refOf(view) stringByAppendingString:@"|"];
    for (NSMutableDictionary *p in list) {
        if (gOriginals[[prefix stringByAppendingString:p[@"key"]]]) p[@"edited"] = @YES;
    }
    return list;
}

/// The current value of a key as the JSON it is set from, for remembering the original.
static id currentValue(UIView *view, NSString *key) {
    for (NSDictionary *p in propertiesOf(view)) if ([p[@"key"] isEqualToString:key] && ![p[@"readonly"] boolValue]) return p[@"value"];
    return nil;
}

static NSString *applyValue(UIView *view, NSString *key, id value) {
    BOOL null = (value == nil || value == [NSNull null]);
    if ([key isEqualToString:@"hidden"]) view.hidden = [value boolValue];
    else if ([key isEqualToString:@"alpha"]) view.alpha = MAX(0, MIN(1, [value doubleValue]));
    else if ([key isEqualToString:@"userInteractionEnabled"]) view.userInteractionEnabled = [value boolValue];
    else if ([key isEqualToString:@"clipsToBounds"]) view.clipsToBounds = [value boolValue];
    else if ([key isEqualToString:@"frame"]) {
        if (![value isKindOfClass:NSArray.class] || [value count] != 4) return @"A frame is four numbers: x, y, width, height";
        view.frame = CGRectMake([value[0] doubleValue], [value[1] doubleValue], [value[2] doubleValue], [value[3] doubleValue]);
    }
    else if ([key isEqualToString:@"backgroundColor"]) {
        UIColor *color = null ? nil : colorOfHex(value);
        if (!null && !color) return @"A color is #RRGGBB or #RRGGBBAA";
        view.backgroundColor = color;
    }
    else if ([key isEqualToString:@"tintColor"]) {
        UIColor *color = null ? nil : colorOfHex(value);
        if (!null && !color) return @"A color is #RRGGBB or #RRGGBBAA";
        view.tintColor = color;
    }
    else if ([key isEqualToString:@"cornerRadius"]) { view.layer.cornerRadius = [value doubleValue]; }
    else if ([key isEqualToString:@"borderWidth"]) { view.layer.borderWidth = [value doubleValue]; }
    else if ([key isEqualToString:@"borderColor"]) {
        UIColor *color = null ? nil : colorOfHex(value);
        if (!null && !color) return @"A color is #RRGGBB or #RRGGBBAA";
        view.layer.borderColor = color.CGColor;
    }
    else if ([key isEqualToString:@"enabled"] && isKind(view, @"UIControl")) { ((UIControl *)view).enabled = [value boolValue]; }
    else if ([key isEqualToString:@"text"]) {
        NSString *text = null ? nil : [value description];
        if (isKind(view, @"UIButton")) [(UIButton *)view setTitle:text forState:UIControlStateNormal];
        else if (isKind(view, @"UILabel") || isKind(view, @"UITextField") || isKind(view, @"UITextView")) [view setValue:text forKey:@"text"];
        else return @"This view has no text";
    }
    else if ([key isEqualToString:@"textColor"] && (isKind(view, @"UILabel") || isKind(view, @"UITextField") || isKind(view, @"UITextView"))) {
        UIColor *color = null ? nil : colorOfHex(value);
        if (!null && !color) return @"A color is #RRGGBB or #RRGGBBAA";
        [view setValue:color forKey:@"textColor"];
    }
    else if ([key isEqualToString:@"fontSize"] && (isKind(view, @"UILabel") || isKind(view, @"UITextField") || isKind(view, @"UITextView"))) {
        UIFont *font = [view valueForKey:@"font"];
        [view setValue:[font fontWithSize:MAX(1, [value doubleValue])] forKey:@"font"];
    }
    else if ([key isEqualToString:@"numberOfLines"] && isKind(view, @"UILabel")) { ((UILabel *)view).numberOfLines = [value integerValue]; }
    else return [NSString stringWithFormat:@"This view has no property “%@” to change", key];
    [view setNeedsLayout];
    [view setNeedsDisplay];
    return nil;
}

static NSString *setProperty(UIView *view, NSString *key, id value) {
    NSString *original = [NSString stringWithFormat:@"%@|%@", refOf(view), key];
    if (!gOriginals[original]) {
        id before = currentValue(view, key);
        if (before) gOriginals[original] = before;
    }
    return applyValue(view, key, value);
}

static void resetAll(NSString *ref, NSMutableArray *failures) {
    for (NSString *entry in [gOriginals.allKeys copy]) {
        NSArray *parts = [entry componentsSeparatedByString:@"|"];
        if (ref && ![parts[0] isEqualToString:ref]) continue;
        UIView *view = [gViews objectForKey:parts[0]];
        if (view) {
            NSString *error = applyValue(view, parts[1], gOriginals[entry]);
            if (error) [failures addObject:error];
        }
        [gOriginals removeObjectForKey:entry];
    }
}

#pragma mark - Connection

static void emit(NSDictionary *message) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:message options:0 error:nil];
    if (!data) return;
    dispatch_async(gWriteQueue, ^{
        if (gSocket < 0) return;
        NSMutableData *line = [data mutableCopy];
        [line appendBytes:"\n" length:1];
        const char *bytes = line.bytes;
        size_t sent = 0;
        while (sent < line.length) {
            ssize_t n = write(gSocket, bytes + sent, line.length - sent);
            if (n <= 0) return;
            sent += (size_t)n;
        }
    });
}

static BOOL isActive(void) {
    id app = [(id)cls(@"UIApplication") sharedApplication];
    return app && [[app valueForKey:@"applicationState"] integerValue] == 0;
}

static void reply(NSNumber *identifier, NSDictionary *payload, NSString *error) {
    NSMutableDictionary *message = [@{ @"t": @"res", @"id": identifier, @"ok": [NSNumber numberWithBool:(error == nil)] } mutableCopy];
    if (error) message[@"error"] = error; else [message addEntriesFromDictionary:payload ?: @{}];
    emit(message);
}

static void handle(NSDictionary *request) {
    NSNumber *identifier = request[@"id"];
    NSString *op = request[@"op"];
    if (![identifier isKindOfClass:NSNumber.class] || ![op isKindOfClass:NSString.class]) return;
    // views are the main thread's
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if ([op isEqualToString:@"tree"]) { reply(identifier, describeTree(), nil); return; }
            if ([op isEqualToString:@"reset"]) {
                NSMutableArray *failures = [NSMutableArray array];
                resetAll(request[@"ref"], failures);
                reply(identifier, @{}, failures.firstObject);
                return;
            }
            UIView *view = [gViews objectForKey:request[@"ref"]];
            if (!view) { reply(identifier, nil, @"That view is gone: read the tree again"); return; }
            if ([op isEqualToString:@"props"]) { reply(identifier, @{ @"props": propertiesOf(view) }, nil); return; }
            if ([op isEqualToString:@"set"]) {
                NSString *error = setProperty(view, request[@"key"], request[@"value"]);
                reply(identifier, error ? nil : @{ @"props": propertiesOf(view) }, error);
                return;
            }
            reply(identifier, nil, [NSString stringWithFormat:@"Unknown request “%@”", op]);
        } @catch (NSException *exception) {
            reply(identifier, nil, [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason]);
        }
    });
}

static void serve(int descriptor) {
    NSMutableData *pending = [NSMutableData data];
    char buffer[16384];
    for (;;) {
        ssize_t n = read(descriptor, buffer, sizeof buffer);
        if (n <= 0) return;
        [pending appendBytes:buffer length:(NSUInteger)n];
        for (;;) {
            NSRange newline = [pending rangeOfData:[NSData dataWithBytes:"\n" length:1] options:0 range:NSMakeRange(0, pending.length)];
            if (newline.location == NSNotFound) break;
            NSData *line = [pending subdataWithRange:NSMakeRange(0, newline.location)];
            [pending replaceBytesInRange:NSMakeRange(0, newline.location + 1) withBytes:NULL length:0];
            id message = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
            if ([message isKindOfClass:NSDictionary.class] && [message[@"t"] isEqualToString:@"req"]) handle(message);
        }
    }
}

static int connectTo(const char *path) {
    int descriptor = socket(AF_UNIX, SOCK_STREAM, 0);
    if (descriptor < 0) return -1;
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    if (strlen(path) >= sizeof address.sun_path) { close(descriptor); return -1; }
    strcpy(address.sun_path, path);
    int one = 1;
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    if (connect(descriptor, (struct sockaddr *)&address, sizeof address) != 0) { close(descriptor); return -1; }
    return descriptor;
}

static void runConnection(NSString *path) {
    // Deckhand may start after the app, or restart: keep trying, slowly
    for (;;) {
        int descriptor = connectTo(path.fileSystemRepresentation);
        if (descriptor < 0) { sleep(2); continue; }
        gSocket = descriptor;
        NSDictionary *environment = NSProcessInfo.processInfo.environment;
        __block NSDictionary *hello = nil;
        dispatch_sync(dispatch_get_main_queue(), ^{
            hello = @{
                @"t": @"hello", @"version": @(kProtocolVersion), @"pid": @(getpid()),
                @"bundle": NSBundle.mainBundle.bundleIdentifier ?: @"",
                @"name": NSBundle.mainBundle.infoDictionary[@"CFBundleDisplayName"] ?: NSBundle.mainBundle.infoDictionary[@"CFBundleName"] ?: NSProcessInfo.processInfo.processName,
                @"udid": environment[@"SIMULATOR_UDID"] ?: @"",
                @"active": @(isActive()),
            };
        });
        emit(hello);
        serve(descriptor);
        gSocket = -1;
        close(descriptor);
        sleep(1);
    }
}

#pragma mark - Start

static void startInApp(void) {
    NSString *path = NSProcessInfo.processInfo.environment[@"DECKHAND_INSPECTOR_SOCKET"];
    if (!path.length) return;
    gWriteQueue = dispatch_queue_create("deckhand.inspector.write", DISPATCH_QUEUE_SERIAL);
    gViews = [NSMapTable strongToWeakObjectsMapTable];
    gOriginals = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"UIApplicationDidBecomeActiveNotification", @"UIApplicationWillResignActiveNotification"]) {
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            emit(@{ @"t": @"active", @"active": @([note.name isEqualToString:@"UIApplicationDidBecomeActiveNotification"]) });
        }];
    }
    NSThread *thread = [[NSThread alloc] initWithBlock:^{ runConnection(path); }];
    thread.name = @"deckhand.inspector";
    [thread start];
}

/// UIKit is not linked, so this is a UIKit app only where the class exists. The application object may not exist yet: some
/// runtimes (NativeScript) run the main queue before they start UIApplicationMain, so ask again until it does.
static void startWhenReady(int attempt) {
    if (!cls(@"UIApplication")) return;
    if ([(id)cls(@"UIApplication") sharedApplication]) { startInApp(); return; }
    if (attempt > 1200) return;   // a minute: it is not an app
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ startWhenReady(attempt + 1); });
}

__attribute__((constructor)) static void load(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ startWhenReady(0); });
}
