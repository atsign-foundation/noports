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
      # FIXME before the c1.2.3 tag: this is the head of at_c trunk, not yet
      # released. Replace with the tag commit of the at_c release that
      # follows v0.4.5 once it is tagged.
      # On top of v0.4.5: a TLS write that fails for good returns its error
      # instead of being tried again for ever (at_c#750), and a read that
      # times out after only the atServer's prompt has not started a line,
      # so a monitor waiting for its first notification stays open
      # (at_c#751)
      GIT_TAG d7f167841be79cbce1f752d63d7378b4e3eb8617
    )
  endif()
  FetchContent_MakeAvailable(atsdk)
  install(
    TARGETS atclient atchops atlogger atauth atcommons
  )
endif()
