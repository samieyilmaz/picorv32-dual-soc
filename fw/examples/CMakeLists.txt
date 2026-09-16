add_subdirectory(blink)
add_subdirectory(seg7)
add_subdirectory(switches)
add_subdirectory(muldiv)
add_subdirectory(heap)

# fw/CMakeLists.txt's "firmware" target depends on this real target, not on
# each example by name -- one line here is still needed per new example
# (see the README's "Adding a program"), but fw/CMakeLists.txt itself never
# has to know their names.
add_custom_target(examples DEPENDS blink_image seg7_image switches_image muldiv_image heap_image)