//
//  mascot.m
//  Cyanide
//
//  See mascot.h. SceneKit is not LC_LOAD_DYLIB-linked into SpringBoard
//  (24A446 macho info: QuartzCore + ShellSceneKit only), so it is dlopened
//  in SpringBoard. RealityKit was rejected: AR-oriented, heavier, and its
//  view/entity construction needs more struct-heavy calls than SceneKit's
//  node graph for the same result. glTF/GLB is converted app-side to .scn (see m_gltf_convert).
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
        uint64_t no = 0, yes = 1;
        r_msg2_main_raw(view, "setPlaying:", &no, 1, NULL, 0, NULL, 0, NULL, 0);
        r_msg2_main_raw(view, "setHidden:", &yes, 1, NULL, 0, NULL, 0, NULL, 0);
        // Detach fully, not just hide: the tap recognizer (target is an
        // invocation that re-adds the jump animation), the scene (bob
        // animation lives on its nodes) and the view's place in the
        // window all go, so nothing of the overlay stays reachable
        // after the state dictionary is cleared below. A later apply
        // builds a fresh view/window/scene.
        if (r_responds(view, "gestureRecognizers") &&
            r_responds(view, "removeGestureRecognizer:")) {
            uint64_t recognizers = r_msg2_main(view, "gestureRecognizers", 0, 0, 0, 0);
            uint64_t count = r_is_objc_ptr(recognizers)
                ? r_msg2_main(recognizers, "count", 0, 0, 0, 0) : 0;
            // Backwards: safe whether the array is a copy or live.
            for (uint64_t i = count; i > 0 && count - i < 8; i--) {
                uint64_t recognizer = r_msg2_main(recognizers, "objectAtIndex:", i - 1, 0, 0, 0);
                if (r_is_objc_ptr(recognizer))
                    r_msg2_main(view, "removeGestureRecognizer:", recognizer, 0, 0, 0);
            }
        }
        uint64_t viewLayer = r_msg2_main(view, "layer", 0, 0, 0, 0);
        if (r_is_objc_ptr(viewLayer) && r_responds(viewLayer, "removeAllAnimations"))
            r_msg2_main(viewLayer, "removeAllAnimations", 0, 0, 0, 0);
        if (r_responds(view, "removeFromSuperview"))
            r_msg2_main(view, "removeFromSuperview", 0, 0, 0, 0);
        if (r_responds(view, "setScene:"))
            r_msg2_main(view, "setScene:", 0, 0, 0, 0);
    }
    uint64_t window = m_dict_get(state, "window");
    if (r_is_objc_ptr(window)) {
        uint64_t yes = 1;
        r_msg2_main_raw(window, "setHidden:", &yes, 1, NULL, 0, NULL, 0, NULL, 0);
        // Detach from the scene so the hidden window does not linger in
        // SpringBoard until respring (a later apply builds a fresh one).
        if (r_responds(window, "setWindowScene:"))
            r_msg2_main(window, "setWindowScene:", 0, 0, 0, 0);
        uint64_t layer = r_msg2_main(window, "layer", 0, 0, 0, 0);
        if (r_is_objc_ptr(layer)) r_msg2_main(layer, "removeAllAnimations", 0, 0, 0, 0);
    }
    uint64_t app = m_app();
    if (app) m_assoc_set(app, "cyanideMascotState", 0);
    printf("[MASCOT] stopped\n");
    return true;
}

void mascot_forget_remote_state(void) {}


// ---------------------------------------------------------------------------
// glTF / GLB support (app-side conversion).
//
// SceneKit/ModelIO cannot read glTF, so a .glb/.gltf model is converted
// locally in Cyanide to a .scn next to the imported file, and SpringBoard
// then loads that .scn through the existing path. Static geometry, node
// hierarchy/transforms, PBR base color (factor + embedded/external texture),
// normals, UVs and vertex colors are carried over. Skinning, morph targets
// and glTF animations are not converted (bind/static pose only) and are
// counted in the diag line so the loss is explicit, never silent.

#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

typedef struct { float m[16]; } MascotMat4; // column-major, SCNMatrix4 layout

static MascotMat4 m_mat_identity(void)
{
    MascotMat4 r = {{1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1}};
    return r;
}

static MascotMat4 m_mat_mul(MascotMat4 a, MascotMat4 b) // a * b
{
    MascotMat4 r;
    for (int c = 0; c < 4; c++)
        for (int row = 0; row < 4; row++) {
            float s = 0;
            for (int k = 0; k < 4; k++) s += a.m[k * 4 + row] * b.m[c * 4 + k];
            r.m[c * 4 + row] = s;
        }
    return r;
}

static void m_mat_point(MascotMat4 m, float x, float y, float z, float out[3])
{
    out[0] = m.m[0] * x + m.m[4] * y + m.m[8] * z + m.m[12];
    out[1] = m.m[1] * x + m.m[5] * y + m.m[9] * z + m.m[13];
    out[2] = m.m[2] * x + m.m[6] * y + m.m[10] * z + m.m[14];
}

