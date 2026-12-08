// swift-tools-version:5.10
import PackageDescription

/// llama.cpp static libraries built by Scripts/build-llama.sh.
let llamaLib = Context.packageDirectory + "/Vendor/llama/lib"
/// whisper.cpp dylib built by Scripts/build-whisper.sh (bundled into Contents/Frameworks by build.sh).
let whisperLib = Context.packageDirectory + "/Vendor/whisper/lib"

let package = Package(
    name: "KeyNav",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CLlama", path: "Sources/CLlama"),
        .systemLibrary(name: "CWhisper", path: "Sources/CWhisper"),
        .executableTarget(
            name: "KeyNav",
            dependencies: ["CLlama", "CWhisper"],
            path: "Sources/KeyNav",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("WebKit"),
                // llama.cpp (Metal GPU, Accelerate BLAS, C++ runtime)
                .unsafeFlags(["-L", llamaLib, "-L", whisperLib,
                              "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                              "-Xlinker", "-rpath", "-Xlinker", whisperLib]),
                .linkedLibrary("llama"),
                .linkedLibrary("ggml"),
                .linkedLibrary("ggml-base"),
                .linkedLibrary("ggml-cpu"),
                .linkedLibrary("ggml-metal"),
                .linkedLibrary("ggml-blas"),
                .linkedLibrary("c++"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Foundation"),
            ]
        ),
        .testTarget(name: "KeyNavTests", dependencies: ["KeyNav"], path: "Tests/KeyNavTests",
                    linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", whisperLib])]),
    ]
)
