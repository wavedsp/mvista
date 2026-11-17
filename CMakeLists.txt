cmake_minimum_required(VERSION 3.20)

project(mvista VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)

if(NOT CMAKE_OSX_ARCHITECTURES)
    set(CMAKE_OSX_ARCHITECTURES "${CMAKE_HOST_SYSTEM_PROCESSOR}")
endif()
if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)
    set(CMAKE_OSX_DEPLOYMENT_TARGET "12.0")
endif()

find_program(MVISTA_SWIFT_EXECUTABLE swift REQUIRED)
find_program(MVISTA_SIPS_EXECUTABLE sips REQUIRED)
find_program(MVISTA_ICONUTIL_EXECUTABLE iconutil REQUIRED)

# Renders source (an SVG in assets/) to ${name}.icns, leaving ${name}.iconset for the icon test; out receives the
# .icns path.
function(mvista_add_icon out name source)
    set(png "${CMAKE_CURRENT_BINARY_DIR}/${name}-1024.png")
    set(iconset "${CMAKE_CURRENT_BINARY_DIR}/${name}.iconset")
    set(icns "${CMAKE_CURRENT_BINARY_DIR}/${name}.icns")
    add_custom_command(
        OUTPUT "${icns}"
        COMMAND "${CMAKE_COMMAND}" -E rm -rf "${iconset}" "${png}"
        COMMAND "${CMAKE_COMMAND}" -E make_directory "${iconset}"
        COMMAND "${MVISTA_SWIFT_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tools/render-icon.swift" "${source}" "${png}"
        COMMAND "${MVISTA_SIPS_EXECUTABLE}" -z 16 16 "${png}" --out "${iconset}/icon_16x16.png"
        COMMAND "${MVISTA_SIPS_EXECUTABLE}" -z 32 32 "${png}" --out "${iconset}/icon_16x16@2x.png"
        COMMAND "${MVISTA_SIPS_EXECUTABLE}" -z 32 32 "${png}" --out "${iconset}/icon_32x32.png"
        COMMAND "${MVISTA_SIPS_EXECUTABLE}" -z 64 64 "${png}" --out "${iconset}/icon_32x32@2x.png"
        COMMAND "${MVISTA_SIPS_EXECUTABLE}" -z 128 128 "${png}" --out "${iconset}/icon_128x128.png"
        COMMAND "${MVISTA_SIPS_EXECUTABLE}" -z 256 256 "${png}" --out "${iconset}/icon_128x128@2x.png"
        COMMAND "${MVISTA_SIPS_EXECUTABLE}" -z 256 256 "${png}" --out "${iconset}/icon_256x256.png"
        COMMAND "${MVISTA_SIPS_EXECUTABLE}" -z 512 512 "${png}" --out "${iconset}/icon_256x256@2x.png"
        COMMAND "${MVISTA_SIPS_EXECUTABLE}" -z 512 512 "${png}" --out "${iconset}/icon_512x512.png"
        COMMAND "${MVISTA_SIPS_EXECUTABLE}" -z 1024 1024 "${png}" --out "${iconset}/icon_512x512@2x.png"
        COMMAND "${MVISTA_ICONUTIL_EXECUTABLE}" -c icns "${iconset}" -o "${icns}"
        DEPENDS "${source}" "${CMAKE_SOURCE_DIR}/tools/render-icon.swift"
        COMMENT "Generating ${name} application icon"
        VERBATIM
    )
    set_source_files_properties("${icns}" PROPERTIES
        GENERATED TRUE
        MACOSX_PACKAGE_LOCATION "Resources"
    )
    set(${out} "${icns}" PARENT_SCOPE)
endfunction()

# The extensions Finder offers each bundle for Open With (see ImageExtensions and VideoExtensions in Media.mm). These
# static lists are not the runtime gate: the app detects what it can open on first run (src/FormatProbe.mm).
set(MVISTA_IMAGE_EXTENSIONS jpg jpeg jpe heic heif png bmp webp avif gif tif tiff jxl hdr exr)
set(MVISTA_VIDEO_EXTENSIONS mp4 m4v mov wmv avi mkv webm mpg mpeg ts m2ts mts)

