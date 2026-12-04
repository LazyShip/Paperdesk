#import <AppKit/AppKit.h>
#import <ServiceManagement/ServiceManagement.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <WebKit/WebKit.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/stat.h>

#import "app.h"
#import "profiles.h"
#import "location.h"

static NSString *const FinishedGuideKey = @"DidFinishWelcomeGuide";

static BOOL NavigationWasCancelled(NSError *error) {
    if ([error.domain isEqualToString:NSURLErrorDomain]) return error.code == NSURLErrorCancelled;
    // WebKit ends the navigation when its response becomes a file download.
    return [error.domain isEqualToString:@"WebKitErrorDomain"] && error.code == 102;
}

static NSArray<NSArray<NSString *> *> *GuidePages(void) {
    return @[
        @[@"doc.text.viewfinder", @"上传第一篇文献",
          @"点击「打开文献库」，把 PDF 拖进去。阅档会自动整理文献信息，也能识别扫描件里的文字。"],
        @[@"character.bubble", @"按需开启翻译",
          @"在文献库点「设置」，选择或新增翻译方案，填入 API Key 并开启翻译。启用自动翻译后，新文献的正文会发给当前方案的翻译服务。"],
        @[@"iphone", @"在手机上访问",
          @"让 Mac 和手机加入同一个 Tailscale 私人网络。在阅档菜单打开「远程访问…」查看连接方法和复制密码。Mac 需保持联网和唤醒，阅档需保持运行。"],
    ];
}

static NSString *StringValue(id value, NSString *fallback) {
    return [value isKindOfClass:NSString.class] ? value : fallback;
}

static NSString *Trim(NSString *value) {
    return [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSTextField *Label(NSString *text, NSFont *font, NSColor *color, CGFloat width) {
    NSTextField *label = [NSTextField wrappingLabelWithString:text];
    label.font = font;
    label.textColor = color;
    label.maximumNumberOfLines = 0;
    [label.widthAnchor constraintLessThanOrEqualToConstant:width].active = YES;
    return label;
}

static NSStackView *Stack(NSUserInterfaceLayoutOrientation orientation, CGFloat spacing) {
    NSStackView *stack = [NSStackView new];
    stack.orientation = orientation;
    stack.spacing = spacing;
    stack.alignment = orientation == NSUserInterfaceLayoutOrientationVertical ? NSLayoutAttributeLeading : NSLayoutAttributeCenterY;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    return stack;
}

static void InstallStack(NSView *container, NSStackView *stack, CGFloat margin) {
    [container addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:container.topAnchor constant:margin],
        [stack.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:margin],
        [stack.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-margin],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:container.bottomAnchor constant:-margin]
    ]];
}

@interface PaperdeskController : NSObject <NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate>
@property(nonatomic) NSWindow *window;
@property(nonatomic) NSWindow *settingsWindow;
@property(nonatomic) NSURL *selectedFolder;
@property(nonatomic) NSTextField *locationField;
@property(nonatomic) NSWindow *libraryWindow;
@property(nonatomic) WKWebView *libraryWebView;
@property(nonatomic) NSMapTable<WKDownload *, NSArray<NSURL *> *> *downloadLocations;
@property(nonatomic) NSWindow *guideWindow;
@property(nonatomic) NSImageView *guideIcon;
@property(nonatomic) NSTextField *guideProgress;
@property(nonatomic) NSTextField *guideTitle;
@property(nonatomic) NSTextField *guideText;
@property(nonatomic) NSButton *guideBack;
@property(nonatomic) NSButton *guideNext;
@property(nonatomic) NSUInteger guideStep;
@property(nonatomic) NSStatusItem *statusItem;
@property(nonatomic) NSButton *openButton;
@property(nonatomic) NSButton *retryButton;
@property(nonatomic) NSTextField *statusLabel;
@property(nonatomic) NSTextField *messageLabel;
@property(nonatomic) NSMutableArray<NSMenuItem *> *openMenuItems;
@property(nonatomic) NSMutableArray<NSMenuItem *> *backupMenuItems;
@property(nonatomic) NSMutableArray<NSMenuItem *> *launchMenuItems;
@property(nonatomic) NSPopUpButton *profilePicker;
@property(nonatomic) NSButton *removeProfileButton;
@property(nonatomic) NSButton *enabledField;
@property(nonatomic) NSButton *autoField;
@property(nonatomic) NSTextField *baseField;
@property(nonatomic) NSTextField *modelField;
@property(nonatomic) NSSecureTextField *keyField;
@property(nonatomic) NSTextField *settingsFeedback;
@property(nonatomic) NSArray<NSButton *> *settingsActionButtons;
@property(nonatomic) NSMutableDictionary *currentConfig;
@property(nonatomic) BOOL running;
@property(nonatomic) BOOL backingUp;
@property(nonatomic) BOOL clearingLibrary;
@property(nonatomic) BOOL uninstalling;
@end

@implementation PaperdeskController

- (NSButton *)button:(NSString *)title action:(SEL)action {
    return [NSButton buttonWithTitle:title target:self action:action];
}

