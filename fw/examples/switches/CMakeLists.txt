# switches: switch->LED mirror + button demo for the gpio_in blocks.
#
# Standalone: `cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=../../sdk/cmake/picorv-sdk-toolchain.cmake`
# builds this example alone. Nested inside fw/'s own build (the normal case,
# via fw/examples/CMakeLists.txt's add_subdirectory()), the project() and
# add_subdirectory(sdk) below are skipped/guarded since fw/CMakeLists.txt
# already did both.
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  cmake_minimum_required(VERSION 3.20)
  project(switches LANGUAGES C ASM)
endif()

set(PICORV_SDK_PATH "${CMAKE_CURRENT_LIST_DIR}/../../sdk" CACHE PATH
    "Location of the picorv SDK (fw/sdk)")
if(NOT TARGET picorv-sdk)
  add_subdirectory("${PICORV_SDK_PATH}" "${CMAKE_BINARY_DIR}/sdk")
endif()
include("${PICORV_SDK_PATH}/cmake/picorv-sdk.cmake")

picorv_executable(app_switches SOURCES main.c LIBS picorv-sdk OUTPUT_NAME switches)
picorv_image(switches "$<TARGET_FILE:app_switches>" app_switches byte)
