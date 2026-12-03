# Overlay port template for tesseract-windows-build (see docs/spec/SPEC.md section 5.2).
# Copied from microsoft/vcpkg ports/tesseract at commit
# 693ddcaf46f18fa9db0ace1ff4a1b764630fc626 (tesseract 5.5.4), with these changes:
#   1. SHA512 is a placeholder (@TESSERACT_SHA512@); vcpkg.json's version is
#      @TESSERACT_VERSION@. build.ps1 fills both from versions/<version>.json.
#   2. Fails if the curl, libarchive or training-tools feature is requested (R1, R3, non-goals).
#   3. OPTIONS add -DGRAPHICS_DISABLED=ON -DOPENMP_BUILD=OFF -DBUILD_TESTS=OFF
#      -DENABLE_NATIVE=OFF -DBUILD_TRAINING_TOOLS=OFF, and force -DDISABLE_CURL=ON
#      -DDISABLE_ARCHIVE=ON after the feature options, so a future upstream port change
#      can't re-enable them.
#   4. INSTALL_CONFIGS keeps its default (ON), so share/tessdata/configs/ is installed.
# The inherited vcpkg patches are kept only while they still apply. If one stops applying
# to a new Tesseract version, the build fails: update this template, never skip a patch.

foreach(feature IN ITEMS curl libarchive training-tools)
    if(feature IN_LIST FEATURES)
        message(FATAL_ERROR "tesseract-windows-build: feature '${feature}' must stay off (R1 no network; R3 licences; training tools are a non-goal)")
    endif()
endforeach()

vcpkg_from_github(
    OUT_SOURCE_PATH SOURCE_PATH
    REPO tesseract-ocr/tesseract
    REF "${VERSION}"
    SHA512 @TESSERACT_SHA512@
    PATCHES
        fix_static_link_icu.patch
        fix-link-include-path.patch
        target-curl.diff
)

vcpkg_check_features(OUT_FEATURE_OPTIONS FEATURE_OPTIONS
    FEATURES
        training-tools  BUILD_TRAINING_TOOLS
        curl            CMAKE_REQUIRE_FIND_PACKAGE_CURL
        libarchive      CMAKE_REQUIRE_FIND_PACKAGE_LibArchive
    INVERTED_FEATURES
        curl            DISABLE_CURL
        libarchive      DISABLE_ARCHIVE
)

vcpkg_find_acquire_program(PKGCONFIG)

# Prevent upstream from replacing vcpkg's pkg-config paths with Homebrew paths.
unset(ENV{HOMEBREW_PREFIX})

vcpkg_cmake_configure(
    SOURCE_PATH "${SOURCE_PATH}"
    OPTIONS
        ${FEATURE_OPTIONS}
        -DUSE_SYSTEM_ICU=True
        -DCMAKE_REQUIRE_FIND_PACKAGE_Leptonica=ON
        -DCMAKE_DISABLE_FIND_PACKAGE_OpenCL=ON
        -DLeptonica_DIR=YES
        -DLEPT_TIFF_RESULT=ON
        "-DPKG_CONFIG_EXECUTABLE=${PKGCONFIG}"
        # tesseract-windows-build (SPEC 5.2): forced, after FEATURE_OPTIONS so these win.
        -DGRAPHICS_DISABLED=ON
        -DOPENMP_BUILD=OFF
        -DBUILD_TESTS=OFF
        -DENABLE_NATIVE=OFF
        -DBUILD_TRAINING_TOOLS=OFF
        -DDISABLE_CURL=ON
        -DDISABLE_ARCHIVE=ON
    MAYBE_UNUSED_VARIABLES
        CMAKE_DISABLE_FIND_PACKAGE_OpenCL
        CMAKE_REQUIRE_FIND_PACKAGE_CURL
        CMAKE_REQUIRE_FIND_PACKAGE_LibArchive
)

vcpkg_cmake_install()
vcpkg_copy_pdbs()

vcpkg_cmake_config_fixup(CONFIG_PATH lib/cmake/tesseract)

set(config_dependencies "")
if("curl" IN_LIST FEATURES)
    string(APPEND config_dependencies "find_dependency(CURL)\n")
endif()
string(APPEND config_dependencies "find_dependency(Leptonica)\n")
if("libarchive" IN_LIST FEATURES)
    string(APPEND config_dependencies "find_dependency(LibArchive)\n")
endif()
string(APPEND config_dependencies [[
if(ANDROID)
    find_dependency(CpuFeaturesNdkCompat CONFIG)
endif()
]])
vcpkg_replace_string("${CURRENT_PACKAGES_DIR}/share/tesseract/TesseractConfig.cmake"
    "find_dependency(Leptonica)"
    "${config_dependencies}"
)

vcpkg_copy_tools(TOOL_NAMES tesseract AUTO_CLEAN)
vcpkg_fixup_pkgconfig()

if("training-tools" IN_LIST FEATURES)
    list(APPEND TRAINING_TOOLS
        ambiguous_words classifier_tester combine_tessdata
        cntraining dawg2wordlist mftraining shapeclustering
        wordlist2dawg combine_lang_model lstmeval lstmtraining text2image
        set_unicharset_properties unicharset_extractor merge_unicharsets
        )
    vcpkg_copy_tools(TOOL_NAMES ${TRAINING_TOOLS} AUTO_CLEAN)
endif()


file(REMOVE_RECURSE "${CURRENT_PACKAGES_DIR}/debug/include")
file(REMOVE_RECURSE "${CURRENT_PACKAGES_DIR}/debug/share")

# Install:
file(GLOB API_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/api/*.h")
file(INSTALL ${API_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/api")

file(GLOB ARCH_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/arch/*.h")
file(INSTALL ${ARCH_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/arch")

file(GLOB CCMAIN_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/ccmain/*.h")
file(INSTALL ${CCMAIN_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/ccmain")

file(GLOB CCSTRUCT_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/ccstruct/*.h")
file(INSTALL ${CCSTRUCT_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/ccstruct")

file(GLOB CCUTIL_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/ccutil/*.h")
file(INSTALL ${CCUTIL_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/ccutil")

file(GLOB CLASSIFY_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/classify/*.h")
file(INSTALL ${CLASSIFY_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/classify")

file(GLOB CUTIL_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/cutil/*.h")
file(INSTALL ${CUTIL_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/cutil")

file(GLOB DICT_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/dict/*.h")
file(INSTALL ${DICT_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/dict")

file(GLOB LSTM_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/lstm/*.h")
file(INSTALL ${LSTM_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/lstm")

file(GLOB TEXTORD_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/textord/*.h")
file(INSTALL ${TEXTORD_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/textord")

file(GLOB VIEWER_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/viewer/*.h")
file(INSTALL ${VIEWER_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/viewer")

file(GLOB WORDREC_HEADER_FILES LIST_DIRECTORIES false "${SOURCE_PATH}/src/wordrec/*.h")
file(INSTALL ${WORDREC_HEADER_FILES} DESTINATION "${CURRENT_PACKAGES_DIR}/include/tesseract/wordrec")

vcpkg_install_copyright(FILE_LIST "${SOURCE_PATH}/LICENSE")