typedef struct {
    NSDictionary *json;
    NSArray<NSData *> *buffers;
    NSString *baseDir;
    NSMutableArray *materialCache; // id or NSNull per material index
    long meshes, prims, verts, tris, textures, skipped;
    long skins, animations, morphs;
    float bbMin[3], bbMax[3];
    BOOL bbValid;
} MascotGLTF;

static NSArray *m_gltf_arr(NSDictionary *d, NSString *k)
{
    id v = d[k];
    return [v isKindOfClass:NSArray.class] ? v : nil;
}
static NSDictionary *m_gltf_dict(id v)
{
    return [v isKindOfClass:NSDictionary.class] ? v : nil;
}
static long m_gltf_long(NSDictionary *d, NSString *k, long def)
{
    id v = d[k];
    return [v isKindOfClass:NSNumber.class] ? [v longValue] : def;
}
static float m_gltf_float_at(NSArray *a, NSUInteger i, float def)
{
    if (!a || i >= a.count || ![a[i] isKindOfClass:NSNumber.class]) return def;
    return [a[i] floatValue];
}

static NSData *m_gltf_uri_data(NSString *uri, NSString *baseDir)
{
    if (!uri.length) return nil;
    if ([uri hasPrefix:@"data:"]) {
        NSRange comma = [uri rangeOfString:@","];
        if (comma.location == NSNotFound) return nil;
        NSString *b64 = [uri substringFromIndex:comma.location + 1];
        return [[NSData alloc] initWithBase64EncodedString:b64
            options:NSDataBase64DecodingIgnoreUnknownCharacters];
    }
    NSString *rel = [uri stringByRemovingPercentEncoding] ?: uri;
    NSString *path = [rel hasPrefix:@"/"] ? rel
        : [baseDir stringByAppendingPathComponent:rel];
    return [NSData dataWithContentsOfFile:path];
}

static int m_gltf_components(NSString *type)
{
    if ([type isEqualToString:@"SCALAR"]) return 1;
    if ([type isEqualToString:@"VEC2"]) return 2;
    if ([type isEqualToString:@"VEC3"]) return 3;
    if ([type isEqualToString:@"VEC4"]) return 4;
    if ([type isEqualToString:@"MAT2"]) return 4;
    if ([type isEqualToString:@"MAT3"]) return 9;
    if ([type isEqualToString:@"MAT4"]) return 16;
    return 0;
}
static int m_gltf_comp_size(long ct)
{
    switch (ct) {
        case 5120: case 5121: return 1;
        case 5122: case 5123: return 2;
        case 5125: case 5126: return 4;
        default: return 0;
    }
}

