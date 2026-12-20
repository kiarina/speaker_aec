// swift-tools-version: 5.9
// One package for iOS and macOS (sharedDarwinSource).
//
// SpeakerCore is the platform-free core shared by every platform: the mixer,
// the AEC3 C API and the vendored AEC3 (third_party/webrtc-aec3, BSD-3-Clause).
// Android and Windows build the same files through native/CMakeLists.txt.
import PackageDescription

let aec3Paths = [
  "", "api", "base/rtc_base", "base", "base/system_wrappers/include", "audio_processing", "absl",
  "base/jsoncpp/include", "audio_processing/aec3", "audio_processing/resampler", "audio_processing/logging",
  "audio_processing/include", "audio_processing/utility", "rtc_base/experiments", "common_audio",
  "common_audio/third_party/ooura/fft_size_128",
].map { "third_party/webrtc-aec3/src/\($0)" }

let package = Package(
  name: "speaker_aec",
  platforms: [.iOS("15.0"), .macOS("12.0")],
  products: [.library(name: "speaker-aec", targets: ["speaker_aec"])],
  dependencies: [.package(name: "FlutterFramework", path: "../FlutterFramework")],
  targets: [
    .target(
      name: "SpeakerCore",
      path: "Sources/SpeakerCore",
      exclude: [
        "third_party/webrtc-aec3/LICENSE", "third_party/webrtc-aec3/LICENSE.jsoncpp",
        "third_party/webrtc-aec3/PATENTS", "third_party/webrtc-aec3/README.md",
      ],
      publicHeadersPath: "include",
      cSettings: [.define("WEBRTC_POSIX"), .define("WEBRTC_MAC")] + aec3Paths.map { .headerSearchPath($0) },
      cxxSettings: [.define("WEBRTC_POSIX"), .define("WEBRTC_MAC"), .define("AEC_ENGINE_BUILD"),
                    .headerSearchPath("include")] + aec3Paths.map { .headerSearchPath($0) },
      linkerSettings: [.linkedFramework("CoreFoundation")]),
    .target(
      name: "speaker_aec",
      dependencies: ["SpeakerCore", .product(name: "FlutterFramework", package: "FlutterFramework")],
      publicHeadersPath: "include",
      linkerSettings: [.linkedFramework("AVFoundation"),
                       .linkedFramework("CoreAudio", .when(platforms: [.macOS]))]),
  ],
  cxxLanguageStandard: .cxx20)
