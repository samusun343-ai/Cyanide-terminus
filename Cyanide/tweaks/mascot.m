//
//  mascot.m
//  Cyanide
//
//  See mascot.h. SceneKit is not LC_LOAD_DYLIB-linked into SpringBoard
//  (24A446 macho info: QuartzCore + ShellSceneKit only), so it is dlopened
//  in SpringBoard. RealityKit was rejected: AR-oriented, heavier, and its
//  view/entity construction needs more struct-heavy calls than SceneKit's
//  node graph for the same result. glTF is not supported by either
//  framework; convert to .scn/.dae/.obj/.usdz first.
//
//  The overlay is a small UIWindow (mascot-sized, so touches elsewhere pass
//  through naturally) at window level 1600 in the key window's scene: above
//  app scenes, below alerts. It walks by CAKeyframeAnimation on the window
//  layer's position; the character bobs via a CABasicAnimation on the
//  SceneKit root node position. Screen dim pauses rendering
//  (SCNView setPlaying:NO via invocation observer), undim resumes.
//

#import "mascot.h"
#import "remote_objc.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <math.h>
#import <stdio.h>
#import <string.h>

typedef struct { double x, y, z; } MascotVec3;
typedef struct { double x, y, w, h; } MascotRect;

static uint64_t m_assoc_get(uint64_t owner, const char *keyName)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return 0;
    uint64_t value = r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject",
                                  owner, key, 0, 0, 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static void m_assoc_set(uint64_t owner, const char *keyName, uint64_t value)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return;
    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject",
                 owner, key, value, 1, 0, 0, 0, 0);
}

static uint64_t m_app(void)
{
    uint64_t cls = r_class("UIApplication");
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t app = r_msg2_main(cls, "sharedApplication", 0, 0, 0, 0);
    return r_is_objc_ptr(app) ? app : 0;
}

static uint64_t m_state(void)
{
    uint64_t app = m_app();
    return app ? m_assoc_get(app, "cyanideMascotState") : 0;
}

