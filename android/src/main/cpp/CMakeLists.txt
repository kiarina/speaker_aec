cmake_minimum_required(VERSION 3.22)
project(speaker_aec_android LANGUAGES C CXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
# The shared core (mixer, AEC3 C API, vendored AEC3): the same sources the
# Apple and Windows builds use.
add_subdirectory("${CMAKE_CURRENT_LIST_DIR}/../../../../native" "${CMAKE_CURRENT_BINARY_DIR}/aec_engine")
add_library(speaker_aec_android SHARED speaker_aec_jni.cc)
target_link_libraries(speaker_aec_android PRIVATE aec_engine log)
# AEC3 ships Android and Linux CPU probes defining the same symbol. Android
# uses the NDK's cpufeatures implementation.
get_target_property(AEC_SOURCES aec_engine SOURCES)
list(FILTER AEC_SOURCES EXCLUDE REGEX ".*/cpu_features_linux\\.c$")
set_property(TARGET aec_engine PROPERTY SOURCES "${AEC_SOURCES}")
target_sources(aec_engine PRIVATE "${ANDROID_NDK}/sources/android/cpufeatures/cpu-features.c")
target_include_directories(aec_engine PRIVATE "${ANDROID_NDK}/sources/android/cpufeatures")
# Keep AEC3's C helpers private too: the namespace renaming covers C++ only.
target_compile_options(aec_engine PRIVATE -fvisibility=hidden -fvisibility-inlines-hidden)
target_link_options(aec_engine PRIVATE "-Wl,--exclude-libs,ALL")