- (NSURL *)libraryURL {
    NSInteger port = [NSProcessInfo.processInfo.environment[@"PAPERDESK_PORT"] integerValue];
    if (port <= 0 || port > 65535) port = 9040;
    return [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%ld", (long)port]];
}

- (NSURL *)configURL {
    return [PDDataDirectory() URLByAppendingPathComponent:@"translation.json" isDirectory:NO];
}

- (NSDictionary *)configAtURL:(NSURL *)url {
    NSData *contents = url ? [NSData dataWithContentsOfURL:url] : nil;
    id config = contents ? [NSJSONSerialization JSONObjectWithData:contents options:0 error:NULL] : nil;
    return [config isKindOfClass:NSDictionary.class] ? config : nil;
}

- (NSDictionary *)defaultTranslationSettings {
    NSURL *sample = [NSBundle.mainBundle URLForResource:@"translation.example" withExtension:@"json"];
    return [self configAtURL:sample];
}

- (NSDictionary *)readConfig {
    return [self configAtURL:self.configURL] ?: self.defaultTranslationSettings ?: @{};
}

- (BOOL)writeConfig:(NSDictionary *)config error:(NSError **)error {
    NSData *data = [NSJSONSerialization dataWithJSONObject:config
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:error];
    NSURL *url = self.configURL;
    @synchronized (PDTranslationSettingsLock()) {
        if (!data || ![data writeToURL:url options:NSDataWritingAtomic error:error]) return NO;
        chmod(url.fileSystemRepresentation, S_IRUSR | S_IWUSR);
        return YES;
    }
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [self buildMenus];
    [self buildWindow];
    [self startServer:nil];
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    if (!self.running || self.window.attachedSheet) [self showWindow:nil];
    else [self openLibrary:nil];
    return YES;
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    [self updateLogin];
}

- (NSMenuItem *)addItem:(NSString *)title action:(SEL)action key:(NSString *)key to:(NSMenu *)menu {
    NSMenuItem *item = [menu addItemWithTitle:title action:action keyEquivalent:key];
    item.target = self;
    return item;
}

- (void)addLibraryActionsToMenu:(NSMenu *)menu {
    [self.openMenuItems addObject:[self addItem:@"打开文献库" action:@selector(openLibrary:) key:@"" to:menu]];
    [self addItem:@"设置…" action:@selector(openSettings:) key:@"," to:menu];
    [menu addItem:NSMenuItem.separatorItem];
    [self addItem:@"远程访问…" action:@selector(remoteHelp:) key:@"" to:menu];
    [self addItem:@"复制远程密码" action:@selector(copyPassword:) key:@"" to:menu];
    [self.launchMenuItems addObject:[self addItem:@"登录 Mac 时自动启动" action:@selector(toggleLogin:) key:@"" to:menu]];
    [menu addItem:NSMenuItem.separatorItem];
    [self.backupMenuItems addObject:[self addItem:@"备份文献库…" action:@selector(backupLibrary:) key:@"" to:menu]];
    [self addItem:@"打开资料目录" action:@selector(openDataFolder:) key:@"" to:menu];
    [menu addItem:NSMenuItem.separatorItem];
    [self addItem:@"新手指南…" action:@selector(showGuide:) key:@"" to:menu];
}

- (void)buildMenus {
    self.openMenuItems = [NSMutableArray array];
    self.backupMenuItems = [NSMutableArray array];
    self.launchMenuItems = [NSMutableArray array];

    NSMenu *main = [NSMenu new];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"阅档"];
    appMenu.autoenablesItems = NO;
    NSMenuItem *app = [NSMenuItem new];
    [main addItem:app];
    app.submenu = appMenu;
    NSMenuItem *about = [appMenu addItemWithTitle:@"关于阅档" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    about.target = NSApp;
    [appMenu addItem:NSMenuItem.separatorItem];
    [self addLibraryActionsToMenu:appMenu];
    [appMenu addItem:NSMenuItem.separatorItem];
    [self addItem:@"卸载阅档…" action:@selector(uninstallApp:) key:@"" to:appMenu];
    NSMenuItem *exit = [appMenu addItemWithTitle:@"退出阅档" action:@selector(terminate:) keyEquivalent:@"q"];
    exit.target = NSApp;

    NSMenuItem *edit = [NSMenuItem new];
    [main addItem:edit];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"编辑"];
    edit.submenu = editMenu;
    [editMenu addItemWithTitle:@"撤销" action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu addItem:NSMenuItem.separatorItem];
    [editMenu addItemWithTitle:@"剪切" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"复制" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"粘贴" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"全选" action:@selector(selectAll:) keyEquivalent:@"a"];

    NSMenuItem *windows = [NSMenuItem new];
    [main addItem:windows];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"窗口"];
    windows.submenu = windowMenu;
    [windowMenu addItemWithTitle:@"关闭窗口" action:@selector(performClose:) keyEquivalent:@"w"];
    [windowMenu addItemWithTitle:@"最小化" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    NSApp.mainMenu = main;
    NSApp.windowsMenu = windowMenu;

    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSImage *mark = [NSImage imageWithSystemSymbolName:@"books.vertical" accessibilityDescription:@"阅档"];
    mark.template = YES;
    self.statusItem.button.image = mark;
    self.statusItem.button.toolTip = @"阅档";
    NSMenu *status = [NSMenu new];
    status.autoenablesItems = NO;
    [self addLibraryActionsToMenu:status];
    NSMenuItem *show = [[NSMenuItem alloc] initWithTitle:@"显示阅档窗口" action:@selector(showWindow:) keyEquivalent:@""];
    show.target = self;
    [status insertItem:show atIndex:1];
    [status addItem:NSMenuItem.separatorItem];
    [self addItem:@"卸载阅档…" action:@selector(uninstallApp:) key:@"" to:status];
    NSMenuItem *quit = [status addItemWithTitle:@"退出阅档" action:@selector(terminate:) keyEquivalent:@""];
    quit.target = NSApp;
    self.statusItem.menu = status;
    [self updateLogin];
}

- (void)buildWindow {
    CGFloat labelWidth = 340;
    NSFont *small = [NSFont systemFontOfSize:13];
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 390, 254)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"阅档";
    self.window.titleVisibility = NSWindowTitleHidden;
    self.window.releasedWhenClosed = NO;
    [self.window center];

    NSStackView *content = Stack(NSUserInterfaceLayoutOrientationVertical, 7);
    content.alignment = NSLayoutAttributeCenterX;
    NSImageView *icon = [NSImageView imageViewWithImage:NSApp.applicationIconImage];
    icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [icon setAccessibilityElement:NO];
    [icon.widthAnchor constraintEqualToConstant:54].active = YES;
    [icon.heightAnchor constraintEqualToConstant:54].active = YES;
    [content addArrangedSubview:icon];
    NSTextField *heading = Label(@"阅档", [NSFont systemFontOfSize:28 weight:NSFontWeightSemibold], NSColor.labelColor, labelWidth);
    [content addArrangedSubview:heading];
    self.statusLabel = Label(@"正在启动…", small, NSColor.secondaryLabelColor, labelWidth);
    [self.statusLabel setAccessibilityLabel:@"文献库状态"];
    self.statusLabel.alignment = NSTextAlignmentCenter;
    [content addArrangedSubview:self.statusLabel];
    [content setCustomSpacing:16 afterView:self.statusLabel];

    self.openButton = [self button:@"打开文献库" action:@selector(openLibrary:)];
    self.openButton.controlSize = NSControlSizeLarge;
    self.openButton.keyEquivalent = @"\r";
    [self.openButton.widthAnchor constraintEqualToConstant:168].active = YES;
    [content addArrangedSubview:self.openButton];
    self.retryButton = [self button:@"重新启动服务" action:@selector(startServer:)];
    self.retryButton.controlSize = NSControlSizeLarge;
    self.retryButton.hidden = YES;
    [content addArrangedSubview:self.retryButton];
    NSButton *settings = [self button:@"设置…" action:@selector(openSettings:)];
    settings.bordered = NO;
    settings.contentTintColor = NSColor.controlAccentColor;
    [content addArrangedSubview:settings];

    self.messageLabel = Label(@"", small, NSColor.secondaryLabelColor, labelWidth);
    self.messageLabel.hidden = YES;
    self.messageLabel.alignment = NSTextAlignmentCenter;
    [content addArrangedSubview:self.messageLabel];
    InstallStack(self.window.contentView, content, 20);
}

- (void)showWindow:(id)sender {
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)maybeShowGuide {
    if (self.running && ![NSUserDefaults.standardUserDefaults boolForKey:FinishedGuideKey]) {
        [self showGuide:nil];
    }
}

