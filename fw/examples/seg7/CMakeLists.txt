# seg7: 0..9999 decimal counter on the 7-segment display.
#
# Standalone: `cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=../../sdk/cmake/picorv-sdk-toolchain.cmake`
# builds this example alone. Nested inside fw/'s own build (the normal case,
# via fw/examples/CMakeLists.txt's add_subdirectory()), the project() and
# add_subdirectory(sdk) below are skipped/guarded since fw/CMakeLists.txt
# already did both.
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  cmake_minimum_required(VERSION 3.20)
  project(seg7 LANGUAGES C ASM)
endif()

set(PICORV_SDK_PATH "${CMAKE_CURRENT_LIST_DIR}/../../sdk" CACHE PATH
    "Location of the picorv SDK (fw/sdk)")
if(NOT TARGET picorv-sdk)
  add_subdirectory("${PICORV_SDK_PATH}" "${CMAKE_BINARY_DIR}/sdk")
endif()
include("${PICORV_SDK_PATH}/cmake/picorv-sdk.cmake")

set(PICORV_DEVICES_PATH "${CMAKE_CURRENT_LIST_DIR}/../../devices" CACHE PATH
    "Location of the picorv device drivers (fw/devices)")
if(NOT TARGET picorv-devices)
  add_subdirectory("${PICORV_DEVICES_PATH}" "${CMAKE_BINARY_DIR}/devices")
endif()

picorv_executable(app_seg7 SOURCES main.c LIBS picorv-sdk picorv-devices OUTPUT_NAME seg7)
picorv_image(seg7 "$<TARGET_FILE:app_seg7>" app_seg7 byte)
