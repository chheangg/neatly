// Capture helper: makes one private copy of the app draw as if focused, in a set size and appearance, and types into it.
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
static BOOL yes(id s, SEL c){ return YES; }
static void force(Class k, NSString *n){ SEL s=NSSelectorFromString(n); Method m=class_getInstanceMethod(k,s); if(m) class_replaceMethod(k,s,(IMP)yes,method_getTypeEncoding(m)); }
static NSWindow *win(void){ for(NSWindow *w in NSApp.windows) if([w.title isEqual:@"Neatly"]&&w.frame.size.height>200) return w; return nil; }
static void key(NSString *ch, unsigned short code, NSEventModifierFlags f){
  NSWindow *w=win(); NSEvent *e=[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:f timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:w.windowNumber context:nil characters:ch charactersIgnoringModifiers:ch isARepeat:NO keyCode:code];
  if(f&NSEventModifierFlagCommand){ if(![w performKeyEquivalent:e]) [NSApp.mainMenu performKeyEquivalent:e]; } else [w sendEvent:e]; }
__attribute__((constructor)) static void go(void){
  for(NSString *n in @[@"isKeyWindow",@"isMainWindow",@"_hasActiveAppearance",@"hasKeyAppearance",@"_hasKeyAppearance",@"hasMainAppearance",@"_hasMainAppearance",@"_hasActiveControls"]) force(NSWindow.class,n);
  force(NSApplication.class,@"isActive");
  NSDictionary *env=NSProcessInfo.processInfo.environment;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,1500*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
    NSApp.appearance=[NSAppearance appearanceNamed:[env[@"CAP_LOOK"] isEqual:@"dark"]?NSAppearanceNameDarkAqua:NSAppearanceNameAqua];
    NSArray *z=[env[@"CAP_SIZE"]?:@"1000x680" componentsSeparatedByString:@"x"]; NSWindow *w=win();
    [w setFrame:NSMakeRect(60,120,[z[0] doubleValue],[z[1] doubleValue]) display:YES];
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidBecomeKeyNotification object:w];
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidBecomeMainNotification object:w];
    [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidBecomeActiveNotification object:NSApp];
    NSString *say=env[@"CAP_SAY"]; if(!say) return;
    double start=[env[@"CAP_DELAY"]?:@"0.5" doubleValue], rate=[env[@"CAP_RATE"]?:@"0.01" doubleValue];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(start*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ key(@"t",17,NSEventModifierFlagCommand);
      for(NSUInteger i=0;i<say.length;i++) dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)((1.0+i*rate)*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        id r=win().firstResponder; if([r respondsToSelector:@selector(insertText:replacementRange:)]) [r insertText:[say substringWithRange:NSMakeRange(i,1)] replacementRange:NSMakeRange(NSNotFound,0)]; });
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)((1.5+say.length*rate)*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ key(@"\r",36,0); }); });
  });
}
