// AppKit lifecycle seam: hidden disposable windows, no app state, activation,
// permissions, system input, status-item installation, or compiled app required.
// The Python caller supplies the production delegate's animation setting.
ObjC.import('Cocoa');
function run(argv) {
    var app = $.NSApplication.sharedApplication;
    app.setActivationPolicy(2); // prohibited: never activate this fixture
    var owner = $.NSWindow.alloc.initWithContentRectStyleMaskBackingDefer(
        $.NSMakeRect(100,100,200,100), 0, 2, false);
    owner.alphaValue = 0;
    owner.orderFront(null);
    var popover = $.NSPopover.alloc.init;
    popover.behavior = 1; // transient, as in production
    popover.animates = argv[0] === 'true';
    var controller = $.NSViewController.alloc.init;
    controller.view = $.NSView.alloc.initWithFrame($.NSMakeRect(0,0,180,80));
    popover.contentViewController = controller;
    popover.contentSize = $.NSMakeSize(180,80);
    var rows = [];
    try {
        for (var i=0; i<12; i++) {
            var before = popover.shown;
            // The production status-item action's un-debounced toggle path.
            if (before) popover.performClose(null);
            else {
                popover.showRelativeToRectOfViewPreferredEdge(
                    $.NSMakeRect(80,80,20,20), owner.contentView, 1);
                controller.view.window.alphaValue = 0;
            }
            $.NSRunLoop.mainRunLoop.runUntilDate(
                $.NSDate.dateWithTimeIntervalSinceNow(Number(argv[1])));
            rows.push({click:i+1, before:before, shown:popover.shown,
                       expected:(i%2 === 0)});
        }
    } finally {
        popover.animates = false;
        popover.close;
        owner.orderOut(null);
    }
    return JSON.stringify(rows);
}