// Reads an accessor as tightly packed floats (count * components).
static NSData *m_gltf_accessor_floats(MascotGLTF *g, long accessorIndex,
                                      long *outCount, int *outComponents)
{
    NSArray *accessors = m_gltf_arr(g->json, @"accessors");
    NSArray *views = m_gltf_arr(g->json, @"bufferViews");
    if (accessorIndex < 0 || accessorIndex >= (long)accessors.count) return nil;
    NSDictionary *acc = m_gltf_dict(accessors[accessorIndex]);
    if (!acc) return nil;
    long count = m_gltf_long(acc, @"count", 0);
    long ct = m_gltf_long(acc, @"componentType", 0);
    int comps = m_gltf_components(acc[@"type"]);
    int csize = m_gltf_comp_size(ct);
    if (count <= 0 || count > 4000000 || !comps || !csize) return nil;
    BOOL normalized = [acc[@"normalized"] boolValue];
    NSMutableData *out = [NSMutableData dataWithLength:(NSUInteger)count * comps * 4];
    float *dst = out.mutableBytes;

    long viewIndex = m_gltf_long(acc, @"bufferView", -1);
    if (viewIndex >= 0 && viewIndex < (long)views.count) {
        NSDictionary *view = m_gltf_dict(views[viewIndex]);
        long bufIndex = m_gltf_long(view, @"buffer", -1);
        NSData *buf = (bufIndex >= 0 && bufIndex < (long)g->buffers.count)
            ? g->buffers[bufIndex] : nil;
        if (!buf) return nil;
        long viewOff = m_gltf_long(view, @"byteOffset", 0);
        long accOff = m_gltf_long(acc, @"byteOffset", 0);
        long stride = m_gltf_long(view, @"byteStride", 0);
        if (stride <= 0) stride = comps * csize;
        const uint8_t *base = buf.bytes;
        for (long i = 0; i < count; i++) {
            long off = viewOff + accOff + i * stride;
            if (off < 0 || off + comps * csize > (long)buf.length) return nil;
            for (int c = 0; c < comps; c++) {
                const uint8_t *p = base + off + c * csize;
                float v = 0;
                switch (ct) {
                    case 5120: { int8_t x; memcpy(&x, p, 1);
                        v = normalized ? fmaxf(x / 127.0f, -1.0f) : x; } break;
                    case 5121: { uint8_t x; memcpy(&x, p, 1);
                        v = normalized ? x / 255.0f : x; } break;
                    case 5122: { int16_t x; memcpy(&x, p, 2);
                        v = normalized ? fmaxf(x / 32767.0f, -1.0f) : x; } break;
                    case 5123: { uint16_t x; memcpy(&x, p, 2);
                        v = normalized ? x / 65535.0f : x; } break;
                    case 5125: { uint32_t x; memcpy(&x, p, 4); v = (float)x; } break;
                    case 5126: { float x; memcpy(&x, p, 4); v = x; } break;
                }
                dst[i * comps + c] = v;
            }
        }
    }
    // Sparse overrides.
    NSDictionary *sparse = m_gltf_dict(acc[@"sparse"]);
    if (sparse) {
        long sCount = m_gltf_long(sparse, @"count", 0);
        NSDictionary *sIdx = m_gltf_dict(sparse[@"indices"]);
        NSDictionary *sVal = m_gltf_dict(sparse[@"values"]);
        // Reuse the accessor machinery via synthetic accessors is overkill;
        // read the two bufferViews directly.
        NSArray *views2 = views;
        long idxView = m_gltf_long(sIdx, @"bufferView", -1);
        long valView = m_gltf_long(sVal, @"bufferView", -1);
        long idxCT = m_gltf_long(sIdx, @"componentType", 0);
        int idxSize = m_gltf_comp_size(idxCT);
        if (sCount > 0 && idxSize && idxView >= 0 && idxView < (long)views2.count &&
            valView >= 0 && valView < (long)views2.count) {
            NSDictionary *iv = m_gltf_dict(views2[idxView]);
            NSDictionary *vv = m_gltf_dict(views2[valView]);
            long ib = m_gltf_long(iv, @"buffer", -1);
            long vb = m_gltf_long(vv, @"buffer", -1);
            NSData *ibuf = (ib >= 0 && ib < (long)g->buffers.count) ? g->buffers[ib] : nil;
            NSData *vbuf = (vb >= 0 && vb < (long)g->buffers.count) ? g->buffers[vb] : nil;
            if (ibuf && vbuf) {
                long iOff = m_gltf_long(iv, @"byteOffset", 0) + m_gltf_long(sIdx, @"byteOffset", 0);
                long vOff = m_gltf_long(vv, @"byteOffset", 0) + m_gltf_long(sVal, @"byteOffset", 0);
                for (long i = 0; i < sCount; i++) {
                    long io = iOff + i * idxSize;
                    long vo = vOff + i * comps * csize;
                    if (io + idxSize > (long)ibuf.length ||
                        vo + comps * csize > (long)vbuf.length) break;
                    uint32_t index = 0;
                    memcpy(&index, (const uint8_t *)ibuf.bytes + io, idxSize);
                    if (index >= (uint32_t)count) continue;
                    for (int c = 0; c < comps; c++) {
                        const uint8_t *p = (const uint8_t *)vbuf.bytes + vo + c * csize;
                        float v = 0;
                        if (ct == 5126) memcpy(&v, p, 4);
                        else if (ct == 5121) { uint8_t x; memcpy(&x, p, 1);
                            v = normalized ? x / 255.0f : x; }
                        else if (ct == 5123) { uint16_t x; memcpy(&x, p, 2);
                            v = normalized ? x / 65535.0f : x; }
                        dst[index * comps + c] = v;
                    }
                }
            }
        }
    }
    if (outCount) *outCount = count;
    if (outComponents) *outComponents = comps;
    return out;
}

static id m_scn_call(id target, SEL sel)
{
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}
static void m_scn_call_id(id target, SEL sel, id arg)
{
    ((void (*)(id, SEL, id))objc_msgSend)(target, sel, arg);
}

static NSString *m_scn_semantic(void *handle, const char *symbol, NSString *fallback)
{
    if (handle) {
        NSString *__unsafe_unretained *p =
            (NSString *__unsafe_unretained *)dlsym(handle, symbol);
        if (p && *p) return *p;
    }
    return fallback;
}

