//! The system's side of an iOS app: its delegates, and its scenes. With
//! `UIApplicationSupportsMultipleScenes` (`ios.Options.multiple_windows`) an
//! iPad gives an app several windows beside each other. The first scene shows
//! the app's stack of windows (`App.arrange`), as a phone does. Every other shows
//! one window, made with `.own_scene = true`: by the app, or for the system's
//! New Window through `App.onNewWindow`. Where there's one scene to a screen, a
//! window asking for its own goes on the stack like any other.
const std = @import("std");
const objc = @import("../objc.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;

fn sharedApplication() objc.Object {
    return objc.msg(objc.Object, objc.class("UIApplication"), "sharedApplication", .{});
}

/// A window made with `.own_scene`, asking the system for its scene. False where
/// the device (a phone) or the bundle doesn't have them.
pub fn request(app: *App, w: *Window) bool {
    if (objc.msg(objc.BOOL, sharedApplication(), "supportsMultipleScenes", .{}) != objc.YES) return false;
    app.pending_scenes.append(app.gpa, w) catch return false;
    if (app.answering_scene) return true;
    objc.msg(void, sharedApplication(), "requestSceneSessionActivation:userActivity:options:errorHandler:", .{ @as(?objc.Object, null), @as(?objc.Object, null), @as(?objc.Object, null), @as(?*anyopaque, null) });
    return true;
}

/// A scene with no window asked for it: the system's New Window, or one restored.
fn connectOwn(app: *App, scene: objc.Object) void {
    if (app.pending_scenes.items.len == 0) if (app.on_new_window) |cb| {
        app.answering_scene = true;
        cb.func(cb.ctx, app);
        app.answering_scene = false;
    };
    if (app.pending_scenes.items.len == 0) return destroy(scene);
    const w = app.pending_scenes.orderedRemove(0);
    w.realize();
    const vc = w.controller orelse return destroy(scene);
    const win = objc.msg(objc.Object, objc.alloc("UIWindow"), "initWithWindowScene:", .{scene});
    w.scene_window = win;
    w.shown = true;
    objc.msg(void, scene, "setTitle:", .{objc.nsString(std.mem.sliceTo(&w.title, 0))});
    objc.msg(void, win, "setRootViewController:", .{vc});
    objc.msg(void, win, "makeKeyAndVisible", .{});
}

fn destroy(scene: objc.Object) void {
    objc.msg(void, sharedApplication(), "requestSceneSessionDestruction:options:errorHandler:", .{ objc.msg(objc.Object, scene, "session", .{}), @as(?objc.Object, null), @as(?*anyopaque, null) });
}

fn release(w: *Window) void {
    const win = w.scene_window orelse return;
    w.scene_window = null;
    objc.msg(void, win, "setRootViewController:", .{@as(?objc.Object, null)});
    objc.release(win);
}

/// The app closed a window with a scene of its own: the scene goes too.
pub fn closeOwn(w: *Window) void {
    const win = w.scene_window orelse return;
    if (objc.msg(?objc.Object, win, "windowScene", .{})) |scene| {
        if (w.app.last_scene == scene) w.app.last_scene = null;
        destroy(scene);
    }
    release(w);
    // The app's own button closed it: the person stays in the app, not on the
    // Home screen, which is where a full-screen iPad goes otherwise.
    if (w.app.uiwindow) |main| if (objc.msg(?objc.Object, main, "windowScene", .{})) |scene| activateScene(scene);
}

fn liveSceneWindow(w: *const Window) ?objc.Object {
    if (!w.own_scene or w.closed) return null;
    return w.scene_window;
}

pub fn ownWindowFor(app: *const App, win: objc.Object) ?*Window {
    for (app.windows.items) |w| {
        if (liveSceneWindow(w) == win) return w;
    }
    return null;
}

fn windowActivation(win: objc.Object) objc.NSInteger {
    const scene = objc.msg(?objc.Object, win, "windowScene", .{}) orelse return 2;
    return objc.msg(objc.NSInteger, scene, "activationState", .{});
}

fn isKey(win: objc.Object) bool {
    return objc.msg(objc.BOOL, win, "isKeyWindow", .{});
}

/// The UIWindow in the active/focused scene for presenting dialogs and `⌘W`.
pub fn activeWindow(app: *const App) ?objc.Object {
    var fallback: ?objc.Object = app.uiwindow;
    for (app.windows.items) |w| {
        const win = liveSceneWindow(w) orelse continue;
        fallback = win;
        if (windowActivation(win) == 0 and isKey(win)) return win;
    }
    if (app.uiwindow) |win| {
        if (windowActivation(win) == 0 and isKey(win)) return win;
    }
    if (app.last_scene) |last| {
        for (app.windows.items) |w| {
            const win = liveSceneWindow(w) orelse continue;
            if (objc.msg(?objc.Object, win, "windowScene", .{}) == last and windowActivation(win) < 2) return win;
        }
        if (app.uiwindow) |win| {
            if (objc.msg(?objc.Object, win, "windowScene", .{}) == last and windowActivation(win) < 2) return win;
        }
    }
    for (app.windows.items) |w| {
        const win = liveSceneWindow(w) orelse continue;
        if (windowActivation(win) == 0) return win;
    }
    if (app.uiwindow) |win| {
        if (windowActivation(win) == 0) return win;
    }
    return app.uiwindow orelse fallback;
}

/// Records `w`'s scene as the most recently interacted scene (touch or key).
pub fn noteActive(w: *Window) void {
    const win = (if (w.own_scene) w.scene_window else w.app.uiwindow) orelse return;
    if (objc.msg(?objc.Object, win, "windowScene", .{})) |scene| w.app.last_scene = scene;
}

fn activateScene(scene: objc.Object) void {
    objc.msg(void, sharedApplication(), "requestSceneSessionActivation:userActivity:options:errorHandler:", .{ objc.msg(objc.Object, scene, "session", .{}), @as(?objc.Object, null), @as(?objc.Object, null), @as(?*anyopaque, null) });
}

/// A window with a scene of its own, again in front.
pub fn activate(w: *Window) void {
    const win = w.scene_window orelse return;
    activateScene(objc.msg(?objc.Object, win, "windowScene", .{}) orelse return);
}

pub fn focused(w: *Window) bool {
    const win = w.scene_window orelse return false;
    const scene = objc.msg(?objc.Object, win, "windowScene", .{}) orelse return false;
    return objc.msg(objc.NSInteger, scene, "activationState", .{}) == 0;
}

pub fn defineClasses() objc.Class {
    _ = objc.defineClass(.{
        .name = "NanoUISceneDelegate",
        .superclass = "UIResponder",
        .protocols = &.{"UIWindowSceneDelegate"},
        .methods = &.{
            .{ .name = "scene:willConnectToSession:options:", .imp = &sceneConnect, .types = "v@:@@@" },
            .{ .name = "scene:openURLContexts:", .imp = &sceneOpenURLs, .types = "v@:@@" },
            .{ .name = "sceneDidBecomeActive:", .imp = &becameActive, .types = "v@:@" },
            .{ .name = "sceneWillEnterForeground:", .imp = &becameActive, .types = "v@:@" },
            .{ .name = "sceneDidEnterBackground:", .imp = &enteredBackground, .types = "v@:@" },
            .{ .name = "sceneDidDisconnect:", .imp = &sceneDisconnect, .types = "v@:@" },
            .{ .name = "window", .imp = &windowGetter, .types = "@@:" },
            .{ .name = "setWindow:", .imp = &windowSetter, .types = "v@:@" },
        },
    });
    return objc.defineClass(.{
        .name = "NanoUIAppDelegate",
        .superclass = "UIResponder",
        .protocols = &.{"UIApplicationDelegate"},
        .methods = &.{
            .{ .name = "application:didFinishLaunchingWithOptions:", .imp = &didFinishLaunching, .types = "B@:@@" },
            .{ .name = "application:configurationForConnectingSceneSession:options:", .imp = &sceneConfiguration, .types = "@@:@@@" },
            .{ .name = "application:openURL:options:", .imp = &openURL, .types = "B@:@@@" },
            .{ .name = "applicationDidBecomeActive:", .imp = &becameActive, .types = "v@:@" },
            .{ .name = "applicationWillEnterForeground:", .imp = &becameActive, .types = "v@:@" },
            .{ .name = "applicationDidEnterBackground:", .imp = &enteredBackground, .types = "v@:@" },
            .{ .name = "window", .imp = &windowGetter, .types = "@@:" },
            .{ .name = "setWindow:", .imp = &windowSetter, .types = "v@:@" },
        },
    });
}

/// Whether Info.plist declares scenes: then the scene delegate shows the app.
fn usesScenes() bool {
    const bundle = objc.msg(objc.Object, objc.class("NSBundle"), "mainBundle", .{});
    return objc.msg(?objc.Object, bundle, "objectForInfoDictionaryKey:", .{objc.nsString("UIApplicationSceneManifest")}) != null;
}

fn didFinishLaunching(_: objc.Object, _: objc.SEL, _: objc.Object, _: ?objc.Object) callconv(.c) objc.BOOL {
    const app = App.shared() orelse return objc.YES;
    if (usesScenes()) return objc.YES;
    const screen = objc.msg(objc.Object, objc.class("UIScreen"), "mainScreen", .{});
    const bounds = objc.msg(objc.CGRect, screen, "bounds", .{});
    const win = objc.msg(objc.Object, objc.alloc("UIWindow"), "initWithFrame:", .{bounds});
    defer objc.release(win);
    app.attach(win);
    return objc.YES;
}

fn sceneConfiguration(_: objc.Object, _: objc.SEL, _: objc.Object, session: objc.Object, _: objc.Object) callconv(.c) objc.Object {
    const role = objc.msg(objc.Object, session, "role", .{});
    const config = objc.msg(objc.Object, objc.class("UISceneConfiguration"), "configurationWithName:sessionRole:", .{ @as(?objc.Object, null), role });
    objc.msg(void, config, "setDelegateClass:", .{objc.class("NanoUISceneDelegate")});
    return config;
}

fn sceneConnect(_: objc.Object, _: objc.SEL, scene: objc.Object, _: objc.Object, options: objc.Object) callconv(.c) void {
    const app = App.shared() orelse return;
    // A link that launched the app comes with its scene: handed over once
    // the scene shows its window.
    defer if (objc.msg(?objc.Object, options, "URLContexts", .{})) |contexts| openContexts(app, contexts);
    // One scene shows the app's stack of windows; others have one window each.
    if (app.uiwindow != null) return connectOwn(app, scene);
    // Connected in the background (a launch for a background task): no
    // frames until it comes forward (UISceneActivationStateBackground).
    if (objc.msg(objc.NSInteger, scene, "activationState", .{}) == 2) app.active = false;
    const win = objc.msg(objc.Object, objc.alloc("UIWindow"), "initWithWindowScene:", .{scene});
    defer objc.release(win);
    app.attach(win);
    if (!app.active) app.setActive(false);
}

fn sceneOpenURLs(_: objc.Object, _: objc.SEL, _: objc.Object, contexts: objc.Object) callconv(.c) void {
    const app = App.shared() orelse return;
    openContexts(app, contexts);
}

/// A scene's `UIOpenURLContext`s (an NSSet), in one call.
fn openContexts(app: *App, contexts: objc.Object) void {
    const all = objc.msg(objc.Object, contexts, "allObjects", .{});
    _ = openUrls(app, objc.msg(objc.Object, all, "valueForKey:", .{objc.nsString("URL")}));
}

/// Without scenes, links come to the app's delegate.
fn openURL(_: objc.Object, _: objc.SEL, _: objc.Object, url: objc.Object, _: ?objc.Object) callconv(.c) objc.BOOL {
    const app = App.shared() orelse return objc.NO;
    const one = objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{url});
    return if (openUrls(app, one)) objc.YES else objc.NO;
}