static uint64_t m_dict_get(uint64_t dict, const char *keyName)
{
    if (!r_is_objc_ptr(dict)) return 0;
    uint64_t key = r_nsstr_retained(keyName);
    if (!key) return 0;
    uint64_t value = r_msg2_main(dict, "objectForKey:", key, 0, 0, 0);
    r_msg2_main(key, "release", 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static uint64_t m_new(const char *className)
{
    uint64_t cls = r_class(className);
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t obj = r_msg2_main(cls, "alloc", 0, 0, 0, 0);
    if (!r_is_objc_ptr(obj)) return 0;
    obj = r_msg2_main(obj, "init", 0, 0, 0, 0);
    return r_is_objc_ptr(obj) ? obj : 0;
}

static void m_set_double(uint64_t obj, const char *sel, double value)
{
    r_msg2_main_raw(obj, sel, &value, sizeof(value), NULL, 0, NULL, 0, NULL, 0);
}

static void m_set_vec3(uint64_t obj, const char *sel, double x, double y, double z)
{
    MascotVec3 v = { x, y, z };
    r_msg2_main_raw(obj, sel, &v, sizeof(v), NULL, 0, NULL, 0, NULL, 0);
}

static uint64_t m_color(double r, double g, double b)
{
    uint64_t cls = r_class("UIColor");
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t color = r_msg2_main_raw(cls, "colorWithRed:green:blue:alpha:",
                                     &r, sizeof(r), &g, sizeof(g),
                                     &b, sizeof(b), &(double){1.0}, sizeof(double));
    return r_is_objc_ptr(color) ? color : 0;
}

// SCNNode with a colored primitive geometry.
static uint64_t m_primitive_node(uint64_t geometry, double r, double g, double b,
                                 double x, double y, double z)
{
    if (!r_is_objc_ptr(geometry)) return 0;
    uint64_t materialCls = r_class("SCNMaterial");
    uint64_t material = r_is_objc_ptr(materialCls)
        ? r_msg2_main(materialCls, "material", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(material)) {
        uint64_t diffuse = r_msg2_main(material, "diffuse", 0, 0, 0, 0);
        uint64_t color = m_color(r, g, b);
        if (r_is_objc_ptr(diffuse) && color) {
            r_msg2_main(diffuse, "setContents:", color, 0, 0, 0);
        }
        uint64_t arrayCls = r_class("NSArray");
        uint64_t materials = r_is_objc_ptr(arrayCls)
            ? r_msg2_main(arrayCls, "arrayWithObject:", material, 0, 0, 0) : 0;
        if (r_is_objc_ptr(materials)) {
            r_msg2_main(geometry, "setMaterials:", materials, 0, 0, 0);
        }
    }
    uint64_t nodeCls = r_class("SCNNode");
    uint64_t node = r_is_objc_ptr(nodeCls)
        ? r_msg2_main(nodeCls, "nodeWithGeometry:", geometry, 0, 0, 0) : 0;
    if (r_is_objc_ptr(node)) m_set_vec3(node, "setPosition:", x, y, z);
    return r_is_objc_ptr(node) ? node : 0;
}

static uint64_t m_sphere(double radius)
{
    uint64_t cls = r_class("SCNSphere");
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t geo = r_msg2_main_raw(cls, "sphereWithRadius:",
                                   &radius, sizeof(radius), NULL, 0, NULL, 0, NULL, 0);
    return r_is_objc_ptr(geo) ? geo : 0;
}

static uint64_t m_cone(double top, double bottom, double height)
{
    uint64_t cls = r_class("SCNCone");
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t geo = r_msg2_main_raw(cls, "coneWithTopRadius:bottomRadius:height:",
                                   &top, sizeof(top), &bottom, sizeof(bottom),
                                   &height, sizeof(height), NULL, 0);
    return r_is_objc_ptr(geo) ? geo : 0;
}

static uint64_t m_cylinder(double radius, double height)
{
    uint64_t cls = r_class("SCNCylinder");
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t geo = r_msg2_main_raw(cls, "cylinderWithRadius:height:",
                                   &radius, sizeof(radius), &height, sizeof(height),
                                   NULL, 0, NULL, 0);
    return r_is_objc_ptr(geo) ? geo : 0;
}

// Original mascot from primitives: round teal body, cream belly, cone ears,
// bead eyes, cylinder tail. No third-party assets.
static uint64_t m_build_default_mascot(void)
{
    uint64_t nodeCls = r_class("SCNNode");
    uint64_t root = r_is_objc_ptr(nodeCls) ? r_msg2_main(nodeCls, "node", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(root)) return 0;
    struct { uint64_t geo; double r, g, b, x, y, z; } parts[] = {
        { m_sphere(0.42),   0.16, 0.72, 0.66,  0,     0,     0    }, // body
        { m_sphere(0.30),   0.98, 0.93, 0.82,  0,    -0.10,  0.20 }, // belly
        { m_cone(0, 0.13, 0.34), 0.16, 0.72, 0.66, -0.26, 0.44, 0   }, // ear L
        { m_cone(0, 0.13, 0.34), 0.16, 0.72, 0.66,  0.26, 0.44, 0   }, // ear R
        { m_sphere(0.055),  0.08, 0.08, 0.10, -0.15,  0.10,  0.39 }, // eye L
        { m_sphere(0.055),  0.08, 0.08, 0.10,  0.15,  0.10,  0.39 }, // eye R
        { m_sphere(0.045),  0.96, 0.55, 0.60,  0,     0.00,  0.42 }, // nose
        { m_cylinder(0.07, 0.5), 0.16, 0.72, 0.66, 0.42, -0.28, -0.1 }, // tail
        { m_sphere(0.11),   0.98, 0.93, 0.82, -0.22, -0.42,  0.15 }, // foot L
        { m_sphere(0.11),   0.98, 0.93, 0.82,  0.22, -0.42,  0.15 }, // foot R
    };
    for (size_t i = 0; i < sizeof(parts) / sizeof(parts[0]); i++) {
        uint64_t node = m_primitive_node(parts[i].geo, parts[i].r, parts[i].g, parts[i].b,
                                         parts[i].x, parts[i].y, parts[i].z);
        if (node) r_msg2_main(root, "addChildNode:", node, 0, 0, 0);
    }
    return root;
}

static bool m_load_scenekit(void)
{
    if (r_is_objc_ptr(r_class("SCNView"))) return true;
    uint64_t path = r_alloc_str("/System/Library/Frameworks/SceneKit.framework/SceneKit");
    if (!path) return false;
    uint64_t handle = r_dlsym_call(R_TIMEOUT, "dlopen", path, 1 /* RTLD_LAZY */, 0, 0, 0, 0, 0, 0);
    printf("[MASCOT] dlopen SceneKit handle=0x%llx\n", (unsigned long long)handle);
    return r_is_objc_ptr(r_class("SCNView"));
}

static uint64_t m_invocation(uint64_t target, const char *selName,
                             const void *arg, size_t argSize)
{
    uint64_t sig = r_msg2_main(target, "methodSignatureForSelector:", r_sel(selName), 0, 0, 0);
    if (!r_is_objc_ptr(sig)) return 0;
    uint64_t cls = r_class("NSInvocation");
    uint64_t inv = r_is_objc_ptr(cls)
        ? r_msg2_main(cls, "invocationWithMethodSignature:", sig, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(inv)) return 0;
    r_msg2_main(inv, "setTarget:", target, 0, 0, 0);
    r_msg2_main(inv, "setSelector:", r_sel(selName), 0, 0, 0);
    if (arg && argSize) {
        uint64_t buf = r_alloc_str("12345678");
        if (!buf) return 0;
        remote_write(buf, arg, argSize);
        r_msg2_main(inv, "setArgument:atIndex:", buf, 2, 0, 0);
    }
    r_msg2_main(inv, "retainArguments", 0, 0, 0, 0);
    return inv;
}

static uint64_t m_observe(uint64_t invocation, const char *name, uint64_t observers)
{
    uint64_t centerCls = r_class("NSNotificationCenter");
    uint64_t center = r_is_objc_ptr(centerCls)
        ? r_msg2_main(centerCls, "defaultCenter", 0, 0, 0, 0) : 0;
    uint64_t nameObj = r_nsstr_retained(name);
    if (!r_is_objc_ptr(center) || !nameObj || !r_is_objc_ptr(invocation)) return 0;
    uint64_t invokeSel = r_sel("invoke");
    r_msg2_main(center, "addObserver:selector:name:object:",
                invocation, invokeSel, nameObj, 0);
    r_msg2_main(nameObj, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(observers)) r_msg2_main(observers, "addObject:", invocation, 0, 0, 0);
    return invocation;
}

bool mascot_stop_in_session(void)
{
    uint64_t state = m_state();
    if (!r_is_objc_ptr(state)) {
        printf("[MASCOT] stop: no active state\n");
        return true;
    }
    uint64_t centerCls = r_class("NSNotificationCenter");
    uint64_t center = r_is_objc_ptr(centerCls)
        ? r_msg2_main(centerCls, "defaultCenter", 0, 0, 0, 0) : 0;
    uint64_t observers = m_dict_get(state, "observers");
    if (r_is_objc_ptr(center) && r_is_objc_ptr(observers)) {
        uint64_t count = r_msg2_main(observers, "count", 0, 0, 0, 0);
        for (uint64_t i = 0; i < count && i < 16; i++) {
            uint64_t inv = r_msg2_main(observers, "objectAtIndex:", i, 0, 0, 0);
            if (r_is_objc_ptr(inv)) r_msg2_main(center, "removeObserver:", inv, 0, 0, 0);
        }
    }
    uint64_t view = m_dict_get(state, "view");
    if (r_is_objc_ptr(view)) {
        uint64_t no = 0;
        r_msg2_main_raw(view, "setPlaying:", &no, 1, NULL, 0, NULL, 0, NULL, 0);
    }
    uint64_t window = m_dict_get(state, "window");
    if (r_is_objc_ptr(window)) {
        uint64_t yes = 1;
        r_msg2_main_raw(window, "setHidden:", &yes, 1, NULL, 0, NULL, 0, NULL, 0);
        uint64_t layer = r_msg2_main(window, "layer", 0, 0, 0, 0);
        if (r_is_objc_ptr(layer)) r_msg2_main(layer, "removeAllAnimations", 0, 0, 0, 0);
    }
    uint64_t app = m_app();
    if (app) m_assoc_set(app, "cyanideMascotState", 0);
    printf("[MASCOT] stopped\n");
    return true;
}

void mascot_forget_remote_state(void) {}

bool mascot_apply_in_session(MascotConfig config)
{
    if (!m_load_scenekit()) {
        log_user("[MASCOT] SceneKit unavailable in SpringBoard.\n");
        return false;
    }
    mascot_stop_in_session();

    double size = config.size >= 32 ? fmin(config.size, 320) : 96;
    double speed = config.speed > 0 ? fmin(config.speed, 4) : 1;
    double bottomInset = fmax(0, fmin(config.bottomInset, 400));

    uint64_t app = m_app();
    uint64_t keyWindow = r_is_objc_ptr(app) ? r_msg2_main(app, "keyWindow", 0, 0, 0, 0) : 0;
    MascotRect screen = { 0, 0, 393, 852 };
    uint64_t screenCls = r_class("UIScreen");
    uint64_t mainScreen = r_is_objc_ptr(screenCls)
        ? r_msg2_main(screenCls, "mainScreen", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(mainScreen)) {
        r_msg2_main_struct_ret(mainScreen, "bounds", &screen, sizeof(screen),
                               NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    }
    double startX = screen.w - size - 12;
    double startY = screen.h - size - bottomInset;
    MascotRect frame = { startX, startY, size, size };

    // Scene + mascot node (user model or built-in primitives).
    uint64_t sceneCls = r_class("SCNScene");
    uint64_t scene = 0;
    bool userModel = false;
    if (config.modelPath.length && r_is_objc_ptr(sceneCls)) {
        uint64_t pathObj = r_nsstr_retained(config.modelPath.UTF8String);
        uint64_t urlCls = r_class("NSURL");
        uint64_t url = (pathObj && r_is_objc_ptr(urlCls))
            ? r_msg2_main(urlCls, "fileURLWithPath:", pathObj, 0, 0, 0) : 0;
        if (r_is_objc_ptr(url)) {
            scene = r_msg2_main(sceneCls, "sceneWithURL:options:error:", url, 0, 0, 0);
            userModel = r_is_objc_ptr(scene);
        }
        if (pathObj) r_msg2_main(pathObj, "release", 0, 0, 0, 0);
        printf("[MASCOT] user model %s loaded=%d\n",
               config.modelPath.lastPathComponent.UTF8String, userModel);
    }
    if (!r_is_objc_ptr(scene)) {
        scene = r_is_objc_ptr(sceneCls) ? r_msg2_main(sceneCls, "scene", 0, 0, 0, 0) : 0;
        userModel = false;
    }
    if (!r_is_objc_ptr(scene)) return false;
    uint64_t rootNode = r_msg2_main(scene, "rootNode", 0, 0, 0, 0);
    if (!r_is_objc_ptr(rootNode)) return false;

    uint64_t mascotNode = 0;
    if (!userModel) {
        mascotNode = m_build_default_mascot();
        if (!r_is_objc_ptr(mascotNode)) return false;
        r_msg2_main(rootNode, "addChildNode:", mascotNode, 0, 0, 0);
    } else {
        mascotNode = rootNode;
    }

    // Camera + lights (user models may bring their own; extra ones are fine).
    uint64_t nodeCls = r_class("SCNNode");
    uint64_t cameraCls = r_class("SCNCamera");
    uint64_t camera = r_is_objc_ptr(cameraCls) ? r_msg2_main(cameraCls, "camera", 0, 0, 0, 0) : 0;
    uint64_t cameraNode = r_is_objc_ptr(nodeCls) ? r_msg2_main(nodeCls, "node", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(camera) && r_is_objc_ptr(cameraNode)) {
        r_msg2_main(cameraNode, "setCamera:", camera, 0, 0, 0);
        m_set_vec3(cameraNode, "setPosition:", 0, 0.1, userModel ? 4.0 : 2.6);
        r_msg2_main(rootNode, "addChildNode:", cameraNode, 0, 0, 0);
    }
    uint64_t lightCls = r_class("SCNLight");
    uint64_t light = r_is_objc_ptr(lightCls) ? r_msg2_main(lightCls, "light", 0, 0, 0, 0) : 0;
    uint64_t lightNode = r_is_objc_ptr(nodeCls) ? r_msg2_main(nodeCls, "node", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(light) && r_is_objc_ptr(lightNode)) {
        uint64_t typeName = r_nsstr_retained("omni");
        if (typeName) {
            r_msg2_main(light, "setType:", typeName, 0, 0, 0);
            r_msg2_main(typeName, "release", 0, 0, 0, 0);
        }
        r_msg2_main(lightNode, "setLight:", light, 0, 0, 0);
        m_set_vec3(lightNode, "setPosition:", 1.5, 2, 3);
        r_msg2_main(rootNode, "addChildNode:", lightNode, 0, 0, 0);
    }
    uint64_t ambient = r_is_objc_ptr(lightCls) ? r_msg2_main(lightCls, "light", 0, 0, 0, 0) : 0;
    uint64_t ambientNode = r_is_objc_ptr(nodeCls) ? r_msg2_main(nodeCls, "node", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(ambient) && r_is_objc_ptr(ambientNode)) {
        uint64_t typeName = r_nsstr_retained("ambient");
        if (typeName) {
            r_msg2_main(ambient, "setType:", typeName, 0, 0, 0);
            r_msg2_main(typeName, "release", 0, 0, 0, 0);
        }
        uint64_t gray = m_color(0.55, 0.55, 0.55);
        if (gray) r_msg2_main(ambient, "setColor:", gray, 0, 0, 0);
        r_msg2_main(ambientNode, "setLight:", ambient, 0, 0, 0);
        r_msg2_main(rootNode, "addChildNode:", ambientNode, 0, 0, 0);
    }

    // Bob animation on the mascot node (SceneKit plays it in SpringBoard).
    uint64_t animCls = r_class("CABasicAnimation");
    uint64_t keyPath = r_nsstr_retained("position.y");
    uint64_t bob = (r_is_objc_ptr(animCls) && keyPath)
        ? r_msg2_main(animCls, "animationWithKeyPath:", keyPath, 0, 0, 0) : 0;
    if (keyPath) r_msg2_main(keyPath, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(bob)) {
        uint64_t numCls = r_class("NSNumber");
        double from = 0, to = 0.08;
        uint64_t fromObj = r_is_objc_ptr(numCls)
            ? r_msg2_main_raw(numCls, "numberWithDouble:", &from, sizeof(from), NULL, 0, NULL, 0, NULL, 0) : 0;
        uint64_t toObj = r_is_objc_ptr(numCls)
            ? r_msg2_main_raw(numCls, "numberWithDouble:", &to, sizeof(to), NULL, 0, NULL, 0, NULL, 0) : 0;
        if (r_is_objc_ptr(fromObj)) r_msg2_main(bob, "setFromValue:", fromObj, 0, 0, 0);
        if (r_is_objc_ptr(toObj)) r_msg2_main(bob, "setToValue:", toObj, 0, 0, 0);
        m_set_double(bob, "setDuration:", 0.45 / speed);
        float huge = 3.4028235e38f;
        r_msg2_main_raw(bob, "setRepeatCount:", &huge, sizeof(huge), NULL, 0, NULL, 0, NULL, 0);
        uint64_t yes = 1;
        r_msg2_main_raw(bob, "setAutoreverses:", &yes, 1, NULL, 0, NULL, 0, NULL, 0);
        uint64_t bobKey = r_nsstr_retained("cyanideMascotBob");
        if (bobKey) {
            r_msg2_main(mascotNode, "addAnimation:forKey:", bob, bobKey, 0, 0);
            r_msg2_main(bobKey, "release", 0, 0, 0, 0);
        }
    }

    // SCNView in a small overlay window.
    uint64_t viewCls = r_class("SCNView");
    uint64_t viewAlloc = r_is_objc_ptr(viewCls) ? r_msg2_main(viewCls, "alloc", 0, 0, 0, 0) : 0;
    MascotRect viewFrame = { 0, 0, size, size };
    uint64_t view = r_is_objc_ptr(viewAlloc)
        ? r_msg2_main_raw(viewAlloc, "initWithFrame:", &viewFrame, sizeof(viewFrame),
                          NULL, 0, NULL, 0, NULL, 0) : 0;
    if (!r_is_objc_ptr(view)) return false;
    r_msg2_main(view, "setScene:", scene, 0, 0, 0);
    uint64_t clearCls = r_class("UIColor");
    uint64_t clear = r_is_objc_ptr(clearCls) ? r_msg2_main(clearCls, "clearColor", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(clear)) r_msg2_main(view, "setBackgroundColor:", clear, 0, 0, 0);
    uint64_t no = 0, yes = 1;
    r_msg2_main_raw(view, "setOpaque:", &no, 1, NULL, 0, NULL, 0, NULL, 0);
    r_msg2_main_raw(view, "setPlaying:", &yes, 1, NULL, 0, NULL, 0, NULL, 0);
    uint64_t fps = 30;
    r_msg2_main(view, "setPreferredFramesPerSecond:", fps, 0, 0, 0);
    r_msg2_main_raw(view, "setAllowsCameraControl:", &no, 1, NULL, 0, NULL, 0, NULL, 0);

    uint64_t windowCls = r_class("UIWindow");
    uint64_t windowAlloc = r_is_objc_ptr(windowCls) ? r_msg2_main(windowCls, "alloc", 0, 0, 0, 0) : 0;
    uint64_t window = r_is_objc_ptr(windowAlloc)
        ? r_msg2_main_raw(windowAlloc, "initWithFrame:", &frame, sizeof(frame),
                          NULL, 0, NULL, 0, NULL, 0) : 0;
    if (!r_is_objc_ptr(window)) return false;
    if (r_is_objc_ptr(keyWindow)) {
        uint64_t windowScene = r_msg2_main(keyWindow, "windowScene", 0, 0, 0, 0);
        if (r_is_objc_ptr(windowScene)) {
            r_msg2_main(window, "setWindowScene:", windowScene, 0, 0, 0);
        }
    }
    m_set_double(window, "setWindowLevel:", 1600);
    if (r_is_objc_ptr(clear)) r_msg2_main(window, "setBackgroundColor:", clear, 0, 0, 0);
    r_msg2_main_raw(window, "setOpaque:", &no, 1, NULL, 0, NULL, 0, NULL, 0);
    r_msg2_main(window, "addSubview:", view, 0, 0, 0);
    r_msg2_main_raw(window, "setHidden:", &no, 1, NULL, 0, NULL, 0, NULL, 0);

    // Walk: keyframe the window layer along the bottom edge.
    if (config.walk) {
        uint64_t layer = r_msg2_main(window, "layer", 0, 0, 0, 0);
        uint64_t kfCls = r_class("CAKeyframeAnimation");
        uint64_t posKey = r_nsstr_retained("position");
        uint64_t walk = (r_is_objc_ptr(kfCls) && posKey)
            ? r_msg2_main(kfCls, "animationWithKeyPath:", posKey, 0, 0, 0) : 0;
        if (posKey) r_msg2_main(posKey, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(layer) && r_is_objc_ptr(walk)) {
            uint64_t valueCls = r_class("NSValue");
            double cy = startY + size / 2;
            struct { double x, y; } points[2] = {
                { startX + size / 2, cy }, { size / 2 + 12, cy }
            };
            uint64_t arrayCls = r_class("NSMutableArray");
            uint64_t values = r_is_objc_ptr(arrayCls)
                ? r_msg2_main(arrayCls, "array", 0, 0, 0, 0) : 0;
            for (int i = 0; i < 2 && r_is_objc_ptr(values); i++) {
                uint64_t v = r_is_objc_ptr(valueCls)
                    ? r_msg2_main_raw(valueCls, "valueWithCGPoint:", &points[i],
                                      sizeof(points[i]), NULL, 0, NULL, 0, NULL, 0) : 0;
                if (r_is_objc_ptr(v)) r_msg2_main(values, "addObject:", v, 0, 0, 0);
            }
            if (r_is_objc_ptr(values)) r_msg2_main(walk, "setValues:", values, 0, 0, 0);
            double distance = fabs(startX - 12);
            m_set_double(walk, "setDuration:", fmax(4.0, distance / (28.0 * speed)));
            float huge = 3.4028235e38f;
            r_msg2_main_raw(walk, "setRepeatCount:", &huge, sizeof(huge), NULL, 0, NULL, 0, NULL, 0);
            r_msg2_main_raw(walk, "setAutoreverses:", &yes, 1, NULL, 0, NULL, 0, NULL, 0);
            uint64_t walkKey = r_nsstr_retained("cyanideMascotWalk");
            if (walkKey) {
                r_msg2_main(layer, "addAnimation:forKey:", walk, walkKey, 0, 0);
                r_msg2_main(walkKey, "release", 0, 0, 0, 0);
            }
        }
    }

    // Tap to jump: gesture recognizer target is an invocation that re-adds
    // a jump animation to the mascot node.
    uint64_t observers = m_new("NSMutableArray");
    {
        uint64_t jumpKeyPath = r_nsstr_retained("position.y");
        uint64_t jump = (r_is_objc_ptr(animCls) && jumpKeyPath)
            ? r_msg2_main(animCls, "animationWithKeyPath:", jumpKeyPath, 0, 0, 0) : 0;
        if (jumpKeyPath) r_msg2_main(jumpKeyPath, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(jump)) {
            uint64_t numCls = r_class("NSNumber");
            double from = 0, to = 0.35;
            uint64_t fromObj = r_is_objc_ptr(numCls)
                ? r_msg2_main_raw(numCls, "numberWithDouble:", &from, sizeof(from), NULL, 0, NULL, 0, NULL, 0) : 0;
            uint64_t toObj = r_is_objc_ptr(numCls)
                ? r_msg2_main_raw(numCls, "numberWithDouble:", &to, sizeof(to), NULL, 0, NULL, 0, NULL, 0) : 0;
            if (r_is_objc_ptr(fromObj)) r_msg2_main(jump, "setFromValue:", fromObj, 0, 0, 0);
            if (r_is_objc_ptr(toObj)) r_msg2_main(jump, "setToValue:", toObj, 0, 0, 0);
            m_set_double(jump, "setDuration:", 0.28);
            r_msg2_main_raw(jump, "setAutoreverses:", &yes, 1, NULL, 0, NULL, 0, NULL, 0);
            uint64_t jumpKey = r_nsstr_retained("cyanideMascotJump");
            uint64_t inv = m_invocation(mascotNode, "addAnimation:forKey:", NULL, 0);
            if (r_is_objc_ptr(inv) && jumpKey) {
                r_msg2_main(inv, "setArgument:atIndex:", jump, 2, 0, 0);
                // setArgument copies the pointer value from the buffer address;
                // pass addresses via retained buffers instead:
                uint64_t buf1 = r_alloc_str("12345678");
                uint64_t buf2 = r_alloc_str("12345678");
                if (buf1 && buf2) {
                    remote_write(buf1, &jump, sizeof(jump));
                    remote_write(buf2, &jumpKey, sizeof(jumpKey));
                    r_msg2_main(inv, "setArgument:atIndex:", buf1, 2, 0, 0);
                    r_msg2_main(inv, "setArgument:atIndex:", buf2, 3, 0, 0);
                    r_msg2_main(inv, "retainArguments", 0, 0, 0, 0);
                    uint64_t tapCls = r_class("UITapGestureRecognizer");
                    uint64_t tapAlloc = r_is_objc_ptr(tapCls)
                        ? r_msg2_main(tapCls, "alloc", 0, 0, 0, 0) : 0;
                    uint64_t tap = r_is_objc_ptr(tapAlloc)
                        ? r_msg2_main(tapAlloc, "initWithTarget:action:", inv, r_sel("invoke"), 0, 0) : 0;
                    if (r_is_objc_ptr(tap)) {
                        r_msg2_main(view, "addGestureRecognizer:", tap, 0, 0, 0);
                        if (r_is_objc_ptr(observers)) {
                            r_msg2_main(observers, "addObject:", inv, 0, 0, 0);
                            r_msg2_main(observers, "addObject:", jump, 0, 0, 0);
                        }
                    }
                }
            }
        }
    }

    // Pause rendering while dimmed; resume on undim. Optionally hide on lock.
    {
        uint64_t pauseInv = m_invocation(view, "setPlaying:", &no, 1);
        uint64_t resumeInv = m_invocation(view, "setPlaying:", &yes, 1);
        m_observe(pauseInv, "SBLockScreenDimmedNotification", observers);
        m_observe(resumeInv, "SBLockScreenUndimmedNotification", observers);
        if (config.hideOnLock) {
            uint64_t hideInv = m_invocation(window, "setHidden:", &yes, 1);
            uint64_t showInv = m_invocation(window, "setHidden:", &no, 1);
            m_observe(hideInv, "SBLockScreenDimmedNotification", observers);
            m_observe(showInv, "SBLockScreenUndimmedNotification", observers);
        }
    }

    uint64_t state = m_new("NSMutableDictionary");
    if (!r_is_objc_ptr(state)) return false;
    struct { const char *key; uint64_t value; } entries[] = {
        { "window", window }, { "view", view }, { "scene", scene },
        { "observers", observers },
    };
    for (size_t i = 0; i < sizeof(entries) / sizeof(entries[0]); i++) {
        if (!r_is_objc_ptr(entries[i].value)) continue;
        uint64_t key = r_nsstr_retained(entries[i].key);
        if (!key) continue;
        r_msg2_main(state, "setObject:forKey:", entries[i].value, key, 0, 0);
        r_msg2_main(key, "release", 0, 0, 0, 0);
    }
    if (app) m_assoc_set(app, "cyanideMascotState", state);

    printf("[MASCOT] diag: window=0x%llx view=0x%llx scene=0x%llx userModel=%d "
           "size=%.0f walk=%d screen=%.0fx%.0f\n",
           (unsigned long long)window, (unsigned long long)view,
           (unsigned long long)scene, userModel, size, config.walk, screen.w, screen.h);
    log_user("[OK] Mascot is out (%s).\n", userModel ? "your 3D model" : "built-in character");
    return true;
}