static id m_gltf_material(MascotGLTF *g, long materialIndex, void *handle)
{
    Class matCls = NSClassFromString(@"SCNMaterial");
    if (!matCls) return nil;
    NSDictionary *mat = nil;
    NSArray *materials = m_gltf_arr(g->json, @"materials");
    if (materialIndex >= 0 && materialIndex < (long)materials.count) {
        if (materialIndex < (long)g->materialCache.count &&
            g->materialCache[materialIndex] != NSNull.null)
            return g->materialCache[materialIndex];
        mat = m_gltf_dict(materials[materialIndex]);
    }
    id material = m_scn_call(matCls, @selector(material));
    if (!material) return nil;
    NSDictionary *pbr = m_gltf_dict(mat[@"pbrMetallicRoughness"]);
    NSArray *baseColor = m_gltf_arr(pbr, @"baseColorFactor");
    float r = m_gltf_float_at(baseColor, 0, 1), gg = m_gltf_float_at(baseColor, 1, 1);
    float b = m_gltf_float_at(baseColor, 2, 1), a = m_gltf_float_at(baseColor, 3, 1);
    id diffuse = m_scn_call(material, @selector(diffuse));
    id contents = nil;
    NSDictionary *texInfo = m_gltf_dict(pbr[@"baseColorTexture"]);
    long texIndex = m_gltf_long(texInfo, @"index", -1);
    NSArray *textures = m_gltf_arr(g->json, @"textures");
    NSArray *images = m_gltf_arr(g->json, @"images");
    if (texIndex >= 0 && texIndex < (long)textures.count) {
        NSDictionary *tex = m_gltf_dict(textures[texIndex]);
        long imgIndex = m_gltf_long(tex, @"source", -1);
        if (imgIndex >= 0 && imgIndex < (long)images.count) {
            NSDictionary *img = m_gltf_dict(images[imgIndex]);
            NSData *imgData = nil;
            long bv = m_gltf_long(img, @"bufferView", -1);
            NSArray *views = m_gltf_arr(g->json, @"bufferViews");
            if (bv >= 0 && bv < (long)views.count) {
                NSDictionary *view = m_gltf_dict(views[bv]);
                long bufIndex = m_gltf_long(view, @"buffer", -1);
                NSData *buf = (bufIndex >= 0 && bufIndex < (long)g->buffers.count)
                    ? g->buffers[bufIndex] : nil;
                long off = m_gltf_long(view, @"byteOffset", 0);
                long len = m_gltf_long(view, @"byteLength", 0);
                if (buf && off >= 0 && len > 0 && off + len <= (long)buf.length)
                    imgData = [buf subdataWithRange:NSMakeRange(off, len)];
            } else if ([img[@"uri"] isKindOfClass:NSString.class]) {
                imgData = m_gltf_uri_data(img[@"uri"], g->baseDir);
            }
            if (imgData.length) {
                contents = [UIImage imageWithData:imgData];
                if (contents) g->textures++;
            }
        }
    }
    if (!contents)
        contents = [UIColor colorWithRed:r green:gg blue:b alpha:a];
    else if (r != 1 || gg != 1 || b != 1 || a != 1)
        m_scn_call_id(material, @selector(setMultiply:),
                      [UIColor colorWithRed:r green:gg blue:b alpha:a]);
    if (diffuse && contents) m_scn_call_id(diffuse, @selector(setContents:), contents);
    if (a < 1) {
        ((void (*)(id, SEL, double))objc_msgSend)(material, @selector(setTransparency:), a);
    }
    ((void (*)(id, SEL, BOOL))objc_msgSend)(material, @selector(setDoubleSided:),
                                            [mat[@"doubleSided"] boolValue]);
    m_scn_call_id(material, @selector(setLightingModelName:), @"physicallyBased");
    id metalness = m_scn_call(material, @selector(metalness));
    id roughness = m_scn_call(material, @selector(roughness));
    float mf = pbr[@"metallicFactor"] ? [pbr[@"metallicFactor"] floatValue] : 1.0f;
    float rf = pbr[@"roughnessFactor"] ? [pbr[@"roughnessFactor"] floatValue] : 1.0f;
    if (metalness) m_scn_call_id(metalness, @selector(setContents:), @(mf));
    if (roughness) m_scn_call_id(roughness, @selector(setContents:), @(rf));
    NSArray *emissive = m_gltf_arr(mat, @"emissiveFactor");
    if (emissive.count >= 3) {
        id emission = m_scn_call(material, @selector(emission));
        if (emission) m_scn_call_id(emission, @selector(setContents:),
            [UIColor colorWithRed:m_gltf_float_at(emissive, 0, 0)
                            green:m_gltf_float_at(emissive, 1, 0)
                             blue:m_gltf_float_at(emissive, 2, 0) alpha:1]);
    }
    (void)handle;
    if (materialIndex >= 0 && materialIndex < (long)g->materialCache.count)
        g->materialCache[materialIndex] = material;
    return material;
}

static id m_gltf_geometry_source(NSData *data, NSString *semantic,
                                 long count, int comps)
{
    Class cls = NSClassFromString(@"SCNGeometrySource");
    if (!cls || !data) return nil;
    return ((id (*)(id, SEL, id, id, NSInteger, BOOL, NSInteger, NSInteger, NSInteger, NSInteger))
        objc_msgSend)(cls,
        @selector(dataWithData:semantic:vectorCount:floatComponents:componentsPerVector:bytesPerComponent:dataOffset:dataStride:),
        data, semantic, (NSInteger)count, YES, (NSInteger)comps,
        (NSInteger)4, (NSInteger)0, (NSInteger)(comps * 4));
}

