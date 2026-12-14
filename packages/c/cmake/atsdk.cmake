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
      # FIXME before merging: this is a branch of at_c holding at_c#750 and
      # at_c#751 on top of v0.4.5, neither yet merged. Replace with the
      # commit of the at_c release that has them once it is tagged.
      # at_c#750: a TLS write that fails for good returns its error instead
      # of being tried again for ever. at_c#751: a read that times out after
      # only the atServer's prompt has not started a line, so a monitor
      # waiting for its first notification stays open
      GIT_TAG ed34bb1de91d7344eef1d00147e232cd7c5b262c
    )
  endif()
  FetchContent_MakeAvailable(atsdk)
  install(
    TARGETS atclient atchops atlogger atauth atcommons
  )
endif()
