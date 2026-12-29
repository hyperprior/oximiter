#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

// Keep Blood's application delegate and event loop. Finder and the File menu
// deliver paths on the main thread; Blood consumes them between frames.
@interface OXDocuments : NSObject
@property(nonatomic) uint64_t host;
@property(nonatomic) NSData *pending;
@end

@implementation OXDocuments
- (void)request:(NSURL *)url {
    self.pending = [url.path dataUsingEncoding:NSUTF8StringEncoding];
    // An Apple event need not produce any keyboard or mouse input. Wake the
    // idle reader with EV_TICK rather than waiting for its next timeout.
    if (self.host) blood_ui_post_event(self.host, 1, 0, 0, 0);
}

- (void)openDocuments:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)reply {
    NSAppleEventDescriptor *files = [event paramDescriptorForKeyword:keyDirectObject];
    NSURL *url = [[files descriptorAtIndex:1] fileURLValue];
    if (url.isFileURL) [self request:url];
    else [reply setParamDescriptor:[NSAppleEventDescriptor descriptorWithInt32:paramErr] forKeyword:keyErrorNumber];
}

- (void)browse:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.allowedContentTypes = @[UTTypePDF];
    if ([panel runModal] == NSModalResponseOK) [self request:panel.URL];
}

- (void)willLaunch:(NSNotification *)notification {
    (void)notification;
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:self andSelector:@selector(openDocuments:withReplyEvent:)
                                                 forEventClass:kCoreEventClass andEventID:kAEOpenDocuments];
}
@end

static OXDocuments *documents;
int32_t ox_pdf_application(void) {
    @autoreleasepool {
        if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.chrisaddy.oximiter"]) return 0;
        documents = [OXDocuments new];
        [NSNotificationCenter.defaultCenter addObserver:documents selector:@selector(willLaunch:)
                                                  name:NSApplicationWillFinishLaunchingNotification object:nil];
        return 1;
    }
}

void ox_pdf_app_menu(uint64_t host) {
    if (!documents) return;
    documents.host = host;
    @autoreleasepool {
        NSMenu *menu = NSApp.mainMenu;
        if (!menu) {
            menu = [NSMenu new];
            NSMenuItem *app = [menu addItemWithTitle:@"Oximiter" action:nil keyEquivalent:@""];
            app.submenu = [[NSMenu alloc] initWithTitle:@"Oximiter"];
            [app.submenu addItemWithTitle:@"Quit Oximiter" action:@selector(terminate:) keyEquivalent:@"q"];
            NSApp.mainMenu = menu;
        }
        NSMenuItem *file = [menu itemWithTitle:@"File"];
        if (!file) {
            file = [menu insertItemWithTitle:@"File" action:nil keyEquivalent:@"" atIndex:MIN(1, menu.numberOfItems)];
            file.submenu = [[NSMenu alloc] initWithTitle:@"File"];
        }
        NSMenuItem *open = [file.submenu insertItemWithTitle:@"Open PDF…" action:@selector(browse:) keyEquivalent:@"o" atIndex:0];
        open.target = documents;
    }
}

int32_t ox_pdf_browse(void) {
    if (!documents) return 0;
    @autoreleasepool { [documents browse:nil]; }
    return 1;
}

size_t ox_pdf_open_path(uint8_t *out, size_t capacity) {
    NSData *path = documents.pending;
    if (path.length && path.length <= capacity) {
        [path getBytes:out length:path.length];
        documents.pending = nil;
    }
    return path.length;
}

static NSData *editedNote;

// Use the native text input client for Dictation, composition, paste and undo.
// The app only receives the final text, never microphone samples.
int64_t ox_pdf_edit_note(const uint8_t *text, size_t length, const uint8_t *quote,
                         size_t quoteLength, int32_t retry) {
    @autoreleasepool {
        NSAlert *alert = [NSAlert new];
        alert.messageText = retry ? @"Couldn’t save the note. Check your library and try again." : @"Highlight note";
        NSString *passage = [[NSString alloc] initWithBytes:quote length:quoteLength encoding:NSUTF8StringEncoding];
        alert.informativeText = [NSString stringWithFormat:@"“%@”\n\nType or press your Dictation shortcut. Save an empty note to remove it.", passage];
        [alert addButtonWithTitle:@"Save"];
        [alert addButtonWithTitle:@"Cancel"].keyEquivalent = @"\e";

        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 400, 144)];
        scroll.borderType = NSBezelBorder;
        scroll.hasVerticalScroller = YES;
        NSTextView *editor = [[NSTextView alloc] initWithFrame:(NSRect){NSZeroPoint, scroll.contentSize}];
        editor.richText = NO;
        editor.allowsUndo = YES;
        editor.font = [NSFont systemFontOfSize:15];
        editor.textContainerInset = NSMakeSize(6, 8);
        editor.autoresizingMask = NSViewWidthSizable;
        editor.verticallyResizable = YES;
        editor.textContainer.widthTracksTextView = YES;
        editor.string = [[NSString alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
        editor.selectedRange = NSMakeRange(editor.string.length, 0);
        [editor setAccessibilityLabel:@"Note"];
        scroll.documentView = editor;
        alert.accessoryView = scroll;
        alert.window.initialFirstResponder = editor;
        if ([alert runModal] != NSAlertFirstButtonReturn) return -1;
        editedNote = [editor.string dataUsingEncoding:NSUTF8StringEncoding];
        return editedNote.length;
    }
}

void ox_pdf_take_note(uint8_t *out, size_t length) {
    if (length) [editedNote getBytes:out length:length];
    editedNote = nil;
}