- (void)showGuide:(id)sender {
    [self showWindow:nil];
    if (self.window.attachedSheet || self.guideWindow) return;
    self.guideStep = 0;
    self.guideWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 390, 263)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    self.guideWindow.title = @"新手指南";
    self.guideWindow.releasedWhenClosed = NO;

    NSView *container = self.guideWindow.contentView;
    NSStackView *content = Stack(NSUserInterfaceLayoutOrientationVertical, 8);
    self.guideIcon = [[NSImageView alloc] init];
    self.guideIcon.imageScaling = NSImageScaleProportionallyUpOrDown;
    self.guideIcon.contentTintColor = NSColor.controlAccentColor;
    [self.guideIcon setAccessibilityElement:NO];
    [self.guideIcon.widthAnchor constraintEqualToConstant:36].active = YES;
    [self.guideIcon.heightAnchor constraintEqualToConstant:36].active = YES;
    [content addArrangedSubview:self.guideIcon];
    self.guideProgress = Label(@"", [NSFont systemFontOfSize:12], NSColor.secondaryLabelColor, 342);
    [content addArrangedSubview:self.guideProgress];
    self.guideTitle = Label(@"", [NSFont systemFontOfSize:24 weight:NSFontWeightSemibold], NSColor.labelColor, 342);
    [content addArrangedSubview:self.guideTitle];
    self.guideText = Label(@"", [NSFont systemFontOfSize:14], NSColor.secondaryLabelColor, 342);
    [content addArrangedSubview:self.guideText];
    InstallStack(container, content, 24);

    NSButton *skip = [self button:@"跳过" action:@selector(skipGuide:)];
    skip.translatesAutoresizingMaskIntoConstraints = NO;
    skip.keyEquivalent = @"\e";
    [container addSubview:skip];
    NSStackView *navigation = Stack(NSUserInterfaceLayoutOrientationHorizontal, 8);
    self.guideBack = [self button:@"上一步" action:@selector(previousGuideStep:)];
    self.guideNext = [self button:@"下一步" action:@selector(advanceGuide:)];
    self.guideNext.keyEquivalent = @"\r";
    [navigation addArrangedSubview:self.guideBack];
    [navigation addArrangedSubview:self.guideNext];
    [container addSubview:navigation];
    [NSLayoutConstraint activateConstraints:@[
        [skip.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:24],
        [skip.centerYAnchor constraintEqualToAnchor:navigation.centerYAnchor],
        [navigation.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-24],
        [navigation.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-24],
        [content.bottomAnchor constraintLessThanOrEqualToAnchor:navigation.topAnchor constant:-14]
    ]];

    [self updateGuide];
    [self.window beginSheet:self.guideWindow completionHandler:^(NSModalResponse response) {
        if (response == NSModalResponseOK) [self openLibrary:nil];
    }];
}

- (void)updateGuide {
    NSArray<NSArray<NSString *> *> *pages = GuidePages();
    NSArray<NSString *> *page = pages[self.guideStep];
    self.guideIcon.image = [NSImage imageWithSystemSymbolName:page[0] accessibilityDescription:nil];
    self.guideProgress.stringValue = [NSString stringWithFormat:@"第 %lu 步，共 %lu 步",
        (unsigned long)self.guideStep + 1, (unsigned long)pages.count];
    self.guideTitle.stringValue = page[1];
    self.guideText.stringValue = page[2];
    self.guideBack.hidden = self.guideStep == 0;
    if (self.guideStep + 1 < pages.count) self.guideNext.title = @"下一步";
    else self.guideNext.title = self.running ? @"打开文献库" : @"完成";
}

- (void)previousGuideStep:(id)sender {
    if (!self.guideWindow || self.guideStep == 0) return;
    self.guideStep--;
    [self updateGuide];
}

- (void)advanceGuide:(id)sender {
    if (!self.guideWindow) return;
    if (self.guideStep + 1 < GuidePages().count) {
        self.guideStep++;
        [self updateGuide];
        return;
    }
    [self dismissGuideOpeningLibrary:self.running];
}

- (void)skipGuide:(id)sender {
    [self dismissGuideOpeningLibrary:NO];
}

- (void)dismissGuideOpeningLibrary:(BOOL)openLibrary {
    NSWindow *sheet = self.guideWindow;
    if (!sheet) return;
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:FinishedGuideKey];
    self.guideWindow = nil;
    [self.window endSheet:sheet returnCode:openLibrary ? NSModalResponseOK : NSModalResponseCancel];
    [sheet orderOut:nil];
}

- (void)updateLibraryActions {
    for (NSMenuItem *item in self.openMenuItems) item.enabled = self.running;
    for (NSMenuItem *item in self.backupMenuItems) item.enabled = self.running && !self.backingUp;
}

- (void)startServer:(id)sender {
    if (self.running) return;
    NSError *error = nil;
    self.running = PDStartServer(&error);
    self.openButton.hidden = !self.running;
    self.retryButton.hidden = self.running;
    self.statusLabel.stringValue = self.running ? @"私人文献库" :
        (error.localizedDescription ?: @"文献库启动失败，请重试。");
    self.statusLabel.textColor = self.running ? NSColor.secondaryLabelColor : NSColor.systemOrangeColor;
    [self updateLibraryActions];
    if (self.running) {
        [self maybeShowGuide];
        if (!self.guideWindow) [self openLibrary:nil];
    } else {
        [self showWindow:nil];
    }
}

- (void)openLibrary:(id)sender {
    if (!self.running || self.guideWindow) return;
    if (!self.libraryWindow) [self buildLibraryWindow];
    if (!self.window.attachedSheet) [self.window orderOut:nil];
    [self.libraryWindow makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    NSURL *current = self.libraryWebView.URL;
    if (!self.libraryWebView.loading && (!current || [current.path isEqualToString:@"/login"])) {
        [self loadLibrary];
    }
}

- (void)buildLibraryWindow {
    NSRect visible = NSScreen.mainScreen.visibleFrame;
    CGFloat width = NSWidth(visible) > 0 ? MIN(1100, NSWidth(visible) - 32) : 1100;
    CGFloat height = NSHeight(visible) > 0 ? MIN(760, NSHeight(visible) - 48) : 760;
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
        NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
    self.libraryWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, width, height)
                                                       styleMask:style backing:NSBackingStoreBuffered defer:NO];
    self.libraryWindow.title = @"阅档文献库";
    self.libraryWindow.contentMinSize = NSMakeSize(440, 360);
    self.libraryWindow.releasedWhenClosed = NO;
    [self.libraryWindow center];
    [self.libraryWindow setFrameAutosaveName:@"Paperdesk Library"];
    NSView *settingsView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 88, 30)];
    NSButton *settings = [self button:@"设置" action:@selector(openSettings:)];
    settings.image = [NSImage imageWithSystemSymbolName:@"gearshape" accessibilityDescription:nil];
    settings.imagePosition = NSImageLeft;
    settings.bezelStyle = NSBezelStyleTexturedRounded;
    settings.toolTip = @"打开阅档设置";
    settings.frame = NSMakeRect(0, 3, 76, 24);
    settings.autoresizingMask = NSViewMinYMargin | NSViewMaxYMargin;
    [settingsView addSubview:settings];
    NSTitlebarAccessoryViewController *settingsAccessory = [NSTitlebarAccessoryViewController new];
    settingsAccessory.layoutAttribute = NSLayoutAttributeTrailing;
    settingsAccessory.view = settingsView;
    [self.libraryWindow addTitlebarAccessoryViewController:settingsAccessory];

    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    self.libraryWebView = [[WKWebView alloc] initWithFrame:self.libraryWindow.contentView.bounds configuration:configuration];
    self.libraryWebView.navigationDelegate = self;
    self.libraryWebView.UIDelegate = self;
    self.libraryWindow.contentView = self.libraryWebView;
    self.downloadLocations = [NSMapTable strongToStrongObjectsMapTable];
}

- (void)loadLibrary {
    NSString *ticket = PDIssueBrowserTicket();
    if (!ticket.length) {
        [self showLibraryLoadError];
        return;
    }
    NSURLComponents *target = [NSURLComponents componentsWithURL:self.libraryURL resolvingAgainstBaseURL:NO];
    target.path = @"/login";
    target.fragment = ticket;
    [self.libraryWebView loadRequest:[NSURLRequest requestWithURL:target.URL]];
}

