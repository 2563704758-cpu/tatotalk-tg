load("@rules_cc//cc:objc_library.bzl", "objc_library")
load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

filegroup(
    name = "TerminusTemplates",
    srcs = glob(["Terminus/resources/*"]),
    visibility = ["//visibility:public"],
)

objc_library(
    name = "TatoTalkEscape",
    module_name = "TatoTalkEscape",
    enable_modules = True,
    visibility = ["//visibility:public"],
    srcs = glob(["Escape/*.m"]),
    hdrs = glob(["Escape/*.h"]),
    sdk_frameworks = [
        "Foundation",
        "UIKit",
        "Security",
    ],
)

objc_library(
    name = "TatoTalkTerminus",
    module_name = "TatoTalkTerminus",
    enable_modules = True,
    visibility = ["//visibility:public"],
    srcs = glob([
        "Terminus/kaslr/*.c",
        "Terminus/krw/*.m",
        "Terminus/third_party_libgrabkernel2/src/*.m",
        "Terminus/third_party_partial/src/*.m",
    ]),
    hdrs = glob([
        "Terminus/kaslr/*.h",
        "Terminus/krw/*.h",
        "Terminus/third_party_libgrabkernel2/include/*.h",
        "Terminus/third_party_partial/include/*.h",
    ]),
    includes = [
        "Terminus/kaslr",
        "Terminus/krw",
        "Terminus/third_party_libgrabkernel2/include",
        "Terminus/third_party_partial/include",
    ],
    sdk_frameworks = [
        "Foundation",
    ],
    linkopts = ["-lcompression", "-lz"],
)

objc_library(
    name = "TatoTalkRemoteCall",
    module_name = "TatoTalkRemoteCall",
    enable_modules = True,
    visibility = ["//visibility:public"],
    srcs = glob([
        "Terminus/RemoteCall/*.m",
        "Terminus/RemoteCall/remotecall/*.m",
    ]),
    hdrs = glob([
        "Terminus/RemoteCall/*.h",
        "Terminus/RemoteCall/remotecall/*.h",
    ]),
    includes = [
        "Terminus/RemoteCall",
        "Terminus/RemoteCall/remotecall",
        "Terminus/krw",
        "Terminus/kaslr",
    ],
    deps = [":TatoTalkTerminus"],
    sdk_frameworks = [
        "Foundation",
        "UIKit",
    ],
)

swift_library(
    name = "TatoTalkLib",
    module_name = "TatoTalk",
    visibility = ["//visibility:public"],
    srcs = glob(["*.swift"]),
    deps = [":TatoTalkEscape", ":TatoTalkFrameworks", ":TatoTalkTerminus", ":TatoTalkRemoteCall"],
)

objc_library(
    name = "TatoTalkFrameworks",
    visibility = ["//visibility:public"],
    sdk_frameworks = [
        "Foundation",
        "UIKit",
        "SwiftUI",
        "Combine",
        "CoreLocation",
        "CoreBluetooth",
        "CoreNFC",
        "Contacts",
        "Photos",
        "EventKit",
        "CoreMotion",
        "HealthKit",
        "Network",
        "AppTrackingTransparency",
        "AdSupport",
        "CoreTelephony",
        "AVFoundation",
        "UserNotifications",
        "JavaScriptCore",
        "LocalAuthentication",
        "MediaPlayer",
        "Speech",
        "ReplayKit",
        "CoreImage",
        "CoreGraphics",
        "Security",
        "CFNetwork",
        "CoreServices",
        "UniformTypeIdentifiers",
        "Vision",
        "CryptoKit",
    ],
)