/// Links that open the app (`Options.on_open_urls`), an NSArray of NSURLs:
/// on the main thread, after the window is attached, borrowed for the call.
/// False when none were handed over, so UIKit is told they were not opened.
fn openUrls(app: *App, urls: objc.Object) bool {
    const f = app.options.on_open_urls orelse return false;
    if (objc.msg(objc.NSUInteger, urls, "count", .{}) == 0) return false;
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    f(app.options.ctx, objc.urlStrings(arena.allocator(), urls) catch return false);
    return true;
}

fn sceneDisconnect(_: objc.Object, _: objc.SEL, scene: objc.Object) callconv(.c) void {
    const app = App.shared() orelse return;
    if (app.last_scene == scene) app.last_scene = null;
    defer if (App.shared() == app and !anyForeground(scene)) app.setActive(false);
    if (app.uiwindow) |win| if (objc.msg(?objc.Object, win, "windowScene", .{}) == scene) return app.detach();
    // The person closed it: its window goes with it, its owner told.
    for (app.windows.items) |w| {
        const own = w.scene_window orelse continue;
        if (objc.msg(?objc.Object, own, "windowScene", .{}) != scene) continue;
        @import("dialog.zig").scene_gone +%= 1;
        release(w);
        return w.close();
    }
}

fn becameActive(_: objc.Object, _: objc.SEL, obj: objc.Object) callconv(.c) void {
    const app = App.shared() orelse return;
    if (objc.msg(objc.BOOL, obj, "isKindOfClass:", .{objc.class("UIWindowScene")})) app.last_scene = obj;
    app.setActive(true);
}

fn enteredBackground(_: objc.Object, _: objc.SEL, obj: objc.Object) callconv(.c) void {
    const app = App.shared() orelse return;
    // One window going to the background isn't the app going there.
    const leaving: ?objc.Object = if (objc.msg(objc.BOOL, obj, "isKindOfClass:", .{objc.class("UIScene")})) obj else null;
    if (!anyForeground(leaving)) app.setActive(false);
}

/// Whether a scene of the app is on screen: UISceneActivationState
/// foregroundActive 0, foregroundInactive 1, background 2.
fn anyForeground(leaving: ?objc.Object) bool {
    const scenes = objc.msg(objc.Object, sharedApplication(), "connectedScenes", .{});
    const all = objc.msg(objc.Object, scenes, "allObjects", .{});
    for (0..objc.msg(objc.NSUInteger, all, "count", .{})) |i| {
        const scene = objc.msg(objc.Object, all, "objectAtIndex:", .{i});
        if (scene == leaving) continue;
        const state = objc.msg(objc.NSInteger, scene, "activationState", .{});
        if (state == 0 or state == 1) return true;
    }
    return false;
}

fn windowGetter(_: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    const app = App.shared() orelse return null;
    return app.uiwindow;
}

fn windowSetter(_: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {}