# One CFBundleDocumentTypes entry, indented to sit in the array of src/Info.plist.in.
function(mvista_document_type out name content_type)
    set(xml "\t\t<dict>\n")
    string(APPEND xml "\t\t\t<key>CFBundleTypeName</key>\n\t\t\t<string>${name}</string>\n")
    string(APPEND xml "\t\t\t<key>CFBundleTypeRole</key>\n\t\t\t<string>Viewer</string>\n")
    string(APPEND xml "\t\t\t<key>LSHandlerRank</key>\n\t\t\t<string>Alternate</string>\n")
    string(APPEND xml "\t\t\t<key>LSItemContentTypes</key>\n\t\t\t<array>\n\t\t\t\t<string>${content_type}</string>\n\t\t\t</array>\n")
    string(APPEND xml "\t\t\t<key>CFBundleTypeExtensions</key>\n\t\t\t<array>\n")
    foreach(extension IN LISTS ARGN)
        string(APPEND xml "\t\t\t\t<string>${extension}</string>\n")
    endforeach()
    string(APPEND xml "\t\t\t</array>\n\t\t</dict>")
    set(${out} "${xml}" PARENT_SCOPE)
endfunction()

set(MVISTA_FRAMEWORKS
    "-framework Cocoa"
    "-framework AVFoundation"
    "-framework AVKit"
    "-framework CoreMedia"
    "-framework CoreServices"
    "-framework ImageIO"
    "-framework MediaToolbox"
    "-framework QuartzCore"
    "-framework UniformTypeIdentifiers"
    "-framework VideoToolbox"
)

# FFmpeg (LGPL, shared) plays what AVFoundation cannot; build it once with tools/build-ffmpeg.sh.
set(MVISTA_FFMPEG "${CMAKE_SOURCE_DIR}/third_party/ffmpeg/install")
# The versioned libraries (libavcodec.63.dylib) are linked directly: copying the tree without preserving symlinks
# leaves the unversioned libavcodec.dylib names as empty files.
file(GLOB MVISTA_FFMPEG_DYLIBS "${MVISTA_FFMPEG}/lib/lib*.*.dylib")
set(MVISTA_FFMPEG_LIBS)
foreach(lib avformat avcodec swscale swresample avutil)
    file(GLOB found "${MVISTA_FFMPEG}/lib/lib${lib}.[0-9]*.dylib")
    list(LENGTH found count)
    if(count EQUAL 1)
        file(SIZE "${found}" size)
    endif()
    if(NOT count EQUAL 1 OR size EQUAL 0)
        message(FATAL_ERROR "FFmpeg is missing or damaged (lib${lib}); run tools/build-ffmpeg.sh (build.sh does this automatically).")
    endif()
    list(APPEND MVISTA_FFMPEG_LIBS "${found}")
endforeach()

add_library(mvista-core STATIC
    src/AudioBoost.mm
    src/FFPlayer.mm
    src/Media.mm
    src/Settings.mm
    src/ImageLoader.mm
    src/Subtitles.mm
    src/Metadata.mm
    src/Product.mm
    src/FormatProbe.mm
)
target_compile_options(mvista-core PUBLIC -Wall -Wextra -fobjc-arc)
target_include_directories(mvista-core PUBLIC "${CMAKE_SOURCE_DIR}/src")
target_include_directories(mvista-core SYSTEM PUBLIC "${MVISTA_FFMPEG}/include")
target_link_libraries(mvista-core PUBLIC ${MVISTA_FRAMEWORKS} ${MVISTA_FFMPEG_LIBS} "-framework CoreVideo")

add_library(mvista-ui STATIC src/MVistaApp.mm src/HelpWindow.mm)
target_compile_definitions(mvista-ui PRIVATE MVISTA_VERSION="${PROJECT_VERSION}")
target_link_libraries(mvista-ui PUBLIC mvista-core)

# Like WVista, the shared code is compiled once; each bundle adds only main.mm and CurrentProduct.mm, built with its
# MVISTA_PRODUCT. Names, identifiers and media kinds come from src/ProductNames.h so the C++ side agrees.
file(READ "${CMAKE_SOURCE_DIR}/src/ProductNames.h" MVISTA_PRODUCT_NAMES)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/src/ProductNames.h")

function(mvista_product_field out field index)
    string(REGEX MATCH "#define MVISTA_${field}_${index} \"?([^\"\r\n]+)\"?" match "${MVISTA_PRODUCT_NAMES}")
    if(NOT match)
        message(FATAL_ERROR "src/ProductNames.h does not define MVISTA_${field}_${index}.")
    endif()
    set(${out} "${CMAKE_MATCH_1}" PARENT_SCOPE)
endfunction()

option(MVISTA_BUILD_TESTS "Build MVista tests" OFF)
if(MVISTA_BUILD_TESTS)
    enable_testing()
endif()