- (BOOL)isLibraryURL:(NSURL *)url {
    NSURL *origin = self.libraryURL;
    return [url.scheme isEqualToString:origin.scheme] && [url.host isEqualToString:origin.host] &&
        [url.port isEqual:origin.port] && !url.user && !url.password;
}

- (void)showLibraryLoadError {
    if (!self.libraryWindow.isVisible || self.libraryWindow.attachedSheet) return;
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"无法打开文献库";
    [alert addButtonWithTitle:@"重试"];
    [alert addButtonWithTitle:@"关闭"];
    [alert beginSheetModalForWindow:self.libraryWindow completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn) [self loadLibrary];
        else [self.libraryWindow close];
    }];
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action
 decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    if (![self isLibraryURL:action.request.URL]) {
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    decisionHandler(action.shouldPerformDownload ? WKNavigationActionPolicyDownload : WKNavigationActionPolicyAllow);
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationResponse:(WKNavigationResponse *)navigation
 decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    NSURLResponse *response = navigation.response;
    if (![self isLibraryURL:response.URL]) {
        decisionHandler(WKNavigationResponsePolicyCancel);
        return;
    }
    NSString *disposition = [response isKindOfClass:NSHTTPURLResponse.class] ?
        [(NSHTTPURLResponse *)response valueForHTTPHeaderField:@"Content-Disposition"] : nil;
    BOOL download = [disposition.lowercaseString hasPrefix:@"attachment"] || !navigation.canShowMIMEType;
    decisionHandler(download ? WKNavigationResponsePolicyDownload : WKNavigationResponsePolicyAllow);
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (!NavigationWasCancelled(error)) [self showLibraryLoadError];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (!NavigationWasCancelled(error)) [self showLibraryLoadError];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    [self showLibraryLoadError];
}

- (void)webView:(WKWebView *)webView runOpenPanelWithParameters:(WKOpenPanelParameters *)parameters
 initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSArray<NSURL *> *))completionHandler {
    if (!frame.mainFrame || ![self isLibraryURL:frame.request.URL] || self.libraryWindow.attachedSheet) {
        completionHandler(nil);
        return;
    }
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"选择 PDF";
    panel.prompt = @"上传";
    panel.allowedContentTypes = @[UTTypePDF];
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection;
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    [panel beginSheetModalForWindow:self.libraryWindow completionHandler:^(NSModalResponse response) {
        completionHandler(response == NSModalResponseOK ? panel.URLs : nil);
    }];
}

- (void)webView:(WKWebView *)webView runJavaScriptConfirmPanelWithMessage:(NSString *)message
 initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(BOOL))completionHandler {
    if (!frame.mainFrame || ![self isLibraryURL:frame.request.URL] || self.libraryWindow.attachedSheet) {
        completionHandler(NO);
        return;
    }
    NSAlert *alert = [NSAlert new];
    alert.messageText = message;
    [alert addButtonWithTitle:@"继续"];
    [alert addButtonWithTitle:@"取消"];
    [alert beginSheetModalForWindow:self.libraryWindow completionHandler:^(NSModalResponse response) {
        completionHandler(response == NSAlertFirstButtonReturn);
    }];
}

- (void)webView:(WKWebView *)webView navigationAction:(WKNavigationAction *)action didBecomeDownload:(WKDownload *)download {
    download.delegate = self;
}

- (void)webView:(WKWebView *)webView navigationResponse:(WKNavigationResponse *)response didBecomeDownload:(WKDownload *)download {
    download.delegate = self;
}

- (void)download:(WKDownload *)download willPerformHTTPRedirection:(NSHTTPURLResponse *)response
 newRequest:(NSURLRequest *)request decisionHandler:(void (^)(WKDownloadRedirectPolicy))decisionHandler {
    decisionHandler([self isLibraryURL:request.URL] ? WKDownloadRedirectPolicyAllow : WKDownloadRedirectPolicyCancel);
}

- (void)download:(WKDownload *)download decideDestinationUsingResponse:(NSURLResponse *)response
 suggestedFilename:(NSString *)suggestedFilename completionHandler:(void (^)(NSURL *))completionHandler {
    if (self.libraryWindow.attachedSheet || ![self isLibraryURL:response.URL]) {
        completionHandler(nil);
        return;
    }
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.title = @"保存下载";
    panel.canCreateDirectories = YES;
    NSString *name = suggestedFilename.lastPathComponent;
    panel.nameFieldStringValue = name.length && ![name isEqualToString:@"."] && ![name isEqualToString:@".."] ? name : @"阅档下载";
    [panel beginSheetModalForWindow:self.libraryWindow completionHandler:^(NSModalResponse result) {
        NSURL *destination = panel.URL;
        if (result != NSModalResponseOK || !destination) {
            completionHandler(nil);
            return;
        }
        NSString *temporaryName = [@".paperdesk-download-" stringByAppendingString:NSUUID.UUID.UUIDString];
        NSURL *temporary = [destination.URLByDeletingLastPathComponent URLByAppendingPathComponent:temporaryName];
        [self.downloadLocations setObject:@[temporary, destination] forKey:download];
        completionHandler(temporary);
    }];
}

- (void)downloadDidFinish:(WKDownload *)download {
    NSArray<NSURL *> *locations = [self.downloadLocations objectForKey:download];
    if (!locations) return;
    [self.downloadLocations removeObjectForKey:download];
    if (rename(locations[0].fileSystemRepresentation, locations[1].fileSystemRepresentation) != 0) {
        [NSFileManager.defaultManager removeItemAtURL:locations[0] error:NULL];
        [self showLibraryDownloadError];
    }
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error resumeData:(NSData *)resumeData {
    NSArray<NSURL *> *locations = [self.downloadLocations objectForKey:download];
    if (!locations) return;
    [self.downloadLocations removeObjectForKey:download];
    [NSFileManager.defaultManager removeItemAtURL:locations.firstObject error:NULL];
    [self showLibraryDownloadError];
}

- (void)showLibraryDownloadError {
    if (!self.libraryWindow.isVisible || self.libraryWindow.attachedSheet) return;
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"无法保存文件，请重试。";
    [alert addButtonWithTitle:@"好"];
    [alert beginSheetModalForWindow:self.libraryWindow completionHandler:nil];
}

- (void)message:(NSString *)message {
    self.messageLabel.stringValue = message;
    self.messageLabel.hidden = !message.length;
}

- (void)copyPassword:(id)sender {
    NSURL *url = [PDDataDirectory() URLByAppendingPathComponent:@"password.txt" isDirectory:NO];
    NSString *password = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:NULL];
    [self showWindow:nil];
    if (!password.length) {
        [self message:@"文献库启动后即可复制远程密码。"];
        return;
    }
    NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
    [pasteboard clearContents];
    BOOL copied = [pasteboard setString:Trim(password) forType:NSPasteboardTypeString];
    [self message:copied ? @"已复制远程密码。" : @"无法复制远程密码。"];
}

- (void)openDataFolder:(id)sender {
    NSURL *directory = PDCurrentLibraryFolder();
    if (!directory) return;
    if (![NSWorkspace.sharedWorkspace openURL:directory]) {
        [self showWindow:nil];
        [self message:@"资料目录尚未建立。请先启动服务。"];
    }
}