static id m_gltf_primitive_node(MascotGLTF *g, NSDictionary *prim,
                                MascotMat4 world, void *handle)
{
    NSDictionary *attrs = m_gltf_dict(prim[@"attributes"]);
    long mode = m_gltf_long(prim, @"mode", 4);
    if (!attrs || (mode != 4 && mode != 5 && mode != 6)) { g->skipped++; return nil; }
    long posCount = 0; int posComps = 0;
    NSData *pos = m_gltf_accessor_floats(g, m_gltf_long(attrs, @"POSITION", -1),
                                         &posCount, &posComps);
    if (!pos || posComps != 3) { g->skipped++; return nil; }
    if (m_gltf_arr(prim, @"targets").count) g->morphs++;

    // Bounding box from accessor min/max (required by the spec), world space.
    NSArray *accessors = m_gltf_arr(g->json, @"accessors");
    long posAcc = m_gltf_long(attrs, @"POSITION", -1);
    if (posAcc >= 0 && posAcc < (long)accessors.count) {
        NSDictionary *acc = m_gltf_dict(accessors[posAcc]);
        NSArray *mn = m_gltf_arr(acc, @"min"), *mx = m_gltf_arr(acc, @"max");
        if (mn.count >= 3 && mx.count >= 3) {
            for (int i = 0; i < 8; i++) {
                float p[3], w[3];
                p[0] = m_gltf_float_at(i & 1 ? mx : mn, 0, 0);
                p[1] = m_gltf_float_at(i & 2 ? mx : mn, 1, 0);
                p[2] = m_gltf_float_at(i & 4 ? mx : mn, 2, 0);
                m_mat_point(world, p[0], p[1], p[2], w);
                if (!g->bbValid) {
                    memcpy(g->bbMin, w, sizeof(w)); memcpy(g->bbMax, w, sizeof(w));
                    g->bbValid = YES;
                } else {
                    for (int c = 0; c < 3; c++) {
                        g->bbMin[c] = fminf(g->bbMin[c], w[c]);
                        g->bbMax[c] = fmaxf(g->bbMax[c], w[c]);
                    }
                }
            }
        }
    }

    NSMutableArray *sources = [NSMutableArray array];
    id src = m_gltf_geometry_source(pos,
        m_scn_semantic(handle, "SCNGeometrySourceSemanticVertex",
                       @"kGeometrySourceSemanticVertex"), posCount, 3);
    if (!src) { g->skipped++; return nil; }
    [sources addObject:src];
    struct { NSString *attr; const char *sym; NSString *fallback; int comps; } extra[] = {
        { @"NORMAL", "SCNGeometrySourceSemanticNormal",
          @"kGeometrySourceSemanticNormal", 3 },
        { @"TEXCOORD_0", "SCNGeometrySourceSemanticTexcoord",
          @"kGeometrySourceSemanticTexcoord", 2 },
        { @"COLOR_0", "SCNGeometrySourceSemanticColor",
          @"kGeometrySourceSemanticColor", 4 },
    };
    for (size_t i = 0; i < sizeof(extra) / sizeof(extra[0]); i++) {
        long ai = m_gltf_long(attrs, extra[i].attr, -1);
        if (ai < 0) continue;
        long c = 0; int comps = 0;
        NSData *d = m_gltf_accessor_floats(g, ai, &c, &comps);
        if (!d || c != posCount) continue;
        if (comps == 3 && extra[i].comps == 4) { // COLOR vec3 -> vec4
            NSMutableData *w = [NSMutableData dataWithLength:posCount * 16];
            const float *s = d.bytes; float *t = w.mutableBytes;
            for (long v = 0; v < posCount; v++) {
                t[v * 4] = s[v * 3]; t[v * 4 + 1] = s[v * 3 + 1];
                t[v * 4 + 2] = s[v * 3 + 2]; t[v * 4 + 3] = 1;
            }
            d = w; comps = 4;
        }
        if (comps != extra[i].comps) continue;
        id s = m_gltf_geometry_source(d,
            m_scn_semantic(handle, extra[i].sym, extra[i].fallback), c, comps);
        if (s) [sources addObject:s];
    }

    // Indices (or sequential), expanded to a triangle list.
    NSMutableData *indexData = [NSMutableData data];
    long idxAcc = m_gltf_long(prim, @"indices", -1);
    long idxCount = 0; int idxComps = 0;
    NSData *idxFloats = idxAcc >= 0
        ? m_gltf_accessor_floats(g, idxAcc, &idxCount, &idxComps) : nil;
    long seqCount = idxFloats ? idxCount : posCount;
    const float *idx = idxFloats.bytes;
    #define M_IDX(i) ((uint32_t)(idxFloats ? idx[i] : (i)))
    if (mode == 4) {
        for (long i = 0; i + 2 < seqCount; i += 3) {
            uint32_t t[3] = { M_IDX(i), M_IDX(i + 1), M_IDX(i + 2) };
            [indexData appendBytes:t length:sizeof(t)];
        }
    } else if (mode == 5) { // strip
        for (long i = 0; i + 2 < seqCount; i++) {
            uint32_t t[3];
            if (i % 2 == 0) { t[0] = M_IDX(i); t[1] = M_IDX(i + 1); t[2] = M_IDX(i + 2); }
            else { t[0] = M_IDX(i + 1); t[1] = M_IDX(i); t[2] = M_IDX(i + 2); }
            [indexData appendBytes:t length:sizeof(t)];
        }
    } else { // fan
        for (long i = 1; i + 1 < seqCount; i++) {
            uint32_t t[3] = { M_IDX(0), M_IDX(i), M_IDX(i + 1) };
            [indexData appendBytes:t length:sizeof(t)];
        }
    }
    #undef M_IDX
    long triCount = (long)indexData.length / 12;
    if (!triCount) { g->skipped++; return nil; }

    Class elemCls = NSClassFromString(@"SCNGeometryElement");
    Class geoCls = NSClassFromString(@"SCNGeometry");
    Class nodeCls = NSClassFromString(@"SCNNode");
    if (!elemCls || !geoCls || !nodeCls) return nil;
    id element = ((id (*)(id, SEL, id, NSInteger, NSInteger, NSInteger))objc_msgSend)(
        elemCls, @selector(dataWithData:primitiveType:primitiveCount:bytesPerIndex:),
        indexData, (NSInteger)0 /* triangles */, (NSInteger)triCount, (NSInteger)4);
    if (!element) { g->skipped++; return nil; }
    id geometry = ((id (*)(id, SEL, id, id))objc_msgSend)(
        geoCls, @selector(geometryWithSources:elements:), sources, @[element]);
    if (!geometry) { g->skipped++; return nil; }
    id material = m_gltf_material(g, m_gltf_long(prim, @"material", -1), handle);
    if (material) m_scn_call_id(geometry, @selector(setMaterials:), @[material]);
    id node = ((id (*)(id, SEL, id))objc_msgSend)(nodeCls, @selector(nodeWithGeometry:), geometry);
    if (node) { g->prims++; g->verts += posCount; g->tris += triCount; }
    return node;
}

