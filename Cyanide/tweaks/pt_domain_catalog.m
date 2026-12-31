//
//  pt_domain_catalog.m
//  Cyanide
//
//  See pt_domain_catalog.h. Domain list: 68 PTDomain subclasses in
//  the iOS 27.0.1 (24A446) binaries (SpringBoard 37, CoverSheet 1,
//  SpringBoardFoundation 5, SpringBoardHome 4, UIKitCore 20,
//  UserNotificationsUIKit 1; _SBTestRecipeDomain excluded, its
//  settings are empty). UIKit domains only affect UIKit inside
//  SpringBoard; their Swift settings rendering is unverified.
//

#import "pt_domain_catalog.h"

#import <string.h>

static const PTDomainInfo kPTDomains[] = {
    { "CSLockScreenDomain", NULL, PTDomainGroupOtherFrameworks, false },
    { "NCUNUIKitPrototypeDomain", NULL, PTDomainGroupOtherFrameworks, false },
    { "SBActionHardwareButtonDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBAlwaysOnDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBAmbientDomain", "Ambient", PTDomainGroupSpringBoard, true },
    { "SBAppSwitcherDomain", "App Switcher", PTDomainGroupSpringBoard, true },
    { "SBApplicationSceneRemovalAnimationDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBAssistantIslandDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBBannerTransitionDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBCameraHardwareButtonDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBCaptureApplicationDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBCaptureButtonDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBDeviceMotionEffectDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBDynamicFlashlightDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBElasticHUDDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBExternalDisplaySettingsDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBFHomeGrabberDomain", NULL, PTDomainGroupOtherFrameworks, false },
    { "SBFLegibilityDomain", NULL, PTDomainGroupOtherFrameworks, false },
    { "SBFSiriDomain", NULL, PTDomainGroupOtherFrameworks, false },
    { "SBFTodayGestureDomain", NULL, PTDomainGroupOtherFrameworks, false },
    { "SBFWakeAnimationDomain", NULL, PTDomainGroupOtherFrameworks, false },
    { "SBHCredenzaDomain", NULL, PTDomainGroupOtherFrameworks, false },
    { "SBHDisplayDomain", NULL, PTDomainGroupOtherFrameworks, false },
    { "SBHFloatingDockDomain", NULL, PTDomainGroupOtherFrameworks, false },
    { "SBHHomeScreenDomain", NULL, PTDomainGroupOtherFrameworks, false },
    { "SBHUDDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBHardwareButtonHintPrototypeDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBHomeGestureDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBIdleTimerDomain", "Idle Timer", PTDomainGroupSpringBoard, true },
    { "SBInCallDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBIndirectPanGestureDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBInteractiveScreenshotDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBLiveActivityDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBMedusaDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBMenuBarDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBPIPSettingsDomain", "Picture in Picture", PTDomainGroupSpringBoard, true },
    { "SBProximityDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBReachabilityDomain", "Reachability", PTDomainGroupSpringBoard, true },
    { "SBRecordingIndicatorDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBScreenLongevityDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBScreenSharingOverlayUIDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBSpotlightDomain", "Spotlight", PTDomainGroupSpringBoard, true },
    { "SBSystemActionDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBSystemAnimationDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBSystemApertureDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBSystemGesturesDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBSystemNotesSettingsDomain", NULL, PTDomainGroupSpringBoard, false },
    { "SBSystemUISceneDomain", NULL, PTDomainGroupSpringBoard, false },
    { "_TtC5UIKit20PocketSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_TtC5UIKit24_UIToolbarSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_TtC5UIKit30_UINavigationBarSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_TtC5UIKit31_UITabCrossFadeTransitionDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_TtC5UIKit31_UIZoomTransitionSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_TtC5UIKit32_UIFlexInteractionSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_TtC5UIKit32_UITabBarAnimationSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_TtC5UIKit35_UIDismissInteractionSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UIActivityIndicatorSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UIButtonSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UIDictationSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UIFluidNavigationTransitionsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UIFluidSliderSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UIHDRSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UIKBFeedbackGeneratorDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UIPointerSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UISceneLiveResizePrototypeSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UITopSearchTransitionDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UITypeSelectTimeoutSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
    { "_UIWindowSceneActivationSettingsDomain", NULL, PTDomainGroupUIKitInSpringBoard, false },
};

static const PTCuratedProperty kPTCuratedProperties[] = {
    // SpringBoard root: SBRootSettings has exactly one property path.
    { "", "attentionAwarenessSettings", "shouldUseAttentionSensor", 'B',
      "Use Attention Sensor", NULL },
    // Reachability (SBReachabilitySettings).
    { "SBReachabilityDomain", NULL, "allowOnAllDevices", 'B',
      "Allow Reachability on All Devices",
      "Effect on this hardware is unverified." },
    { "SBReachabilityDomain", NULL, "yOffsetFactor", 'd',
      "Reachability Y Offset Factor", NULL },
    // Idle timer (SBIdleTimerSettings).
    { "SBIdleTimerDomain", NULL, "disableIdleTimer", 'B',
      "Disable Idle Timer",
      "Overlaps stock Auto-Lock; which wins is unknown." },
    { "SBIdleTimerDomain", NULL, "overrideIdleTimer", 'B',
      "Override Idle Timer",
      "Overlaps stock Auto-Lock; which wins is unknown." },
    { "SBIdleTimerDomain", NULL, "durationInterval", 'd',
      "Idle Timer Duration", NULL },
    // Picture in Picture (SBPIPInteractionSettings).
    { "SBPIPSettingsDomain", "interactionSettings", "stashingEnabled", 'B',
      "PiP Stashing", NULL },
    { "SBPIPSettingsDomain", "interactionSettings",
      "alwaysStartAtSmallestSize", 'B',
      "PiP Always Starts at Smallest Size", NULL },
    { "SBPIPSettingsDomain", "interactionSettings", "panGestureEnabled", 'B',
      "PiP Pan Gesture", NULL },
    { "SBPIPSettingsDomain", "interactionSettings", "pinchGestureEnabled", 'B',
      "PiP Pinch Gesture", NULL },
    { "SBPIPSettingsDomain", "interactionSettings",
      "rotationGestureEnabled", 'B',
      "PiP Rotation Gesture", NULL },
    { "SBPIPSettingsDomain", "interactionSettings",
      "shouldStashOnTransitionToSwitcher", 'B',
      "Stash PiP on Switcher Transition", NULL },
    { "SBPIPSettingsDomain", "interactionSettings",
      "shouldStashOnTransitionToHomescreen", 'B',
      "Stash PiP on Home Screen Transition", NULL },
    { "SBPIPSettingsDomain", "interactionSettings",
      "defaultContentSizeResetTimeout", 'd',
      "PiP Content Size Reset Timeout", NULL },
    { "SBPIPSettingsDomain", "interactionSettings",
      "inFlightHitTestPadding", 'd',
      "PiP In-Flight Hit Test Padding", NULL },
    // App Switcher (SBAppSwitcherSettings). simplicityOptions itself
    // is derived (Tq,D) and is never curated; only its bool leaves are.
    { "SBAppSwitcherDomain", NULL, "showFloats", 'B',
      "Switcher Show Floats", NULL },
    { "SBAppSwitcherDomain", NULL, "simplicityOptionNoLabels", 'B',
      "Minimal Switcher: No Labels", NULL },
    { "SBAppSwitcherDomain", NULL, "simplicityOptionNoIcons", 'B',
      "Minimal Switcher: No Icons", NULL },
    { "SBAppSwitcherDomain", NULL, "simplicityOptionNoBlurs", 'B',
      "Minimal Switcher: No Blurs", NULL },
    { "SBAppSwitcherDomain", NULL, "simplicityOptionNoShadows", 'B',
      "Minimal Switcher: No Shadows", NULL },
    { "SBAppSwitcherDomain", NULL, "simplicityOptionNoControlCenter", 'B',
      "Minimal Switcher: No Control Center", NULL },
    { "SBAppSwitcherDomain", NULL, "simplicityOptionNoSnapshots", 'B',
      "Minimal Switcher: No Snapshots", NULL },
    { "SBAppSwitcherDomain", NULL, "simplicityOptionNoCrossfade", 'B',
      "Minimal Switcher: No Crossfade", NULL },
    { "SBAppSwitcherDomain", NULL, "simplicityOptionNoSnapshotBkg", 'B',
      "Minimal Switcher: No Snapshot Background", NULL },
    { "SBAppSwitcherDomain", NULL, "gridSwitcherPageScale", 'd',
      "Grid Switcher Page Scale", NULL },
    { "SBAppSwitcherDomain", NULL, "deckSwitcherPageScale", 'd',
      "Deck Switcher Page Scale", NULL },
    { "SBAppSwitcherDomain", "centerWindowSizingSettings",
      "useCustomSizingForNewWindows", 'B',
      "Custom Sizing for New Windows",
      "Stage Manager writes neighbouring windowing geometry." },
    // Ambient (SBAmbientSettings). idleTimerDuration is an enum
    // (Tq) and stays out until its values are known.
    { "SBAmbientDomain", NULL, "enableSuppression", 'B',
      "Ambient Suppression", NULL },
    // Spotlight (SBSpotlightSettings): only the legible double;
    // the rest of the domain is rubberbanding.
    { "SBSpotlightDomain", NULL, "minTranslationToShowSpotlight", 'd',
      "Spotlight Show Threshold", NULL },
};

size_t pt_domain_catalog_count(void)
{
    return sizeof(kPTDomains) / sizeof(kPTDomains[0]);
}

const PTDomainInfo *pt_domain_catalog_at(size_t index)
{
    return index < pt_domain_catalog_count() ? &kPTDomains[index] : NULL;
}

const PTDomainInfo *pt_domain_catalog_find(const char *className)
{
    if (!className || !className[0]) return NULL;
    for (size_t i = 0; i < pt_domain_catalog_count(); i++)
        if (!strcmp(kPTDomains[i].className, className))
            return &kPTDomains[i];
    return NULL;
}

const char *pt_domain_group_title(PTDomainGroup group)
{
    switch (group) {
    case PTDomainGroupSpringBoard: return "SpringBoard";
    case PTDomainGroupOtherFrameworks: return "Other frameworks";
    case PTDomainGroupUIKitInSpringBoard: return "UIKit in SpringBoard";
    default: return "Other";
    }
}

const char *pt_domain_display_name(const char *className)
{
    if (!className || !className[0]) return "SpringBoard root settings";
    const PTDomainInfo *info = pt_domain_catalog_find(className);
    return info && info->friendlyName ? info->friendlyName : className;
}

size_t pt_curated_property_count(void)
{
    return sizeof(kPTCuratedProperties) / sizeof(kPTCuratedProperties[0]);
}

const PTCuratedProperty *pt_curated_property_at(size_t index)
{
    return index < pt_curated_property_count()
        ? &kPTCuratedProperties[index] : NULL;
}