- (void)backupLibrary:(id)sender {
    if (!self.running || self.backingUp || self.window.attachedSheet) return;
    [self showWindow:nil];
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.title = @"备份文献库";
    panel.canCreateDirectories = YES;
    NSDateFormatter *date = [NSDateFormatter new];
    date.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    date.dateFormat = @"yyyy-MM-dd-HHmmss";
    panel.nameFieldStringValue = [NSString stringWithFormat:@"阅档备份-%@.sqlite3", [date stringFromDate:NSDate.date]];
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        NSURL *destination = panel.URL;
        if (response != NSModalResponseOK || !destination) return;
        self.backingUp = YES;
        [self updateLibraryActions];
        [self message:@"正在备份文献库…"];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSError *error = nil;
            BOOL success = PDBackupLibrary(destination, &error);
            dispatch_async(dispatch_get_main_queue(), ^{
                self.backingUp = NO;
                [self updateLibraryActions];
                [self message:success ? @"文献库备份已保存。" : (error.localizedDescription ?: @"备份失败，请重试。")];
            });
        });
    }];
}

- (void)updateLogin {
    SMAppServiceStatus status = SMAppService.mainAppService.status;
    for (NSMenuItem *item in self.launchMenuItems) {
        item.state = status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)showUninstallError:(NSString *)message inWindow:(NSWindow *)window {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"暂时无法卸载阅档";
    alert.informativeText = message;
    [alert addButtonWithTitle:@"好"];
    [alert beginSheetModalForWindow:window completionHandler:nil];
}

- (void)uninstallApp:(id)sender {
    if (self.uninstalling || self.window.attachedSheet || self.libraryWindow.attachedSheet) return;
    NSWindow *window = self.libraryWindow.isVisible ? self.libraryWindow : self.window;
    [window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    if (self.backingUp || self.downloadLocations.count > 0) {
        [self showUninstallError:@"请等备份和下载完成后再卸载。" inWindow:window];
        return;
    }
    NSURL *data = PDDataDirectory().URLByStandardizingPath;
    NSString *defaultPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Paperdesk"];
    if (![data.path isEqualToString:defaultPath.stringByStandardizingPath]) {
        [self showUninstallError:@"卸载入口只处理阅档的默认资料目录。" inWindow:window];
        return;
    }

    NSAlert *alert = [NSAlert new];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = @"卸载阅档？";
    alert.informativeText = @"阅档会退出。App 和本机文献库（包括 PDF、译文、标签和 API 设置）会移到废纸篓。另存的备份会保留。";
    NSButton *confirm = [alert addButtonWithTitle:@"移到废纸篓"];
    confirm.hasDestructiveAction = YES;
    confirm.keyEquivalent = @"";
    NSButton *cancel = [alert addButtonWithTitle:@"取消"];
    cancel.keyEquivalent = @"\033";
    alert.window.defaultButtonCell = (NSButtonCell *)cancel.cell;
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn || self.uninstalling) return;
        if (self.backingUp || self.downloadLocations.count > 0) {
            [self showUninstallError:@"请等备份和下载完成后再卸载。" inWindow:window];
            return;
        }
        NSBundle *bundle = NSBundle.mainBundle;
        NSURL *helper = [bundle URLForResource:@"uninstall" withExtension:nil];
        if (!helper) {
            [self showUninstallError:@"找不到卸载程序。请重新安装阅档后再试。" inWindow:window];
            return;
        }
        NSTask *task = [NSTask new];
        task.executableURL = helper;
        task.arguments = @[@"--app", bundle.bundleURL.URLByStandardizingPath.path, @"--data", data.path,
                           @"--pid", @(NSProcessInfo.processInfo.processIdentifier).stringValue];
        NSError *error = nil;
        if (![task launchAndReturnError:&error]) {
            [self showUninstallError:error.localizedDescription ?: @"无法启动卸载程序。" inWindow:window];
            return;
        }

        self.uninstalling = YES;
        SMAppService *service = SMAppService.mainAppService;
        if (service.status == SMAppServiceStatusEnabled || service.status == SMAppServiceStatusRequiresApproval) {
            [service unregisterAndReturnError:NULL];
        }
        [NSApp terminate:nil];
    }];
}

- (void)toggleLogin:(id)sender {
    SMAppService *service = SMAppService.mainAppService;
    SMAppServiceStatus status = service.status;
    if (status == SMAppServiceStatusRequiresApproval) {
        [SMAppService openSystemSettingsLoginItems];
        return;
    }
    NSError *error = nil;
    BOOL ok = status == SMAppServiceStatusEnabled ? [service unregisterAndReturnError:&error]
                                                   : [service registerAndReturnError:&error];
    [self updateLogin];
    if (ok && service.status == SMAppServiceStatusRequiresApproval) [SMAppService openSystemSettingsLoginItems];
    if (ok) return;
    [self showWindow:nil];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"登录项设置未完成";
    alert.informativeText = error.localizedDescription ?: @"可以在系统设置的「登录项」里设置阅档。";
    [alert addButtonWithTitle:@"打开登录项设置"];
    [alert addButtonWithTitle:@"关闭"];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn) [SMAppService openSystemSettingsLoginItems];
    }];
}

- (void)remoteHelp:(id)sender {
    if (self.window.attachedSheet) return;
    [self showWindow:nil];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"使用 Tailscale 私人访问";
    alert.informativeText = [NSString stringWithFormat:@"在这台 Mac 和手机或电脑上安装 Tailscale，连接同一个私人网络。用 Tailscale Serve 将 HTTPS 地址转发到 %@。在另一台设备打开 HTTPS 地址，输入远程密码。\n\n保持这台 Mac 联网、唤醒，并让阅档继续运行。", self.libraryURL.absoluteString];
    [alert addButtonWithTitle:@"复制远程密码"];
    [alert addButtonWithTitle:@"查看 Tailscale 说明"];
    [alert addButtonWithTitle:@"关闭"];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn) [self copyPassword:nil];
        if (response == NSAlertSecondButtonReturn) [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://tailscale.com/docs/features/tailscale-serve"]];
    }];
}

- (void)addField:(NSControl *)field title:(NSString *)title to:(NSStackView *)stack {
    NSTextField *label = [NSTextField labelWithString:title];
    [label setAccessibilityServesAsTitleForUIElements:@[field]];
    [label.widthAnchor constraintEqualToConstant:78].active = YES;
    [field.widthAnchor constraintEqualToConstant:330].active = YES;
    NSStackView *row = Stack(NSUserInterfaceLayoutOrientationHorizontal, 10);
    [row addArrangedSubview:label];
    [row addArrangedSubview:field];
    [stack addArrangedSubview:row];
}