static MascotMat4 m_gltf_node_matrix(NSDictionary *node)
{
    NSArray *matrix = m_gltf_arr(node, @"matrix");
    if (matrix.count >= 16) {
        MascotMat4 m;
        for (int i = 0; i < 16; i++) m.m[i] = m_gltf_float_at(matrix, i, i % 5 == 0 ? 1 : 0);
        return m;
    }
    NSArray *t = m_gltf_arr(node, @"translation");
    NSArray *r = m_gltf_arr(node, @"rotation");
    NSArray *s = m_gltf_arr(node, @"scale");
    float tx = m_gltf_float_at(t, 0, 0), ty = m_gltf_float_at(t, 1, 0),
          tz = m_gltf_float_at(t, 2, 0);
    float qx = m_gltf_float_at(r, 0, 0), qy = m_gltf_float_at(r, 1, 0),
          qz = m_gltf_float_at(r, 2, 0), qw = m_gltf_float_at(r, 3, 1);
    float sx = m_gltf_float_at(s, 0, 1), sy = m_gltf_float_at(s, 1, 1),
          sz = m_gltf_float_at(s, 2, 1);
    float xx = qx * qx, yy = qy * qy, zz = qz * qz;
    float xy = qx * qy, xz = qx * qz, yz = qy * qz;
    float wx = qw * qx, wy = qw * qy, wz = qw * qz;
    MascotMat4 m = {{ (1 - 2 * (yy + zz)) * sx, (2 * (xy + wz)) * sx,
                      (2 * (xz - wy)) * sx, 0,
                      (2 * (xy - wz)) * sy, (1 - 2 * (xx + zz)) * sy,
                      (2 * (yz + wx)) * sy, 0,
                      (2 * (xz + wy)) * sz, (2 * (yz - wx)) * sz,
                      (1 - 2 * (xx + yy)) * sz, 0,
                      tx, ty, tz, 1 }};
    return m;
}

static id m_gltf_build_node(MascotGLTF *g, long nodeIndex,
                            MascotMat4 parentWorld, int depth, void *handle)
{
    NSArray *nodes = m_gltf_arr(g->json, @"nodes");
    if (depth > 64 || nodeIndex < 0 || nodeIndex >= (long)nodes.count) return nil;
    NSDictionary *nodeDef = m_gltf_dict(nodes[nodeIndex]);
    if (!nodeDef) return nil;
    Class nodeCls = NSClassFromString(@"SCNNode");
    id node = nodeCls ? m_scn_call(nodeCls, @selector(node)) : nil;
    if (!node) return nil;
    MascotMat4 local = m_gltf_node_matrix(nodeDef);
    MascotMat4 world = m_mat_mul(parentWorld, local);
    ((void (*)(id, SEL, MascotMat4))objc_msgSend)(node, @selector(setTransform:), local);
    if ([nodeDef[@"name"] isKindOfClass:NSString.class])
        m_scn_call_id(node, @selector(setName:), nodeDef[@"name"]);
    if (nodeDef[@"skin"]) g->skins++;

    long meshIndex = m_gltf_long(nodeDef, @"mesh", -1);
    NSArray *meshes = m_gltf_arr(g->json, @"meshes");
    if (meshIndex >= 0 && meshIndex < (long)meshes.count) {
        NSDictionary *mesh = m_gltf_dict(meshes[meshIndex]);
        g->meshes++;
        for (id primObj in m_gltf_arr(mesh, @"primitives")) {
            NSDictionary *prim = m_gltf_dict(primObj);
            if (!prim) continue;
            id primNode = m_gltf_primitive_node(g, prim, world, handle);
            if (primNode) m_scn_call_id(node, @selector(addChildNode:), primNode);
        }
    }
    for (id child in m_gltf_arr(nodeDef, @"children")) {
        if (![child isKindOfClass:NSNumber.class]) continue;
        id childNode = m_gltf_build_node(g, [child longValue], world, depth + 1, handle);
        if (childNode) m_scn_call_id(node, @selector(addChildNode:), childNode);
    }
    return node;
}

