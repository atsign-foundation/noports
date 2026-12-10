# Host-run tests for the NoPorts library's plain-C modules
cmake_minimum_required(VERSION 3.19)
project(noports_arduino_host_tests LANGUAGES C CXX)

set(CMAKE_C_STANDARD 99)
set(CMAKE_CXX_STANDARD 11)
enable_testing()

add_executable(test_policy_limits test_policy_limits.c ${CMAKE_CURRENT_LIST_DIR}/../src/noports_policy_limits.c)
target_include_directories(test_policy_limits PRIVATE ${CMAKE_CURRENT_LIST_DIR}/../src
                                                     ${CMAKE_CURRENT_LIST_DIR}/../../../../c/sshnpd/tests)
target_compile_definitions(
  test_policy_limits PRIVATE
  DEVICE_GRANTS_FEATURE="${CMAKE_CURRENT_LIST_DIR}/../../../../../features/device_grants/device_grants.feature")
add_test(NAME test_policy_limits COMMAND test_policy_limits)

add_executable(test_config test_config.cpp ${CMAKE_CURRENT_LIST_DIR}/../src/noports_policy_limits.c)
target_include_directories(test_config PRIVATE ${CMAKE_CURRENT_LIST_DIR}/../src ${CMAKE_CURRENT_LIST_DIR}/stubs)
add_test(NAME test_config COMMAND test_config)

add_executable(test_monitor_filter test_monitor_filter.c ${CMAKE_CURRENT_LIST_DIR}/../src/noports_monitor_filter.c)
target_include_directories(test_monitor_filter PRIVATE ${CMAKE_CURRENT_LIST_DIR}/../src)
add_test(NAME test_monitor_filter COMMAND test_monitor_filter)

# The C daemon's unit tests cover the enrollment signature check for both daemons
add_test(NAME enrollment_signature_copy_check
         COMMAND ${CMAKE_CURRENT_LIST_DIR}/enrollment_signature_copy_check.sh
                 ${CMAKE_CURRENT_LIST_DIR}/../../../../c/sshnpd/src/enrollment_signature.c
                 ${CMAKE_CURRENT_LIST_DIR}/../src/noports_enrollment_signature.c)

# The atServer evaluates the monitor filter with Dart's RegExp
option(NOPORTS_REQUIRE_DART "Fail when dart is missing for the monitor filter check" OFF)
find_program(DART_EXECUTABLE dart)
if(DART_EXECUTABLE)
  # NOTE: an empty package config keeps dart from resolving the repo root's pubspec
  file(WRITE ${CMAKE_CURRENT_BINARY_DIR}/empty_package_config.json "{\"configVersion\":2,\"packages\":[]}")
  add_test(NAME monitor_filter_regexp_check
           COMMAND ${DART_EXECUTABLE} --packages=${CMAKE_CURRENT_BINARY_DIR}/empty_package_config.json
                   ${CMAKE_CURRENT_LIST_DIR}/monitor_filter_regexp_check.dart $<TARGET_FILE:test_monitor_filter>)
  set_tests_properties(monitor_filter_regexp_check PROPERTIES TIMEOUT 30)
elseif(NOPORTS_REQUIRE_DART)
  message(FATAL_ERROR "dart not found, and NOPORTS_REQUIRE_DART is on")
else()
  message(WARNING "dart not found: the monitor filter regexp check is not registered")
endif()
