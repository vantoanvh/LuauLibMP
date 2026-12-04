cmake_minimum_required(VERSION 3.16)
project(LibMPHarnessNative CXX)

# The upstream tree is added as a subproject so its standalone targets (which need the
# repository-root examples/) are skipped; only the oracle tools are built here.
set(LIBMP_REFERENCE "${CMAKE_CURRENT_LIST_DIR}/../../Upstream/src")
add_subdirectory("${LIBMP_REFERENCE}" libmp)

foreach(tool parity_tool libmp_benchmark)
    if(tool STREQUAL "parity_tool")
        set(source "${LIBMP_REFERENCE}/tests/tools/parity_tool.cpp")
    else()
        set(source "${LIBMP_REFERENCE}/tests/benchmark/native_benchmark.cpp")
    endif()
    add_executable(${tool} "${source}")
    target_link_libraries(${tool} PRIVATE libmp)
    target_compile_features(${tool} PRIVATE cxx_std_17)
    target_include_directories(${tool} PRIVATE "${LIBMP_REFERENCE}")
    target_include_directories(${tool} SYSTEM PRIVATE "${LIBMP_REFERENCE}/dependencies")
    if(MINGW)
        # Another libstdc++ DLL on PATH would otherwise be loaded at run time.
        target_link_options(${tool} PRIVATE -static)
    endif()
endforeach()
