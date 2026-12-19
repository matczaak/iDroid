// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>

// UIKit / QuartzCore / SpringBoard corner-radius selectors observed on iOS 27.2.1.
typedef struct {
  double width;
  double height;
} CornerSize;

typedef struct {
  CornerSize c0;
  CornerSize c1;
  CornerSize c2;
  CornerSize c3;
} CornerQuad;

static double g_corner_radius = -1.0;
static double (*orig_deviceInfoFloat)(id, SEL, id);
static void (*orig_setCornerRadii)(id, SEL, CornerQuad);

static BOOL hasEncoding(Class cls, SEL sel, const char *encoding) {
  Method m = class_getInstanceMethod(cls, sel);
  if (!m) return NO;
  const char *e = method_getTypeEncoding(m);
  return e && strcmp(e, encoding) == 0;
}

static double overrideCornerRadius(id self, SEL cmd) {
  (void)self;
  (void)cmd;
  return g_corner_radius;
}

static BOOL returnNo(id self, SEL cmd) {
  (void)self;
  (void)cmd;
  return NO;
}

static CornerQuad overrideCornerQuad(id self, SEL cmd) {
  (void)self;
  (void)cmd;
  double r = g_corner_radius;
  CornerQuad q = {{r, r}, {r, r}, {r, r}, {r, r}};
  return q;
}

static double deviceInfoFloat(id self, SEL cmd, id key) {
  if ([key isKindOfClass:[NSString class]]) {
    const char *s = [(NSString *)key UTF8String];
    if (s && strcasestr(s, "corner")) return g_corner_radius;
  }
  return orig_deviceInfoFloat(self, cmd, key);
}

static void clampDisplayRadius(CornerSize *s) {
  // Clamp only display-scale corner radii (38..65 pt, e.g. 47.33/55/62 pt) used by
  // Liquid Glass keyboard platters and full-screen transition layers, leaving smaller
  // control and card radii untouched.
  if (s->width >= 38.0 && s->width <= 65.0 && s->width > g_corner_radius) s->width = g_corner_radius;
  if (s->height >= 38.0 && s->height <= 65.0 && s->height > g_corner_radius) s->height = g_corner_radius;
}

static BOOL isTargetLayerDelegate(id delegate) {
  if (!delegate) return NO;
  const char *name = object_getClassName(delegate);
  if (!name) return NO;
  return strcmp(name, "_UIFloatingBarContainerView") == 0 ||
         strncmp(name, "SBFluidSwitcher", 15) == 0 ||
         strncmp(name, "SBAppSwitcher", 13) == 0;
}

static BOOL isDisplayCornerLayer(id layer) {
  static SEL delegateSel = NULL;
  static SEL superlayerSel = NULL;
  if (!delegateSel) delegateSel = sel_registerName("delegate");
  if (!superlayerSel) superlayerSel = sel_registerName("superlayer");
  id cur = layer;
  for (int i = 0; i < 4 && cur; i++) {
    if (class_respondsToSelector(object_getClass(cur), delegateSel)) {
      id delegate = ((id (*)(id, SEL))objc_msgSend)(cur, delegateSel);
      if (isTargetLayerDelegate(delegate)) return YES;
    }
    if (!class_respondsToSelector(object_getClass(cur), superlayerSel)) break;
    cur = ((id (*)(id, SEL))objc_msgSend)(cur, superlayerSel);
  }
  return NO;
}

static void setCornerRadii(id layer, SEL cmd, CornerQuad q) {
  if (isDisplayCornerLayer(layer)) {
    clampDisplayRadius(&q.c0);
    clampDisplayRadius(&q.c1);
    clampDisplayRadius(&q.c2);
    clampDisplayRadius(&q.c3);
  }
  orig_setCornerRadii(layer, cmd, q);
}

static void hookDoubleGetter(const char *clsName, const char *selName) {
  Class cls = objc_lookUpClass(clsName);
  if (!cls) return;
  SEL sel = sel_registerName(selName);
  if (!hasEncoding(cls, sel, "d16@0:8")) return;
  method_setImplementation(class_getInstanceMethod(cls, sel), (IMP)overrideCornerRadius);
}

static void hookCornerInsetsGetter(const char *clsName, const char *selName) {
  Class cls = objc_lookUpClass(clsName);
  if (!cls) return;
  SEL sel = sel_registerName(selName);
  if (!hasEncoding(cls, sel, "{_UICornerInsets={CGSize=dd}{CGSize=dd}{CGSize=dd}{CGSize=dd}}16@0:8"))
    return;
  method_setImplementation(class_getInstanceMethod(cls, sel), (IMP)overrideCornerQuad);
}

__attribute__((constructor)) static void installCornerRadius(void) {
  const char *env = getenv("IDROID_CORNER_RADIUS");
  if (!env || !*env) return;
  char *end = NULL;
  double val = strtod(env, &end);
  if (end == env || *end != '\0' || val < 0.0 || val > 62.0) return;
  g_corner_radius = val;

  hookDoubleGetter("UIScreen", "_displayCornerRadius");
  hookDoubleGetter("UIScreen", "_displayCornerRadiusIgnoringZoom");
  hookDoubleGetter("UIScreen", "_traitCollectionDisplayCornerRadius");
  hookDoubleGetter("UITraitCollection", "displayCornerRadius");
  hookDoubleGetter("SBFluidSwitcherViewController", "displayCornerRadius");

  hookCornerInsetsGetter("UIWindow", "_sceneSafeAreaCornerInsets");
  hookCornerInsetsGetter("UIWindow", "_normalizedCornerSafeAreaInsets");
  hookCornerInsetsGetter("UIWindow", "_safeAreaCornerInsets");

  if (g_corner_radius <= 4.0) {
    Class sws = objc_lookUpClass("SBAppSwitcherSettings");
    SEL sel = sel_registerName("shouldRoundCornersDuringSwipeUp");
    if (sws && hasEncoding(sws, sel, "B16@0:8"))
      method_setImplementation(class_getInstanceMethod(sws, sel), (IMP)returnNo);
  }

  Class dc = objc_lookUpClass("UISDeviceContext");
  SEL dcSel = sel_registerName("deviceInfoFloatValueForKey:");
  if (dc && hasEncoding(dc, dcSel, "d24@0:8@16")) {
    orig_deviceInfoFloat = (double (*)(id, SEL, id))method_setImplementation(
        class_getInstanceMethod(dc, dcSel), (IMP)deviceInfoFloat);
  }

  Class cal = objc_lookUpClass("CALayer");
  SEL radiiSel = sel_registerName("setCornerRadii:");
  if (cal && hasEncoding(cal, radiiSel,
                         "v80@0:8{CACornerRadii={CGSize=dd}{CGSize=dd}{CGSize=dd}{CGSize=dd}}16")) {
    orig_setCornerRadii = (void (*)(id, SEL, CornerQuad))method_setImplementation(
        class_getInstanceMethod(cal, radiiSel), (IMP)setCornerRadii);
  }
}
