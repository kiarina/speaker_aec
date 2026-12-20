cmake_minimum_required(VERSION 3.16)
project(speaker_aec LANGUAGES CXX)
set(PLUGIN_NAME speaker_aec_plugin)
# The shared core (mixer, AEC3 C API and the vendored AEC3, BSD-3-Clause) as
# its own DLL, built from the same sources as the other platforms
# (native/CMakeLists.txt).
add_subdirectory("${CMAKE_CURRENT_SOURCE_DIR}/../native" "${CMAKE_CURRENT_BINARY_DIR}/aec_engine")
add_library(${PLUGIN_NAME} SHARED
  speaker_aec_plugin.cpp windows_playout.cpp windows_playout.h
  include/speaker_aec/speaker_aec_plugin_c_api.h)
apply_standard_settings(${PLUGIN_NAME})
set_target_properties(${PLUGIN_NAME} PROPERTIES CXX_VISIBILITY_PRESET hidden)
target_compile_features(${PLUGIN_NAME} PRIVATE cxx_std_20)
target_compile_definitions(${PLUGIN_NAME} PRIVATE FLUTTER_PLUGIN_IMPL NOMINMAX)
target_compile_options(${PLUGIN_NAME} PRIVATE /utf-8)
target_include_directories(${PLUGIN_NAME} INTERFACE "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_link_libraries(${PLUGIN_NAME} PRIVATE flutter flutter_wrapper_plugin aec_engine ole32 avrt uuid propsys)
set(speaker_aec_bundled_libraries "$<TARGET_FILE:aec_engine>" PARENT_SCOPE)
