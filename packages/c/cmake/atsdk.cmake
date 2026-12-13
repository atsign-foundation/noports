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
      # FIXME before merging: this is the head of at_c trunk, not yet
      # released. Replace with the v0.4.5 tag commit once it is tagged.
      # at_c v0.4.5: reads cap a line at 10240000 bytes instead of reading
      # until memory runs out, and a failed read closes its connection so
      # later commands don't read stale replies (at_c#745) on top of v0.4.4
      GIT_TAG 63c45868b2f4cb1135436c7cdbc0f5acb37ca84c
    )
  endif()
  FetchContent_MakeAvailable(atsdk)
  install(
    TARGETS atclient atchops atlogger atauth atcommons
  )
endif()
