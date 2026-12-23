# Single source of truth for the app build, host CI, and manual checkouts.
set(LLAMA_PINNED_COMMIT "6184e92c57dcd34de8a3e381d7641a5e75250d5f")
set(PHYSICS_PINNED_COMMIT "e77f175595e64cb44218cc9d9d56fc365ad0e36a")

# Print just the requested SHA when invoked directly with cmake -P.
if(CMAKE_SCRIPT_MODE_FILE STREQUAL CMAKE_CURRENT_LIST_FILE)
  if(VERA_NATIVE_DEPENDENCY STREQUAL "llama")
    set(pin "${LLAMA_PINNED_COMMIT}")
  elseif(VERA_NATIVE_DEPENDENCY STREQUAL "jolt")
    set(pin "${PHYSICS_PINNED_COMMIT}")
  else()
    message(FATAL_ERROR "Pass -DVERA_NATIVE_DEPENDENCY=llama or jolt")
  endif()
  string(LENGTH "${pin}" pin_length)
  if(NOT pin_length EQUAL 40 OR NOT pin MATCHES "^[0-9a-f]+$")
    message(FATAL_ERROR "The ${VERA_NATIVE_DEPENDENCY} pin must be a full lowercase Git SHA")
  endif()
  execute_process(COMMAND "${CMAKE_COMMAND}" -E echo "${pin}")
endif()