# MacIPV shares the MVista artwork; MacVMP uses the WinVMP icon.
set(MVISTA_ICON_SOURCES
    "${CMAKE_SOURCE_DIR}/assets/mvista.svg"
    "${CMAKE_SOURCE_DIR}/assets/mvista.svg"
    "${CMAKE_SOURCE_DIR}/assets/macvmp.svg"
)

foreach(index RANGE 2)
    mvista_product_field(name NAME ${index})
    mvista_product_field(target EXECUTABLE ${index})
    mvista_product_field(identifier BUNDLE_ID ${index})
    mvista_product_field(images IMAGES ${index})
    mvista_product_field(videos VIDEOS ${index})
    list(GET MVISTA_ICON_SOURCES ${index} icon_source)
    mvista_add_icon(icon "${name}" "${icon_source}")

    set(document_types)
    if(images)
        mvista_document_type(type "Image files" public.image ${MVISTA_IMAGE_EXTENSIONS})
        list(APPEND document_types "${type}")
    endif()
    if(videos)
        mvista_document_type(type "Video files" public.movie ${MVISTA_VIDEO_EXTENSIONS})
        list(APPEND document_types "${type}")
    endif()
    list(JOIN document_types "\n" MVISTA_DOCUMENT_TYPES)
    # Only @VAR@ is replaced here; the ${MACOSX_BUNDLE_*} values are filled in per target when the bundle is generated.
    configure_file("${CMAKE_SOURCE_DIR}/src/Info.plist.in" "${CMAKE_CURRENT_BINARY_DIR}/${target}-Info.plist.in" @ONLY)

    add_executable(${target} MACOSX_BUNDLE
        src/main.mm
        src/CurrentProduct.mm
        "${icon}"
    )
    target_compile_definitions(${target} PRIVATE MVISTA_PRODUCT=${index})
    target_link_libraries(${target} PRIVATE mvista-ui)

    set_target_properties(${target} PROPERTIES
        XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC YES
        XCODE_GENERATE_SCHEME YES
        MACOSX_BUNDLE_BUNDLE_NAME "${name}"
        MACOSX_BUNDLE_GUI_IDENTIFIER "${identifier}"
        MACOSX_BUNDLE_BUNDLE_VERSION "${PROJECT_VERSION}"
        MACOSX_BUNDLE_SHORT_VERSION_STRING "${PROJECT_VERSION}"
        MACOSX_BUNDLE_COPYRIGHT "Copyright (c) Tian Wang"
        MACOSX_BUNDLE_ICON_FILE "${name}.icns"
        MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_BINARY_DIR}/${target}-Info.plist.in"
        BUILD_WITH_INSTALL_RPATH TRUE
        INSTALL_RPATH "@executable_path/../Frameworks"
    )
    # Relinking reruns the POST_BUILD signing; without it a changed icon would leave the bundle seal invalid.
    set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${icon}")

    add_custom_command(TARGET ${target} POST_BUILD
        COMMAND "${CMAKE_COMMAND}" -E make_directory "$<TARGET_BUNDLE_CONTENT_DIR:${target}>/Frameworks"
        COMMAND "${CMAKE_COMMAND}" -E copy ${MVISTA_FFMPEG_DYLIBS} "$<TARGET_BUNDLE_CONTENT_DIR:${target}>/Frameworks/"
        COMMAND /usr/bin/codesign --force --deep --sign - "$<TARGET_BUNDLE_DIR:${target}>"
        # Finder shows the bundle directory's date, which a relink does not change.
        COMMAND touch "$<TARGET_BUNDLE_DIR:${target}>"
        COMMENT "Ad-hoc signing ${name} application bundle"
        VERBATIM
    )

    if(MVISTA_BUILD_TESTS)
        add_test(NAME ui-${target} COMMAND "$<TARGET_BUNDLE_CONTENT_DIR:${target}>/MacOS/${target}" --self-test)
        set_tests_properties(ui-${target} PROPERTIES TIMEOUT 120)
        add_test(NAME icon-${target} COMMAND "${MVISTA_SWIFT_EXECUTABLE}"
            "${CMAKE_SOURCE_DIR}/tests/CheckIcon.swift" "${CMAKE_CURRENT_BINARY_DIR}/${name}.iconset")
    endif()
endforeach()

if(MVISTA_BUILD_TESTS)
    add_executable(mvista-tests tests/Tests.mm)
    target_link_libraries(mvista-tests PRIVATE mvista-core)
    set_target_properties(mvista-tests PROPERTIES BUILD_RPATH "${MVISTA_FFMPEG}/lib")
    add_test(NAME core COMMAND mvista-tests)
    set_tests_properties(core PROPERTIES TIMEOUT 120)
endif()
