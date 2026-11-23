# st7789: static demo for the ST7789 display driver on Pmod JA.
#
# Standalone: `cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=../../sdk/cmake/picorv-sdk-toolchain.cmake`
# builds this example alone. Nested inside fw/'s own build (the normal case,
# via fw/examples/CMakeLists.txt's add_subdirectory()), the project() and
# add_subdirectory(sdk) below are skipped/guarded since fw/CMakeLists.txt
# already did both.
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  cmake_minimum_required(VERSION 3.20)
  project(st7789 LANGUAGES C ASM)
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

picorv_executable(app_st7789 SOURCES main.c LIBS picorv-sdk picorv-devices OUTPUT_NAME st7789)

picorv_image(st7789 "$<TARGET_FILE:app_st7789>" app_st7789 byte)
