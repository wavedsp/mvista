/************************************************************************
 *
 *  MVista - Product Names
 *
 *  FILE:      ProductNames.h
 *
 *  PURPOSE:   The values that both CMakeLists.txt (bundle name, executable,
 *             bundle identifier, document types) and the C++ product
 *             descriptors (Product.mm) need. CMake reads them with regular
 *             expressions, so they stay plain one-line macros.
 *
 *  Update:    2026.11 MVista, MacIPV and MacVMP from one code base
 *
 ************************************************************************/

#pragma once

// The values of MVISTA_PRODUCT, one per app bundle (see CMakeLists.txt).
#define MVISTA_PRODUCT_MVISTA 0
#define MVISTA_PRODUCT_MACIPV 1
#define MVISTA_PRODUCT_MACVMP 2

#define MVISTA_NAME_0 "MVista"
#define MVISTA_DESCRIPTION_0 "WaveDSP folder-focused image and video viewer"
#define MVISTA_EXECUTABLE_0 "mvista"
#define MVISTA_BUNDLE_ID_0 "org.tianwang.mvista"
#define MVISTA_IMAGES_0 1
#define MVISTA_VIDEOS_0 1

#define MVISTA_NAME_1 "MacIPV"
#define MVISTA_DESCRIPTION_1 "Image and Photo Viewer for macOS"
#define MVISTA_EXECUTABLE_1 "MacIPV"
#define MVISTA_BUNDLE_ID_1 "org.tianwang.macipv"
#define MVISTA_IMAGES_1 1
#define MVISTA_VIDEOS_1 0

#define MVISTA_NAME_2 "MacVMP"
#define MVISTA_DESCRIPTION_2 "Movie and Video Player for macOS"
#define MVISTA_EXECUTABLE_2 "MacVMP"
#define MVISTA_BUNDLE_ID_2 "org.tianwang.macvmp"
#define MVISTA_IMAGES_2 0
#define MVISTA_VIDEOS_2 1
