add_subdirectory(blink)
add_subdirectory(seg7)
add_subdirectory(switches)
add_subdirectory(muldiv)
add_subdirectory(heap)
add_subdirectory(st7789)
add_subdirectory(audio_dac)
add_subdirectory(slideshow)
add_subdirectory(dualcore)
add_subdirectory(dualslide)

# fw/CMakeLists.txt's "firmware" target depends on this real target, not on
# each example by name -- one line here is still needed per new example
# (see the README's "Adding a program"), but fw/CMakeLists.txt itself never
# has to know their names.
add_custom_target(examples DEPENDS blink_image seg7_image switches_image muldiv_image heap_image st7789_image audio_dac_image slideshow_image dualcore_image dualcore_stop_image dualcore_own_image dualcore_sync_image dualcore_sd_image dualslide_image dualslide_synth_image dualslide_prof_image)
