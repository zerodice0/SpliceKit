//
//  SpliceKitAppCommands.m
//  Lists and runs every command in Final Cut Pro's Command Editor.
//

#import "SpliceKitServerInternal.h"

static id SpliceKit_commandsController(void) {
    Class cls = objc_getClass("LKCommandsController");
    return [cls respondsToSelector:@selector(sharedController)]
        ? ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedController)) : nil;
}

static id SpliceKit_commandObject(id command, SEL selector) {
    return [command respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(command, selector) : nil;
}

static NSString *SpliceKit_commandSelector(id command, SEL getter) {
    SEL selector = ((SEL (*)(id, SEL))objc_msgSend)(command, getter);
    return selector ? NSStringFromSelector(selector) : nil;
}

static id SpliceKit_commandTarget(id controller, id command) {
    return ((id (*)(id, SEL, id))objc_msgSend)(controller, @selector(targetForCommand:), command);
}

// LKCommandsController accepts every command, so ask the object that would run it, as a menu does.
static BOOL SpliceKit_commandEnabled(id target, id command) {
    if (!target) return NO;
    if ([target respondsToSelector:@selector(validateMenuItem:)]) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:SpliceKit_commandObject(command, @selector(name)) ?: @""
            action:((SEL (*)(id, SEL))objc_msgSend)(command, @selector(action)) keyEquivalent:@""];
        item.tag = ((NSInteger (*)(id, SEL))objc_msgSend)(command, @selector(tag));
        return ((BOOL (*)(id, SEL, id))objc_msgSend)(target, @selector(validateMenuItem:), item);
    }
    return ![target respondsToSelector:@selector(validateUserInterfaceItem:)] ||
        ((BOOL (*)(id, SEL, id))objc_msgSend)(target, @selector(validateUserInterfaceItem:), command);
}

static NSDictionary *SpliceKit_commandRow(id controller, id command) {
    NSMutableDictionary *row = [NSMutableDictionary dictionary];
    row[@"id"] = SpliceKit_commandObject(command, @selector(identifier));
    row[@"name"] = SpliceKit_commandObject(command, @selector(name));
    row[@"description"] = SpliceKit_commandObject(command, @selector(detailedDescription));
    row[@"selector"] = SpliceKit_commandSelector(command, @selector(downSelector));
    row[@"releaseSelector"] = SpliceKit_commandSelector(command, @selector(upSelector));
    NSMutableArray *groups = [NSMutableArray array];
    for (id group in SpliceKit_commandObject(command, @selector(groupIdentifiers)) ?: @[]) [groups addObject:[group description]];
    row[@"groups"] = groups;
    @try {
        id target = SpliceKit_commandTarget(controller, command);
        row[@"enabled"] = @(SpliceKit_commandEnabled(target, command));
        row[@"target"] = target ? NSStringFromClass([target class]) : nil;
    } @catch (NSException *e) {
        row[@"enabled"] = @NO;
        row[@"error"] = e.reason ?: e.name;
    }
    return row;
}

NSDictionary *SpliceKit_handleCommandsList(NSDictionary *params) {
    NSString *query = SpliceKit_jsonString(params[@"query"]).lowercaseString;
    NSString *group = SpliceKit_jsonString(params[@"group"]).lowercaseString;
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id controller = SpliceKit_commandsController();
            NSArray *commands = SpliceKit_commandObject(controller, @selector(commands));
            if (!commands) { result = @{@"error": @"Final Cut Pro's command list is unavailable"}; return; }
            NSMutableArray *rows = [NSMutableArray array];
            for (id command in commands) {
                NSDictionary *row = SpliceKit_commandRow(controller, command);
                NSString *text = [NSString stringWithFormat:@"%@\n%@\n%@\n%@", row[@"id"], row[@"name"],
                                  row[@"description"], row[@"selector"]].lowercaseString;
                if (query.length && ![text containsString:query]) continue;
                if (group.length && ![[row[@"groups"] componentsJoinedByString:@"\n"].lowercaseString containsString:group]) continue;
                [rows addObject:row];
            }
            [rows sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"id" ascending:YES]]];
            result = @{@"commands": rows, @"count": @(rows.count), @"total": @(commands.count)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

static id SpliceKit_findCommand(id controller, NSString *name, NSString **error) {
    id command = ((id (*)(id, SEL, id))objc_msgSend)(controller, @selector(commandWithIdentifier:), name);
    if (command) return command;
    NSMutableArray *matches = [NSMutableArray array];
    for (id candidate in SpliceKit_commandObject(controller, @selector(commands))) {
        for (NSString *text in @[SpliceKit_commandObject(candidate, @selector(identifier)) ?: @"",
                                 SpliceKit_commandObject(candidate, @selector(name)) ?: @""]) {
            if ([text caseInsensitiveCompare:name] == NSOrderedSame) { [matches addObject:candidate]; break; }
        }
    }
    if (matches.count == 1) return matches[0];
    *error = matches.count ? [NSString stringWithFormat:@"Several commands are named '%@'. Use an id: %@", name,
                              [[matches valueForKey:@"identifier"] componentsJoinedByString:@", "]]
                           : [NSString stringWithFormat:@"No command is named '%@'", name];
    return nil;
}

NSDictionary *SpliceKit_handleCommandsRun(NSDictionary *params) {
    NSString *name = SpliceKit_jsonString(params[@"command"]);
    if (!name.length) return @{@"error": @"command (an id or name from commands.list) is required"};
    NSNumber *repeat = SpliceKit_jsonNumber(params[@"repeat"] ?: @1);
    if (!repeat || repeat.integerValue < 1 || repeat.integerValue > 1000) return @{@"error": @"repeat must be from 1 to 1000"};
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            id controller = SpliceKit_commandsController();
            id command = controller ? SpliceKit_findCommand(controller, name, &error) : nil;
            if (!command) { result = @{@"error": error ?: @"Final Cut Pro's command list is unavailable"}; return; }
            NSString *identifier = SpliceKit_commandObject(command, @selector(identifier));
            if (!SpliceKit_commandEnabled(SpliceKit_commandTarget(controller, command), command)) {
                result = @{@"error": [NSString stringWithFormat:@"'%@' is not available now. It needs a different selection or window.",
                                      identifier]};
                return;
            }
            NSInteger ran = 0;
            for (; ran < repeat.integerValue; ran++) {
                if (!((BOOL (*)(id, SEL, id))objc_msgSend)(controller, @selector(performCommand:), command)) break;
                // Hold-down commands end with a second action when the key is released.
                SEL release = ((SEL (*)(id, SEL))objc_msgSend)(command, @selector(upSelector));
                if (release) [NSApp sendAction:release to:nil from:command];
            }
            result = ran ? @{@"status": @"ok", @"command": identifier, @"ran": @(ran)}
                         : @{@"error": [NSString stringWithFormat:@"Nothing in Final Cut Pro handled '%@'", identifier]};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro did not finish the command. It may have opened a dialog. Check dialog.detect."};
}