- (void)openSettings:(id)sender {
    if (self.settingsWindow || self.window.attachedSheet || self.libraryWindow.attachedSheet) return;
    NSWindow *parent = self.libraryWindow.isVisible ? self.libraryWindow : self.window;
    [parent makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    self.currentConfig = PDNormalizeTranslationProfiles(self.readConfig);
    self.settingsWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 500, 460)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    self.settingsWindow.title = @"设置";
    self.settingsWindow.releasedWhenClosed = NO;
    NSStackView *content = Stack(NSUserInterfaceLayoutOrientationVertical, 11);
    self.selectedFolder = nil;
    NSStackView *location = Stack(NSUserInterfaceLayoutOrientationHorizontal, 8);
    [location addArrangedSubview:[NSTextField labelWithString:@"文献库保存位置"]];
    NSString *path = PDCurrentLibraryFolder().path ?: @"位置不可用";
    self.locationField = [NSTextField labelWithString:path.stringByAbbreviatingWithTildeInPath];
    self.locationField.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.locationField.toolTip = path;
    [self.locationField.widthAnchor constraintEqualToConstant:240].active = YES;
    [location addArrangedSubview:self.locationField];
    NSButton *chooseFolder = [self button:@"选择文件夹…" action:@selector(chooseLibraryFolder:)];
    chooseFolder.enabled = self.running;
    [location addArrangedSubview:chooseFolder];
    [content addArrangedSubview:location];
    NSStackView *profiles = Stack(NSUserInterfaceLayoutOrientationHorizontal, 10);
    NSTextField *profileLabel = [NSTextField labelWithString:@"翻译方案"];
    [profileLabel.widthAnchor constraintEqualToConstant:78].active = YES;
    self.profilePicker = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.profilePicker.target = self;
    self.profilePicker.action = @selector(selectTranslationProfile:);
    [self.profilePicker.widthAnchor constraintEqualToConstant:184].active = YES;
    [profileLabel setAccessibilityServesAsTitleForUIElements:@[self.profilePicker]];
    NSButton *addProfile = [self button:@"新增…" action:@selector(addTranslationProfile:)];
    [addProfile setAccessibilityLabel:@"新增翻译方案"];
    self.removeProfileButton = [self button:@"删除…" action:@selector(removeTranslationProfile:)];
    [self.removeProfileButton setAccessibilityLabel:@"删除选中的翻译方案"];
    [profiles addArrangedSubview:profileLabel];
    [profiles addArrangedSubview:self.profilePicker];
    [profiles addArrangedSubview:addProfile];
    [profiles addArrangedSubview:self.removeProfileButton];
    [content addArrangedSubview:profiles];
    self.enabledField = [NSButton checkboxWithTitle:@"启用翻译" target:self action:@selector(toggleTranslation:)];
    self.autoField = [NSButton checkboxWithTitle:@"新文献入库后自动翻译正文" target:nil action:NULL];
    [content addArrangedSubview:self.enabledField];
    [content addArrangedSubview:self.autoField];
    self.baseField = [NSTextField textFieldWithString:@""];
    self.baseField.placeholderString = @"https://api.deepseek.com";
    self.modelField = [NSTextField textFieldWithString:@""];
    self.modelField.placeholderString = @"deepseek-flash";
    self.keyField = [NSSecureTextField new];
    self.keyField.placeholderString = @"粘贴 API Key";
    NSPopUpButton *languagePicker = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [languagePicker addItemWithTitle:PDTranslationTargetLanguage];
    [languagePicker setAccessibilityLabel:@"目标语言"];
    [self addField:self.baseField title:@"API 地址" to:content];
    [self addField:self.modelField title:@"模型" to:content];
    [self addField:self.keyField title:@"API Key" to:content];
    [self addField:languagePicker title:@"目标语言" to:content];
    [content addArrangedSubview:Label(@"保存后使用选中的方案。启用翻译后，缺少中文标题时会发送原文标题。正文按段发送。地址填兼容 Chat Completions 的服务根地址。", [NSFont systemFontOfSize:13], NSColor.secondaryLabelColor, 450)];
    self.settingsFeedback = Label(@"", [NSFont systemFontOfSize:13], NSColor.secondaryLabelColor, 420);
    self.settingsFeedback.hidden = YES;
    [content addArrangedSubview:self.settingsFeedback];
    NSStackView *actions = Stack(NSUserInterfaceLayoutOrientationHorizontal, 8);
    NSButton *clearLibrary = [self button:@"清空文献库…" action:@selector(clearLibrary:)];
    NSButton *clearSettings = [self button:@"清除所有本机设置…" action:@selector(resetSettings:)];
    [actions addArrangedSubview:clearLibrary];
    [actions addArrangedSubview:clearSettings];
    NSView *spacer = [NSView new];
    [spacer.widthAnchor constraintGreaterThanOrEqualToConstant:12].active = YES;
    [actions addArrangedSubview:spacer];
    NSButton *cancel = [self button:@"取消" action:@selector(closeSettings:)];
    cancel.keyEquivalent = @"\e";
    NSButton *save = [self button:@"保存并使用" action:@selector(saveSettings:)];
    save.keyEquivalent = @"\r";
    [actions addArrangedSubview:cancel];
    [actions addArrangedSubview:save];
    self.settingsActionButtons = @[clearLibrary, clearSettings, cancel, save, addProfile, self.removeProfileButton];
    [content addArrangedSubview:actions];
    [actions.trailingAnchor constraintEqualToAnchor:content.trailingAnchor].active = YES;
    InstallStack(self.settingsWindow.contentView, content, 24);
    [self loadSettingsFields];
    [parent beginSheet:self.settingsWindow completionHandler:nil];
}

- (void)chooseLibraryFolder:(id)sender {
    if (self.clearingLibrary) return;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.directoryURL = self.selectedFolder ?: PDCurrentLibraryFolder();
    panel.prompt = @"选择";
    [panel beginSheetModalForWindow:self.settingsWindow completionHandler:^(NSModalResponse response) {
        if (response != NSModalResponseOK) return;
        NSURL *folder = PDCanonicalFolder(panel.URL);
        self.selectedFolder = [folder.path isEqualToString:PDCurrentLibraryFolder().path] ? nil : folder;
        self.locationField.stringValue = folder.path.stringByAbbreviatingWithTildeInPath;
        self.locationField.toolTip = folder.path;
        self.settingsFeedback.stringValue = @"保存后阅档会重新打开，已有文献和译文会一起迁移。";
        self.settingsFeedback.hidden = !self.selectedFolder;
    }];
}

- (void)loadSettingsFields {
    self.enabledField.state = [self.currentConfig[@"enabled"] isEqual:@YES] ? NSControlStateValueOn : NSControlStateValueOff;
    self.autoField.state = ![self.currentConfig[@"auto_translate"] isEqual:@NO] ? NSControlStateValueOn : NSControlStateValueOff;
    [self toggleTranslation:nil];
    [self reloadProfilePicker];
    [self loadSelectedProfileFields];
}

- (void)reloadProfilePicker {
    NSArray<NSDictionary *> *profiles = PDTranslationProfiles(self.currentConfig);
    NSString *activeID = PDActiveTranslationProfileID(self.currentConfig);
    [self.profilePicker removeAllItems];
    for (NSDictionary *profile in profiles) {
        [self.profilePicker addItemWithTitle:profile[@"name"]];
        NSMenuItem *item = self.profilePicker.lastItem;
        item.representedObject = profile[@"id"];
        if ([profile[@"id"] isEqualToString:activeID]) [self.profilePicker selectItem:item];
    }
    self.removeProfileButton.enabled = !self.clearingLibrary && profiles.count > 1;
}

- (void)loadSelectedProfileFields {
    self.baseField.stringValue = StringValue(self.currentConfig[@"base_url"], @"");
    self.modelField.stringValue = StringValue(self.currentConfig[@"model"], @"");
    self.keyField.stringValue = StringValue(self.currentConfig[@"api_key"], @"");
}

