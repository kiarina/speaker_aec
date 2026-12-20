# The shared native core for the CMake builds (Android, Windows and the mixer
# probe): the mixer, the AEC3 C API and the vendored AEC3, as one shared
# library `aec_engine`.
#
# The sources live once, in darwin/speaker_aec/Sources/SpeakerCore, because
# Swift Package Manager only compiles files inside its package. Android
# (android/src/main/cpp/CMakeLists.txt) and Windows (windows/CMakeLists.txt)
# add this directory and build the same files.
cmake_minimum_required(VERSION 3.16)
project(aec_engine LANGUAGES C CXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

set(SPEAKER_CORE "${CMAKE_CURRENT_LIST_DIR}/../darwin/speaker_aec/Sources/SpeakerCore")
set(AEC_CORE "${SPEAKER_CORE}/third_party/webrtc-aec3/src")
if(NOT EXISTS "${AEC_CORE}/api/echo_canceller3_factory.h")
  message(FATAL_ERROR "AEC3 sources missing in ${AEC_CORE}")
endif()

# Architecture-specific files guard themselves (#if on the target
# architecture), so the same list builds everywhere.
file(GLOB_RECURSE AEC_SOURCES CONFIGURE_DEPENDS "${AEC_CORE}/*.cc" "${AEC_CORE}/*.c" "${AEC_CORE}/*.cpp")
add_library(aec_engine SHARED
  "${SPEAKER_CORE}/aec_engine.cc" "${SPEAKER_CORE}/speaker_mixer.cc" ${AEC_SOURCES})
target_compile_definitions(aec_engine PRIVATE AEC_ENGINE_BUILD)
target_include_directories(aec_engine PUBLIC "${SPEAKER_CORE}/include" PRIVATE
  "${AEC_CORE}" "${AEC_CORE}/api" "${AEC_CORE}/base/rtc_base" "${AEC_CORE}/base"
  "${AEC_CORE}/base/system_wrappers/include" "${AEC_CORE}/audio_processing" "${AEC_CORE}/absl"
  "${AEC_CORE}/base/jsoncpp/include" "${AEC_CORE}/audio_processing/aec3"
  "${AEC_CORE}/audio_processing/resampler" "${AEC_CORE}/audio_processing/logging"
  "${AEC_CORE}/audio_processing/include" "${AEC_CORE}/audio_processing/utility"
  "${AEC_CORE}/rtc_base/experiments" "${AEC_CORE}/common_audio"
  "${AEC_CORE}/common_audio/third_party/ooura/fft_size_128")
if(WIN32)
  target_compile_definitions(aec_engine PRIVATE WEBRTC_WIN NOMINMAX WIN32_LEAN_AND_MEAN)
  if(MSVC)
    target_compile_options(aec_engine PRIVATE /utf-8)
  endif()
  target_link_libraries(aec_engine PRIVATE winmm)
else()
  target_compile_definitions(aec_engine PRIVATE WEBRTC_POSIX)
  if(APPLE)
    target_compile_definitions(aec_engine PRIVATE WEBRTC_MAC)
    target_link_libraries(aec_engine PRIVATE "-framework CoreFoundation")
  elseif(ANDROID)
    target_compile_definitions(aec_engine PRIVATE WEBRTC_LINUX WEBRTC_ANDROID)
    target_link_libraries(aec_engine PRIVATE log)
  else()
    target_compile_definitions(aec_engine PRIVATE WEBRTC_LINUX)
  endif()
endif()
# Upstream's own deprecation markers: noise, not a problem of this build.
set(AEC_QUIET "")
if(NOT MSVC)
  list(APPEND AEC_QUIET -Wno-deprecated-declarations)
  if(CMAKE_CXX_COMPILER_ID MATCHES "Clang")
    list(APPEND AEC_QUIET -Wno-deprecated-volatile)
  endif()
  set_source_files_properties(${AEC_SOURCES} PROPERTIES COMPILE_OPTIONS "${AEC_QUIET}")
endif()
# Clang compiles the AVX2 files for AVX2 by a pragma in each file; GCC needs
# the flags. MSVC needs none.
if(NOT MSVC AND CMAKE_SYSTEM_PROCESSOR MATCHES "x86_64|AMD64|amd64")
  foreach(SOURCE ${AEC_SOURCES})
    if(SOURCE MATCHES "_avx2\\.cc$")
      set_source_files_properties(${SOURCE} PROPERTIES COMPILE_OPTIONS "${AEC_QUIET};-mavx2;-mfma")
    endif()
  endforeach()
endif()

# A hardware-free check of the mixer and its echo cancellation (tool/mixer_probe.sh).
option(AEC_BUILD_PROBE "Build the hardware-free mixer probe" OFF)
if(AEC_BUILD_PROBE)
  add_executable(mixer_probe mixer_probe.cc)
  target_link_libraries(mixer_probe PRIVATE aec_engine)
endif()
