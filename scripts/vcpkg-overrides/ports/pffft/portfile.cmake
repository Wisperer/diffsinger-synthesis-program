vcpkg_check_linkage(ONLY_STATIC_LIBRARY)

# The upstream Bitbucket archive endpoint (jpommier/pffft) returns HTTP 410, so this
# overlay fetches the identical original source from a GitHub mirror pinned to the
# v1.0.0 commit 74d7261be17cf659d5930d4830609406bd7553e3. The MSVC-only
# fix-invalid-command.patch of the baseline port is not needed on this toolchain.
vcpkg_from_github(
    OUT_SOURCE_PATH SOURCE_PATH
    REPO dotnetrt/pffft
    REF 74d7261be17cf659d5930d4830609406bd7553e3
    SHA512 c0dca0c0709240f5b01b8e09df4012b26cb77a3bb0f067060b5e4871fe006bf06d9c313c3a2bbd4873bbc74f1590c103b5d0752e5ac8bfffc93187ece6addf8a
    HEAD_REF master
)

file(COPY "${CMAKE_CURRENT_LIST_DIR}/CMakeLists.txt" DESTINATION "${SOURCE_PATH}")

vcpkg_cmake_configure(
    SOURCE_PATH "${SOURCE_PATH}"
    OPTIONS_DEBUG
        -DDISABLE_INSTALL_HEADERS=ON
)

vcpkg_cmake_install()
vcpkg_cmake_config_fixup()

file(COPY "${CMAKE_CURRENT_LIST_DIR}/copyright" DESTINATION "${CURRENT_PACKAGES_DIR}/share/${PORT}")