- (void)rememberSelectedProfileFields {
    [self.settingsWindow makeFirstResponder:nil];
    NSMutableDictionary *profile = [PDTranslationProfile(self.currentConfig, PDActiveTranslationProfileID(self.currentConfig)) mutableCopy];
    if (!profile) return;
    profile[@"base_url"] = Trim(self.baseField.stringValue);
    profile[@"model"] = Trim(self.modelField.stringValue);
    profile[@"api_key"] = Trim(self.keyField.stringValue);
    PDUpsertTranslationProfile(self.currentConfig, profile);
}

- (void)selectTranslationProfile:(NSPopUpButton *)sender {
    NSString *profileID = sender.selectedItem.representedObject;
    if (self.clearingLibrary || !profileID.length) return;
    if ([profileID isEqualToString:PDActiveTranslationProfileID(self.currentConfig)]) return;
    [self rememberSelectedProfileFields];
    if (PDActivateTranslationProfile(self.currentConfig, profileID)) [self loadSelectedProfileFields];
    else [self reloadProfilePicker];
}

- (void)addTranslationProfile:(id)sender {
    NSWindow *settings = self.settingsWindow;
    if (!settings || settings.attachedSheet || self.clearingLibrary) return;
    [self rememberSelectedProfileFields];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"新增翻译方案";
    NSTextField *nameField = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 250, 24)];
    nameField.placeholderString = @"方案名称";
    [nameField setAccessibilityLabel:@"方案名称"];
    alert.accessoryView = nameField;
    [alert addButtonWithTitle:@"添加"];
    [alert addButtonWithTitle:@"取消"].keyEquivalent = @"\e";
    [alert.window setInitialFirstResponder:nameField];
    [alert beginSheetModalForWindow:settings completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn || self.settingsWindow != settings) return;
        NSString *name = Trim(nameField.stringValue);
        if (!name.length || name.length > 48 ||
            [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
            [self showSettingError:@"请输入 1 到 48 个字符的方案名称。"];
            return;
        }
        for (NSDictionary *profile in PDTranslationProfiles(self.currentConfig)) {
            if ([name caseInsensitiveCompare:profile[@"name"]] == NSOrderedSame) {
                [self showSettingError:@"这个方案名称已经存在，请使用另一个名称。"];
                return;
            }
        }
        NSDictionary *profile = PDNewTranslationProfile(name);
        if (!PDUpsertTranslationProfile(self.currentConfig, profile) ||
            !PDActivateTranslationProfile(self.currentConfig, profile[@"id"])) {
            [self showSettingError:@"无法添加翻译方案。"];
            return;
        }
        [self reloadProfilePicker];
        [self loadSelectedProfileFields];
    }];
}

- (void)removeTranslationProfile:(id)sender {
    NSWindow *settings = self.settingsWindow;
    if (!settings || settings.attachedSheet || self.clearingLibrary || PDTranslationProfiles(self.currentConfig).count < 2) return;
    NSString *profileID = PDActiveTranslationProfileID(self.currentConfig);
    NSDictionary *profile = PDTranslationProfile(self.currentConfig, profileID);
    NSAlert *alert = [NSAlert new];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = [NSString stringWithFormat:@"删除「%@」？", profile[@"name"]];
    alert.informativeText = @"保存设置后，会移除这个翻译方案和它的 API Key。";
    NSButton *remove = [alert addButtonWithTitle:@"删除方案"];
    remove.hasDestructiveAction = YES;
    remove.keyEquivalent = @"";
    NSButton *cancel = [alert addButtonWithTitle:@"取消"];
    cancel.keyEquivalent = @"\e";
    alert.window.defaultButtonCell = (NSButtonCell *)cancel.cell;
    [alert beginSheetModalForWindow:settings completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn || self.settingsWindow != settings) return;
        if (PDRemoveTranslationProfile(self.currentConfig, profileID)) {
            [self reloadProfilePicker];
            [self loadSelectedProfileFields];
        }
    }];
}

- (void)toggleTranslation:(id)sender {
    self.autoField.enabled = self.enabledField.state == NSControlStateValueOn;
}

- (void)showSettingError:(NSString *)message {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"无法保存设置";
    alert.informativeText = message;
    [alert addButtonWithTitle:@"好"];
    [alert beginSheetModalForWindow:self.settingsWindow completionHandler:nil];
}

- (void)closeSettings:(id)sender {
    if (self.clearingLibrary) return;
    [self.settingsWindow.sheetParent endSheet:self.settingsWindow];
    [self.settingsWindow orderOut:nil];
    self.keyField.stringValue = @"";
    self.profilePicker = nil;
    self.removeProfileButton = nil;
    self.settingsWindow = nil;
    self.settingsFeedback = nil;
    self.settingsActionButtons = nil;
    self.currentConfig = nil;
}

- (void)resetSettings:(id)sender {
    [self confirmCleanup:@"settings"];
}

- (void)clearLibrary:(id)sender {
    [self confirmCleanup:@"library"];
}

- (void)showCleanupError:(NSString *)message inWindow:(NSWindow *)window {
    NSAlert *alert = [NSAlert new];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = @"无法开始清理";
    alert.informativeText = message;
    [alert addButtonWithTitle:@"好"];
    [alert beginSheetModalForWindow:window completionHandler:nil];
}

- (void)confirmCleanup:(NSString *)mode {
    NSWindow *settings = self.settingsWindow;
    if (!settings || settings.attachedSheet || self.uninstalling || self.clearingLibrary) return;
    if (self.backingUp || self.downloadLocations.count > 0) {
        [self showCleanupError:@"请等备份和下载完成后重试。" inWindow:settings];
        return;
    }
    BOOL clearSettings = [mode isEqualToString:@"settings"];
    NSAlert *alert = [NSAlert new];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = clearSettings ? @"清除所有本机设置？" : @"清空文献库？";
    alert.informativeText = clearSettings ?
        @"阅档将退出，并清除本机的 API Key、翻译配置、远程密码、登录状态、登录启动和窗口偏好。已有文献、译文和备份会保留。" :
        @"文献库里的所有 PDF、译文和标签将被永久删除。你原先上传的文件、另存的译文和备份会保留。";
    NSButton *confirm = [alert addButtonWithTitle:clearSettings ? @"清除设置并退出" : @"清空文献库"];
    confirm.hasDestructiveAction = YES;
    confirm.keyEquivalent = @"";
    NSButton *cancel = [alert addButtonWithTitle:@"取消"];
    cancel.keyEquivalent = @"\e";
    alert.window.defaultButtonCell = (NSButtonCell *)cancel.cell;
    [alert beginSheetModalForWindow:settings completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn && self.settingsWindow == settings) {
            if (clearSettings) [self clearLocalSettingsInWindow:settings];
            else [self startLibraryClearInWindow:settings];
        }
    }];
}

- (void)startLibraryClearInWindow:(NSWindow *)window {
    if (self.uninstalling || self.clearingLibrary) return;
    if (self.backingUp || self.downloadLocations.count > 0) {
        [self showCleanupError:@"请等备份和下载完成后重试。" inWindow:window];
        return;
    }
    self.clearingLibrary = YES;
    for (NSButton *button in self.settingsActionButtons) button.enabled = NO;
    self.profilePicker.enabled = NO;
    self.settingsFeedback.stringValue = @"正在清空文献库…";
    self.settingsFeedback.hidden = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        BOOL success = PDClearLibrary(&error);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.clearingLibrary = NO;
            for (NSButton *button in self.settingsActionButtons) button.enabled = YES;
            self.profilePicker.enabled = YES;
            self.removeProfileButton.enabled = PDTranslationProfiles(self.currentConfig).count > 1;
            if (!success) {
                self.settingsFeedback.hidden = YES;
                [self showCleanupError:error.localizedDescription ?: @"无法清空文献库。" inWindow:window];
                return;
            }
            [self.libraryWebView loadRequest:[NSURLRequest requestWithURL:self.libraryURL]];
            self.settingsFeedback.stringValue = @"文献库已清空。";
        });
    });
}

