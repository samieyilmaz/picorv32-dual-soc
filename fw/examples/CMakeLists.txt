# Programs; every *.c in an fw/examples/<name>/ directory is linked in and
# built as app_<name> -- no CMake line needed to add a program, just create
# the directory. Each links picorv-sdk (fw/sdk/), which brings in
# picorv-sdk-headers' include dirs transitively.

include("${CMAKE_SOURCE_DIR}/sdk/picorv-sdk.cmake")

file(GLOB EXAMPLE_DIRS ${CMAKE_CURRENT_SOURCE_DIR}/* LIST_DIRECTORIES true)
set(APP_NAMES)
set(APP_TARGETS)
foreach(EXAMPLE_DIR ${EXAMPLE_DIRS})
  if(NOT IS_DIRECTORY ${EXAMPLE_DIR})
    continue()
  endif()
  get_filename_component(APP_NAME ${EXAMPLE_DIR} NAME)
  list(APPEND APP_NAMES ${APP_NAME})
  file(GLOB APP_SRCS ${EXAMPLE_DIR}/*.c)
  picorv_executable(app_${APP_NAME} SOURCES ${APP_SRCS} LIBS picorv-sdk OUTPUT_NAME ${APP_NAME})
  list(APPEND APP_TARGETS app_${APP_NAME})
endforeach()
add_custom_target(examples DEPENDS ${APP_TARGETS})

# Invalid APP must fail with a clear message instead of CMake's generic
# "app_<APP> does not exist".
if(NOT IS_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/${APP}")
  string(REPLACE ";" ", " APP_LIST "${APP_NAMES}")
  message(FATAL_ERROR "APP=${APP} -- no fw/examples/${APP} directory (available: ${APP_LIST})")
endif()

# ---- firmware payload copy (a plain copy of the selected app) --------------

# firmware.elf is a copy of app_${APP}, so .bin/.hex/.dis only redo work when
# the selected image actually changed.
add_custom_command(OUTPUT "${CMAKE_BINARY_DIR}/firmware.elf"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different "$<TARGET_FILE:app_${APP}>" "${CMAKE_BINARY_DIR}/firmware.elf"
    DEPENDS app_${APP} VERBATIM)
add_custom_target(firmware_elf DEPENDS "${CMAKE_BINARY_DIR}/firmware.elf")

picorv_image(firmware "${CMAKE_BINARY_DIR}/firmware.elf" firmware_elf byte)

# ---- simulation image: always blink, regardless of APP ---------------------

file(GLOB BLINK_SRCS ${CMAKE_CURRENT_SOURCE_DIR}/blink/*.c)
picorv_executable(firmware_sim
    SOURCES ${BLINK_SRCS} LIBS picorv-sdk OUTPUT_NAME firmware_sim DEFS ${SIM_DEFS})

picorv_image(firmware_sim "$<TARGET_FILE:firmware_sim>" firmware_sim byte)
