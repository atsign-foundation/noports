option(NOPORTS_ATSDK_PATH "Local atsdk path" OFF)
if(NOT atsdk_FOUND)
  message(STATUS "[atsdk] fetching package...")
  include(FetchContent)
  if(NOPORTS_ATSDK_PATH)
    FetchContent_Declare(
      atsdk
      SOURCE_DIR
      ${CMAKE_SOURCE_DIR}/${NOPORTS_ATSDK_PATH}
    )
  else()
    FetchContent_Declare(
      atsdk
      GIT_REPOSITORY https://github.com/atsign-foundation/at_c.git
      # commit for v0.4.7 release: whether a connection's hooks can run is
      # re-evaluated at every hook site, so a hook that disables or replaces
      # its connection's hooks mid-call no longer leaves the rest of that
      # call using the freed hooks (at_c#758), and a corrected parenthesis
      # in atkey to_string's shared_by check, no behaviour change
      # (at_c#756), on top of v0.4.6
      GIT_TAG 81620c99f38f71b05ae5471d7616f38fc050b400
    )
  endif()
  FetchContent_MakeAvailable(atsdk)
  install(
    TARGETS atclient atchops atlogger atauth atcommons
  )
endif()