- (void)clearLocalSettingsInWindow:(NSWindow *)window {
    if (self.uninstalling || self.clearingLibrary) return;
    if (self.backingUp || self.downloadLocations.count > 0) {
        [self showCleanupError:@"请等备份和下载完成后重试。" inWindow:window];
        return;
    }
    NSURL *data = PDDataDirectory().URLByStandardizingPath;
    NSString *defaultPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Paperdesk"];
    if (![data.path isEqualToString:defaultPath.stringByStandardizingPath]) {
        [self showCleanupError:@"清理入口适用于阅档的默认资料目录。" inWindow:window];
        return;
    }
    NSBundle *bundle = NSBundle.mainBundle;
    NSURL *helper = [bundle URLForResource:@"uninstall" withExtension:nil];
    if (!helper || ![NSFileManager.defaultManager isExecutableFileAtPath:helper.path]) {
        [self showCleanupError:@"找不到清理程序。请重新安装阅档后再试。" inWindow:window];
        return;
    }
    SMAppService *service = SMAppService.mainAppService;
    SMAppServiceStatus status = service.status;
    if ((status == SMAppServiceStatusEnabled || status == SMAppServiceStatusRequiresApproval) &&
        ![service unregisterAndReturnError:NULL]) {
        [self showCleanupError:@"无法移除登录启动项。请在系统设置的「登录项」中移除阅档后重试。" inWindow:window];
        return;
    }
    [self updateLogin];
    NSTask *task = [NSTask new];
    task.executableURL = helper;
    task.arguments = @[@"--app", bundle.bundleURL.URLByStandardizingPath.path, @"--data", data.path,
                       @"--pid", @(NSProcessInfo.processInfo.processIdentifier).stringValue, @"--cleanup", @"settings"];
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        NSString *message = error.localizedDescription ?: @"无法启动清理程序。";
        if (status == SMAppServiceStatusEnabled &&
            (![service registerAndReturnError:NULL] || service.status != SMAppServiceStatusEnabled)) {
            message = [message stringByAppendingString:@" 可在阅档菜单重新开启登录启动。"];
        }
        [self updateLogin];
        [self showCleanupError:message inWindow:window];
        return;
    }
    self.uninstalling = YES;
    [NSApp terminate:nil];
}

- (void)saveSettings:(id)sender {
    if (self.clearingLibrary) return;
    if (self.selectedFolder && (self.backingUp || self.downloadLocations.count)) {
        [self showSettingError:@"请等备份和下载完成后再迁移。"];
        return;
    }
    [self.settingsWindow makeFirstResponder:nil];
    BOOL enabled = self.enabledField.state == NSControlStateValueOn;
    NSString *base = Trim(self.baseField.stringValue);
    NSString *model = Trim(self.modelField.stringValue);
    NSString *key = Trim(self.keyField.stringValue);
    if (base.length == 0) base = @"https://api.deepseek.com";
    if (model.length == 0) model = @"deepseek-flash";
    NSURLComponents *address = [NSURLComponents componentsWithString:base];
    NSString *host = address.host.lowercaseString;
    NSString *scheme = address.scheme.lowercaseString;
    BOOL local = [@[@"127.0.0.1", @"localhost", @"::1", @"[::1]"] containsObject:host ?: @""];
    if (enabled && (!host.length || !address.URL || address.user || address.password || address.query || address.fragment ||
                    (![scheme isEqualToString:@"https"] && !(local && [scheme isEqualToString:@"http"])))) {
        [self showSettingError:@"请填写有效的 HTTPS 服务地址。本机 API 可以使用 http://127.0.0.1。"];
        return;
    }
    if (enabled && !local && !key.length) {
        [self showSettingError:@"请填写 API Key。"];
        return;
    }
    if (enabled && key.length && [key rangeOfString:@"^[!-~]+$" options:NSRegularExpressionSearch].location == NSNotFound) {
        [self showSettingError:@"请检查 API Key 是否含有空格、换行或无效字符。"];
        return;
    }
    if (enabled && [base rangeOfString:@"/chat/completions"].location != NSNotFound) {
        [self showSettingError:@"API 地址请填到服务根地址。"];
        return;
    }
    NSMutableDictionary *config = [self.currentConfig mutableCopy];
    config[@"enabled"] = @(enabled);
    config[@"auto_translate"] = @(self.autoField.state == NSControlStateValueOn);
    config[@"target_language"] = PDTranslationTargetLanguage;
    NSMutableDictionary *profile = [PDTranslationProfile(config, PDActiveTranslationProfileID(config)) mutableCopy];
    if (!profile) {
        [self showSettingError:@"请选择一个翻译方案。"];
        return;
    }
    profile[@"base_url"] = base;
    profile[@"model"] = model;
    profile[@"api_key"] = key;
    NSMutableDictionary *extra = [profile[@"extra_body"] mutableCopy] ?: [NSMutableDictionary new];
    NSDictionary *defaultThinking = @{@"type": @"disabled"};
    if ([host isEqualToString:@"api.deepseek.com"] && !extra[@"thinking"]) extra[@"thinking"] = defaultThinking;
    if (![host isEqualToString:@"api.deepseek.com"] && [extra[@"thinking"] isEqual:defaultThinking]) [extra removeObjectForKey:@"thinking"];
    profile[@"extra_body"] = extra;
    if (!PDUpsertTranslationProfile(config, profile)) {
        [self showSettingError:@"无法保存当前翻译方案。"];
        return;
    }
    NSError *error = nil;
    if (![self writeConfig:config error:&error]) {
        [self showSettingError:error.localizedDescription ?: @"资料目录无法写入。"];
        return;
    }
    if (enabled && self.running) {
        sqlite3 *db = PDOpenDatabase(nil);
        if (db) {
            PDExecute(db, @"UPDATE papers SET title_retry_at=0 WHERE title_zh='' AND title_retry_at>0", @[], nil);
            sqlite3_close(db);
        }
    }
    if (self.selectedFolder) {
        const char *app = NSBundle.mainBundle.executableURL.fileSystemRepresentation;
        execl(app, app, "--move-library", self.selectedFolder.fileSystemRepresentation, (char *)NULL);
        [self showSettingError:@"无法重新打开阅档，文献库仍在原位置。"];
        return;
    }
    [self closeSettings:nil];
    [self message:@"设置已保存。"];
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc > 1 && strcmp(argv[1], "--server-only") == 0) {
            NSError *error = nil;
            if (!PDStartServer(&error)) {
                fprintf(stderr, "%s\n", error.localizedDescription.UTF8String ?: "Server failed to start.");
                return 1;
            }
            printf("Paperdesk server ready\n");
            fflush(stdout);
            dispatch_main();
        }
        NSApplication *app = NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        __attribute__((objc_precise_lifetime)) PaperdeskController *controller = [PaperdeskController new];
        app.delegate = controller;
        [app run];
    }
    return 0;
}
