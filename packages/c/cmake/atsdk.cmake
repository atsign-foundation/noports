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
      # commit for v0.4.6 release: a TLS write that fails for good returns
      # its error instead of being tried again for ever (at_c#750), and a
      # read that times out after only the atServer's prompt has not
      # started a line, so a monitor waiting for its first notification
      # stays open (at_c#751), on top of v0.4.5
      GIT_TAG 9a6a3d517e746564d7b9cdf672edced0671d02e7
    )
  endif()
  FetchContent_MakeAvailable(atsdk)
  install(
    TARGETS atclient atchops atlogger atauth atcommons
  )
endif()
