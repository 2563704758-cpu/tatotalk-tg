load("@rules_cc//cc:objc_library.bzl", "objc_library")
load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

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
    linkopts = ["-lxpc"],
)

swift_library(
    name = "TatoTalkLib",
    module_name = "TatoTalk",
    visibility = ["//visibility:public"],
    srcs = glob(["*.swift"]),
    deps = [":TatoTalkEscape"],
)
