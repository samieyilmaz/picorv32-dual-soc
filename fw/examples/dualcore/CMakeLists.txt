# dualcore: the first two-core program (main.c), plus four test images,
# dualcore_stop (stop_test.c: stopping core 1 mid-transfer), dualcore_own
# (own_test.c: peripheral ownership, interrupt routing, the GPIO aliases),
# dualcore_sync (sync_test.c: the upper API layer -- mutex, semaphore, queue,
# message pool, log ring) and dualcore_sd (sd_test.c: the real SD driver
# against a modelled card, through the SPI block's burst path) -- all five
# run on the real SoC under `make simdual` (sim/tb_dual.v).
#
# Standalone: `cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=../../sdk/picorv-sdk-toolchain.cmake`
# builds this example alone. Nested inside fw/'s own build (the normal case,
# via fw/examples/CMakeLists.txt's add_subdirectory()), the project() and
# add_subdirectory(sdk) below are skipped/guarded since fw/CMakeLists.txt
# already did both.
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  cmake_minimum_required(VERSION 3.20)
  project(dualcore LANGUAGES C ASM)
endif()

set(PICORV_SDK_PATH "${CMAKE_CURRENT_LIST_DIR}/../../sdk" CACHE PATH
    "Location of the picorv SDK (fw/sdk)")
if(NOT TARGET picorv-sdk)
  add_subdirectory("${PICORV_SDK_PATH}" "${CMAKE_BINARY_DIR}/sdk")
endif()
include("${PICORV_SDK_PATH}/picorv-sdk.cmake")

picorv_executable(app_dualcore SOURCES main.c LIBS picorv-sdk OUTPUT_NAME dualcore)
picorv_image(dualcore "$<TARGET_FILE:app_dualcore>" app_dualcore byte)

picorv_executable(app_dualcore_stop SOURCES stop_test.c LIBS picorv-sdk OUTPUT_NAME dualcore_stop)
picorv_image(dualcore_stop "$<TARGET_FILE:app_dualcore_stop>" app_dualcore_stop byte)

picorv_executable(app_dualcore_own SOURCES own_test.c LIBS picorv-sdk OUTPUT_NAME dualcore_own)
picorv_image(dualcore_own "$<TARGET_FILE:app_dualcore_own>" app_dualcore_own byte)

picorv_executable(app_dualcore_sync SOURCES sync_test.c LIBS picorv-sdk OUTPUT_NAME dualcore_sync)
picorv_image(dualcore_sync "$<TARGET_FILE:app_dualcore_sync>" app_dualcore_sync byte)

# dualcore_sd needs the SD driver, which lives in picorv-devices.
picorv_executable(app_dualcore_sd SOURCES sd_test.c LIBS picorv-sdk picorv-devices OUTPUT_NAME dualcore_sd)
picorv_image(dualcore_sd "$<TARGET_FILE:app_dualcore_sd>" app_dualcore_sd byte)
