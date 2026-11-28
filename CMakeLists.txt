cmake_minimum_required(VERSION 3.20)
project(AegisEngine LANGUAGES NONE)

if(NOT APPLE OR NOT CMAKE_HOST_SYSTEM_NAME STREQUAL "Darwin")
    message(FATAL_ERROR "AEGIS currently builds on macOS with Xcode and Swift 6.")
endif()

find_program(AEGIS_SWIFT swift REQUIRED)
# SwiftPM remains the only source of target and resource declarations.
set(aegis_package --package-path "${CMAKE_CURRENT_SOURCE_DIR}" --scratch-path "${CMAKE_CURRENT_BINARY_DIR}/swiftpm")
add_custom_target(aegis ALL
    COMMAND "${AEGIS_SWIFT}" build ${aegis_package} -c release
    VERBATIM
)
add_custom_target(aegis-test
    COMMAND "${AEGIS_SWIFT}" test ${aegis_package}
    VERBATIM
)