// Converts .glb/.gltf at path to a cached .scn; returns the .scn path or nil.
static NSString *m_gltf_convert(NSString *path)
{
    NSString *dest = [path stringByAppendingString:@".cyanide-v1.scn"];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *srcAttr = [fm attributesOfItemAtPath:path error:nil];
    NSDictionary *dstAttr = [fm attributesOfItemAtPath:dest error:nil];
    if (dstAttr && srcAttr &&
        [dstAttr.fileModificationDate compare:srcAttr.fileModificationDate] != NSOrderedAscending) {
        printf("[MASCOT] gltf verdict converted=1 cache=1 file=%s\n",
               path.lastPathComponent.UTF8String);
        return dest;
    }
    NSData *file = [NSData dataWithContentsOfFile:path];
    if (!file.length) return nil;
    NSDictionary *json = nil;
    NSData *binChunk = nil;
    BOOL isGLB = file.length >= 12 &&
        memcmp(file.bytes, "glTF", 4) == 0;
    if (isGLB) {
        const uint8_t *p = file.bytes;
        uint32_t version, total;
        memcpy(&version, p + 4, 4); memcpy(&total, p + 8, 4);
        long off = 12;
        while (off + 8 <= (long)file.length) {
            uint32_t chunkLen, chunkType;
            memcpy(&chunkLen, p + off, 4); memcpy(&chunkType, p + off + 4, 4);
            off += 8;
            if (off + chunkLen > (long)file.length) break;
            NSData *chunk = [file subdataWithRange:NSMakeRange(off, chunkLen)];
            if (chunkType == 0x4E4F534A) { // JSON
                json = [NSJSONSerialization JSONObjectWithData:chunk options:0 error:nil];
            } else if (chunkType == 0x004E4942) { // BIN\0
                binChunk = chunk;
            }
            off += chunkLen;
        }
        (void)version; (void)total;
    } else {
        json = [NSJSONSerialization JSONObjectWithData:file options:0 error:nil];
    }
    if (![json isKindOfClass:NSDictionary.class]) {
        printf("[MASCOT] gltf verdict converted=0 reason=json file=%s\n",
               path.lastPathComponent.UTF8String);
        return nil;
    }
    void *handle = dlopen("/System/Library/Frameworks/SceneKit.framework/SceneKit",
                          RTLD_LAZY | RTLD_GLOBAL);
    Class sceneCls = NSClassFromString(@"SCNScene");
    Class nodeCls = NSClassFromString(@"SCNNode");
    if (!sceneCls || !nodeCls) {
        printf("[MASCOT] gltf verdict converted=0 reason=scenekit-dlopen\n");
        return nil;
    }
    MascotGLTF g = {0};
    g.json = json;
    g.baseDir = path.stringByDeletingLastPathComponent;
    NSMutableArray *buffers = [NSMutableArray array];
    for (id bufObj in m_gltf_arr(json, @"buffers")) {
        NSDictionary *buf = m_gltf_dict(bufObj);
        NSData *data = nil;
        if ([buf[@"uri"] isKindOfClass:NSString.class])
            data = m_gltf_uri_data(buf[@"uri"], g.baseDir);
        else if (binChunk)
            data = binChunk;
        [buffers addObject:data ?: NSData.data];
    }
    g.buffers = buffers;
    g.materialCache = [NSMutableArray array];
    for (NSUInteger i = 0; i < m_gltf_arr(json, @"materials").count; i++)
        [g.materialCache addObject:NSNull.null];
    g.animations = (long)m_gltf_arr(json, @"animations").count;

    id scene = m_scn_call(sceneCls, @selector(scene));
    id root = scene ? m_scn_call(scene, @selector(rootNode)) : nil;
    if (!root) return nil;
    id wrapper = m_scn_call(nodeCls, @selector(node));
    NSArray *scenes = m_gltf_arr(json, @"scenes");
    long sceneIndex = m_gltf_long(json, @"scene", 0);
    NSDictionary *sceneDef = (sceneIndex >= 0 && sceneIndex < (long)scenes.count)
        ? m_gltf_dict(scenes[sceneIndex]) : nil;
    for (id nodeIndex in m_gltf_arr(sceneDef, @"nodes")) {
        if (![nodeIndex isKindOfClass:NSNumber.class]) continue;
        id node = m_gltf_build_node(&g, [nodeIndex longValue],
                                    m_mat_identity(), 0, handle);
        if (node) m_scn_call_id(wrapper, @selector(addChildNode:), node);
    }
    if (!g.prims) {
        printf("[MASCOT] gltf verdict converted=0 reason=no-primitives skipped=%ld\n",
               g.skipped);
        return nil;
    }
    // Normalize to ~1.6 units tall/wide, centered at origin (camera z=4).
    if (g.bbValid) {
        float dx = g.bbMax[0] - g.bbMin[0], dy = g.bbMax[1] - g.bbMin[1],
              dz = g.bbMax[2] - g.bbMin[2];
        float maxDim = fmaxf(dx, fmaxf(dy, dz));
        if (maxDim > 0.0001f) {
            float s = 1.6f / maxDim;
            float cx = (g.bbMin[0] + g.bbMax[0]) / 2;
            float cy = (g.bbMin[1] + g.bbMax[1]) / 2;
            float cz = (g.bbMin[2] + g.bbMax[2]) / 2;
            MascotMat4 m = {{ s,0,0,0, 0,s,0,0, 0,0,s,0,
                              -cx * s, -cy * s, -cz * s, 1 }};
            ((void (*)(id, SEL, MascotMat4))objc_msgSend)(
                wrapper, @selector(setTransform:), m);
        }
    }
    m_scn_call_id(root, @selector(addChildNode:), wrapper);
    NSURL *destURL = [NSURL fileURLWithPath:dest];
    BOOL wrote = ((BOOL (*)(id, SEL, id, id, id))objc_msgSend)(
        scene, @selector(writeToURL:options:delegate:), destURL, nil, nil);
    printf("[MASCOT] gltf verdict converted=%d cache=0 meshes=%ld prims=%ld "
           "verts=%ld tris=%ld textures=%ld skipped=%ld skins=%ld "
           "animations=%ld morphs=%ld file=%s\n",
           wrote, g.meshes, g.prims, g.verts, g.tris, g.textures, g.skipped,
           g.skins, g.animations, g.morphs, path.lastPathComponent.UTF8String);
    if (!wrote) return nil;
    log_user("[MASCOT] Converted glTF model %s (%ld triangles).\n",
             path.lastPathComponent.UTF8String, g.tris);
    return dest;
}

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
    NSString *loadPath = config.modelPath;
    NSString *modelExt = config.modelPath.pathExtension.lowercaseString;
    if ([modelExt isEqualToString:@"glb"] || [modelExt isEqualToString:@"gltf"]) {
        loadPath = m_gltf_convert(config.modelPath);
        if (!loadPath.length)
            log_user("[MASCOT] glTF conversion failed for %s; using built-in character.\n",
                     config.modelPath.lastPathComponent.UTF8String);
    }
    if (loadPath.length && r_is_objc_ptr(sceneCls)) {
        uint64_t pathObj = r_nsstr_retained(loadPath.UTF8String);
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
        // Explicit white, matching the ambient light's explicit gray:
        // a user model's scene lighting must not tint our key light.
        // Intensity stays at the SceneKit default (no confirmed
        // better value; autoenablesDefaultLighting below is the
        // fallback if these light nodes fail to build).
        uint64_t white = m_color(1.0, 1.0, 1.0);
        if (white && r_responds(light, "setColor:"))
            r_msg2_main(light, "setColor:", white, 0, 0, 0);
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
    // Default lighting only kicks in when the scene has no lights,
    // so this is inert while our omni/ambient nodes exist and a
    // fallback (never a black mascot) if they failed to build.
    if (r_responds(view, "setAutoenablesDefaultLighting:"))
        r_msg2_main_raw(view, "setAutoenablesDefaultLighting:", &yes, 1,
                        NULL, 0, NULL, 0, NULL, 0);
    // Make the camera node added above the point of view instead of
    // relying on SceneKit picking one. Built-in character: always
    // ours. User model: only when the view has no point of view yet
    // after setScene: (the model brought no camera SceneKit chose),
    // so a model's own camera choice is never overridden.
    if (r_is_objc_ptr(cameraNode) && r_responds(view, "setPointOfView:")) {
        uint64_t currentPOV = r_responds(view, "pointOfView")
            ? r_msg2_main(view, "pointOfView", 0, 0, 0, 0) : 0;
        if (!userModel || !r_is_objc_ptr(currentPOV))
            r_msg2_main(view, "setPointOfView:", cameraNode, 0, 0, 0);
        printf("[MASCOT] diag: pointOfView userModel=%d hadPOV=%d\n",
               userModel, r_is_objc_ptr(currentPOV) ? 1 : 0);
    }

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
