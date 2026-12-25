cmake_minimum_required(VERSION 3.20)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0" CACHE STRING "Minimum macOS version")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "Universal binary")

project(GotoLineCol VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_STANDARD 17)

set(NPP_MACOS_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../notepad-plus-plus-macos"
    CACHE PATH "Path to the notepad-plus-plus-macos checkout")

add_library(GotoLineCol SHARED
    src/NameBlocks.cpp
    src/GotoLineColPlugin.mm
)
set_target_properties(GotoLineCol PROPERTIES
    PREFIX ""
    SUFFIX ".dylib"
)

target_compile_options(GotoLineCol PRIVATE
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

target_include_directories(GotoLineCol PRIVATE
    src
    "${NPP_MACOS_ROOT}/src"
    "${NPP_MACOS_ROOT}/scintilla/include"
)

find_library(COCOA_FRAMEWORK Cocoa REQUIRED)
target_link_libraries(GotoLineCol PRIVATE ${COCOA_FRAMEWORK})
target_link_options(GotoLineCol PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

if(NOT DEFINED NPP_PLUGIN_INSTALL_DIR)
    set(NPP_PLUGIN_INSTALL_DIR
        "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/GotoLineCol")
endif()
install(TARGETS GotoLineCol DESTINATION "${NPP_PLUGIN_INSTALL_DIR}")
install(FILES resources/UnicodeBlocks.csv resources/UnicodeData.ini
        resources/goto.png resources/goto_dark.png LICENSE
        DESTINATION "${NPP_PLUGIN_INSTALL_DIR}")
