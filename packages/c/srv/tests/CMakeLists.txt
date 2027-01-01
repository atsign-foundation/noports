# loop through every .c file in this directory
file(GLOB_RECURSE files ${CMAKE_CURRENT_LIST_DIR}/test_*.c)
list(FILTER files EXCLUDE REGEX "/test_tunnel_records\\.c$")

foreach(file ${files})
  # ${filename} - without `.c`
  get_filename_component(filename ${file} NAME)
  string(REPLACE ".c" "" filename ${filename})

  add_executable(${filename} ${file})
  target_link_libraries(${filename} PRIVATE
    srv-lib
    argparse::argparse-static
    atchops
    atlogger
  )
  add_test(NAME ${filename} COMMAND $<TARGET_FILE:${filename}>)
endforeach()

# The tunnel record tests run as one process per part so that each stays well
# inside the ctest timeout, and again with the ratchet every 4 records
set(TUNNEL_VECTORS_JSON "${CMAKE_CURRENT_LIST_DIR}/../../../../features/tunnel_cipher_negotiation/vectors.json")
add_executable(test_tunnel_records ${CMAKE_CURRENT_LIST_DIR}/test_tunnel_records.c)
target_link_libraries(test_tunnel_records PRIVATE srv-lib atchops atlogger)
target_compile_definitions(test_tunnel_records PRIVATE TUNNEL_VECTORS_JSON="${TUNNEL_VECTORS_JSON}")
add_test(NAME test_tunnel_records_streams COMMAND $<TARGET_FILE:test_tunnel_records> streams)
foreach(cipher aes256gcm chacha20poly1305)
  add_test(NAME test_tunnel_records_vectors_${cipher} COMMAND $<TARGET_FILE:test_tunnel_records> vectors ${cipher})
  set_tests_properties(test_tunnel_records_vectors_${cipher} PROPERTIES SKIP_RETURN_CODE 77)
endforeach()

add_executable(test_tunnel_records_interval4 ${CMAKE_CURRENT_LIST_DIR}/test_tunnel_records.c
                                             ${CMAKE_CURRENT_LIST_DIR}/../src/tunnel_records.c)
target_include_directories(test_tunnel_records_interval4 PRIVATE ${SRV_INCLUDE_DIR} ${include_dirs})
target_link_libraries(test_tunnel_records_interval4 PRIVATE ${link_libs})
target_compile_definitions(test_tunnel_records_interval4 PRIVATE TUNNEL_VECTORS_JSON="${TUNNEL_VECTORS_JSON}"
                                                                 TUNNEL_RECORDS_PER_KEY=4)
add_test(NAME test_tunnel_records_interval4 COMMAND $<TARGET_FILE:test_tunnel_records_interval4>)
