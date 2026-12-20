# CocoaPods, for apps that do not use Swift Package Manager. The same sources
# as darwin/speaker_aec/Package.swift.
core = 'speaker_aec/Sources/SpeakerCore'
aec3 = "#{core}/third_party/webrtc-aec3/src"
aec3_paths = [
  '', 'api', 'base/rtc_base', 'base', 'base/system_wrappers/include', 'audio_processing', 'absl',
  'base/jsoncpp/include', 'audio_processing/aec3', 'audio_processing/resampler', 'audio_processing/logging',
  'audio_processing/include', 'audio_processing/utility', 'rtc_base/experiments', 'common_audio',
  'common_audio/third_party/ooura/fft_size_128',
].map { |p| "\"${PODS_TARGET_SRCROOT}/#{aec3}/#{p}\"" }

Pod::Spec.new do |s|
  s.name             = 'speaker_aec'
  s.version          = '0.1.0'
  s.summary          = 'One audio output with echo cancellation (AEC3) for Flutter apps.'
  s.description      = <<-DESC
Mixes PCM voices into a speaker the app plays itself (AVAudioEngine) and
cleans the microphone's PCM with WebRTC's AEC3, using exactly what was played
as the reference.
                       DESC
  s.homepage         = 'https://github.com/kiarina/speaker_aec'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'kiarina' => 'kiarinadawa@gmail.com' }
  s.source           = { :path => '.' }
  # AEC3's headers are not source files: CocoaPods would flatten them into
  # one header directory, where aec3/block.h shadows the system's <Block.h>
  # on a case-insensitive file system. They are found through
  # USER_HEADER_SEARCH_PATHS instead.
  s.source_files     = 'speaker_aec/Sources/speaker_aec/**/*.{h,mm}',
                       "#{core}/*.cc", "#{aec3}/**/*.{cc,c,cpp}"
  s.preserve_paths   = "#{core}/include/*.h", "#{aec3}/**/*.h"
  s.public_header_files = 'speaker_aec/Sources/speaker_aec/include/*.h'
  s.ios.dependency 'Flutter'
  s.osx.dependency 'FlutterMacOS'
  s.ios.deployment_target = '15.0'
  s.osx.deployment_target = '12.0'
  s.frameworks = 'AVFoundation', 'CoreFoundation'
  # The plugin is Objective-C++, which does not autolink the Flutter module.
  s.ios.frameworks = 'Flutter'
  s.osx.frameworks = 'CoreAudio', 'FlutterMacOS'
  s.library = 'c++'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++20',
    'GCC_PREPROCESSOR_DEFINITIONS' => '$(inherited) WEBRTC_POSIX=1 WEBRTC_MAC=1 AEC_ENGINE_BUILD=1',
    # Quoted includes only (-iquote), for the same reason.
    'USER_HEADER_SEARCH_PATHS' => (["\"${PODS_TARGET_SRCROOT}/#{core}/include\""] + aec3_paths).join(' '),
    # jsoncpp includes its own headers with angle brackets.
    'HEADER_SEARCH_PATHS' => "\"${PODS_TARGET_SRCROOT}/#{aec3}/base/jsoncpp/include\"",
    'GCC_WARN_INHIBIT_ALL_WARNINGS' => 'YES',
  }
end
