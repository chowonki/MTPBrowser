// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MTPBrowser",
    defaultLocalization: "ko",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "MTPBrowser", targets: ["MTPBrowser"])
    ],
    targets: [
        // libusb 1.0.27 (LGPL-2.1) — vendored so the app has no Homebrew dependency.
        .target(
            name: "CLibUSB",
            path: "Sources/CLibUSB",
            exclude: ["COPYING.LGPL"],
            sources: [
                "libusb/core.c",
                "libusb/descriptor.c",
                "libusb/hotplug.c",
                "libusb/io.c",
                "libusb/strerror.c",
                "libusb/sync.c",
                "libusb/os/darwin_usb.c",
                "libusb/os/events_posix.c",
                "libusb/os/threads_posix.c",
            ],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("libusb"),
                .headerSearchPath("libusb/os"),
                .unsafeFlags(["-w"]),
            ],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
                .linkedLibrary("objc"),
            ]
        ),
        .target(
            name: "MTPKit",
            dependencies: ["CLibUSB"],
            path: "Sources/MTPKit"
        ),
        .executableTarget(
            name: "MTPBrowser",
            dependencies: ["MTPKit"],
            path: "Sources/MTPBrowser"
        ),
    ]
)
