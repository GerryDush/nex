//! Native music components on macOS: NSH native components hosting the
//! SwiftUI views in `swift/NexMusic.swift` (the unified title bar and the
//! library sidebar). Props travel as JSON to Swift, and Swift reports user
//! actions back through `ComponentContext::emit`.

use std::ffi::{c_char, c_void, CStr, CString};
use std::rc::Rc;

use nsh_core::JsonValue;
use nsh_platform_macos::objc2::rc::Retained;
use nsh_platform_macos::objc2_app_kit::NSView;
use nsh_platform_macos::{ComponentContext, ComponentFactory, Components, NativeComponent};
use serde_json::{Map, Value};

type EmitFn = extern "C" fn(*mut c_void, *const c_char, *const c_char);
type UpdateFn = unsafe extern "C" fn(*mut c_void, *const c_char);

unsafe extern "C" {
    fn nex_music_titlebar_new(ctx: *mut c_void, emit: EmitFn) -> *mut c_void;
    fn nex_music_titlebar_update(view: *mut c_void, json: *const c_char);
    fn nex_music_sidebar_new(ctx: *mut c_void, emit: EmitFn) -> *mut c_void;
    fn nex_music_sidebar_update(view: *mut c_void, json: *const c_char);
    fn nex_music_content_new(ctx: *mut c_void, emit: EmitFn) -> *mut c_void;
    fn nex_music_content_update(view: *mut c_void, json: *const c_char);
    fn nex_music_nowplaying_new(ctx: *mut c_void, emit: EmitFn) -> *mut c_void;
    fn nex_music_nowplaying_update(view: *mut c_void, json: *const c_char);
    fn nex_music_search_new(ctx: *mut c_void, emit: EmitFn) -> *mut c_void;
    fn nex_music_search_update(view: *mut c_void, json: *const c_char);
}

extern "C" fn emit_event(ctx: *mut c_void, name: *const c_char, json: *const c_char) {
    if ctx.is_null() || name.is_null() {
        return;
    }
    // SAFETY: the pointer is the boxed ComponentContext the component owns
    // and frees only after its view is released (see SwiftComponent's field
    // order).
    let context = unsafe { &*(ctx as *const ComponentContext) };
    let name = unsafe { CStr::from_ptr(name) }.to_string_lossy().into_owned();
    let data = if json.is_null() {
        Value::Null
    } else {
        let text = unsafe { CStr::from_ptr(json) }.to_string_lossy();
        serde_json::from_str(&text).unwrap_or(Value::Null)
    };
    context.emit(&name, data);
}

#[derive(Clone, Copy)]
enum Kind {
    TitleBar,
    Sidebar,
    Content,
    NowPlaying,
    Search,
}

struct SwiftComponent {
    /// Dropped before `ctx`, so Swift stops calling back before the context
    /// is freed.
    view: Retained<NSView>,
    update: UpdateFn,
    props: Map<String, Value>,
    ctx: Box<ComponentContext>,
}

impl NativeComponent for SwiftComponent {
    fn view(&self) -> Retained<NSView> {
        self.view.clone()
    }

    fn set_prop(&mut self, name: &str, value: Option<&JsonValue>) {
        match value {
            Some(value) => {
                self.props.insert(name.to_owned(), value.clone());
            }
            None => {
                self.props.remove(name);
            }
        }
        let text = Value::Object(self.props.clone()).to_string();
        if let Ok(cstring) = CString::new(text) {
            let view = (Retained::as_ptr(&self.view) as *mut NSView).cast::<c_void>();
            // SAFETY: the view is the NSHostingView Swift made, alive while
            // this component lives.
            unsafe { (self.update)(view, cstring.as_ptr()) };
        }
    }
}

fn make(kind: Kind, context: ComponentContext) -> Box<dyn NativeComponent> {
    let ctx = Box::new(context);
    let ctx_ptr = (Box::as_ref(&ctx) as *const ComponentContext).cast_mut().cast::<c_void>();
    let (raw, update) = match kind {
        Kind::TitleBar => (unsafe { nex_music_titlebar_new(ctx_ptr, emit_event) }, nex_music_titlebar_update as UpdateFn),
        Kind::Sidebar => (unsafe { nex_music_sidebar_new(ctx_ptr, emit_event) }, nex_music_sidebar_update as UpdateFn),
        Kind::Content => (unsafe { nex_music_content_new(ctx_ptr, emit_event) }, nex_music_content_update as UpdateFn),
        Kind::NowPlaying => (unsafe { nex_music_nowplaying_new(ctx_ptr, emit_event) }, nex_music_nowplaying_update as UpdateFn),
        Kind::Search => (unsafe { nex_music_search_new(ctx_ptr, emit_event) }, nex_music_search_update as UpdateFn),
    };
    // SAFETY: Swift returns a retained NSHostingView (an NSView).
    let view = unsafe { Retained::<NSView>::from_raw(raw.cast::<NSView>()) }.expect("a SwiftUI hosting view");
    Box::new(SwiftComponent {
        view,
        update,
        props: Map::new(),
        ctx,
    })
}

/// Registers the app's SwiftUI-backed music components with NSH.
pub fn register(components: &Components) {
    let titlebar: ComponentFactory = Rc::new(|ctx| make(Kind::TitleBar, ctx));
    components.register("nex/music-titlebar", titlebar);
    let sidebar: ComponentFactory = Rc::new(|ctx| make(Kind::Sidebar, ctx));
    components.register("nex/music-sidebar", sidebar);
    let content: ComponentFactory = Rc::new(|ctx| make(Kind::Content, ctx));
    components.register("nex/music-content", content);
    let nowplaying: ComponentFactory = Rc::new(|ctx| make(Kind::NowPlaying, ctx));
    components.register("nex/music-nowplaying", nowplaying);
    let search: ComponentFactory = Rc::new(|ctx| make(Kind::Search, ctx));
    components.register("nex/music-search", search);
}
