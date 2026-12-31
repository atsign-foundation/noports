file(GLOB_RECURSE files ${CMAKE_CURRENT_LIST_DIR}/test_*.c)
foreach(file ${files})
  # ${filename} - without `.c`
  get_filename_component(filename ${file} NAME)
  string(REPLACE ".c" "" filename ${filename})

  add_executable(${filename} ${file})
  target_link_libraries(
    ${filename}
    PRIVATE sshnpd-lib srv-lib argparse::argparse-static atlogger atclient ${CMAKE_DL_LIBS}
  )
  target_compile_definitions(
    ${filename} PRIVATE DEVICE_GRANTS_FEATURE="${CMAKE_CURRENT_LIST_DIR}/../../../../features/device_grants/device_grants.feature"
  )
  add_test(NAME ${filename} COMMAND $<TARGET_FILE:${filename}>)
endforeach()

target_compile_definitions(test_sshnpd_params PRIVATE SSHNPD_BINARY="$<TARGET_FILE:sshnpd>")
add_dependencies(test_sshnpd_params sshnpd)
