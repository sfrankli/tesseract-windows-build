# tesseract-windows-build triplet (see docs/spec/SPEC.md section 5.3).
# A copy of vcpkg's triplets/x64-windows-static.cmake (at the pinned vcpkg commit) plus:
#   - release-only builds;
#   - reproducibility flags for every port: /Brepro for the compiler and linker, and
#     /PDBALTPATH:%_PDB% so only the PDB's file name (not its path) is embedded.

set(VCPKG_TARGET_ARCHITECTURE x64)
set(VCPKG_CRT_LINKAGE static)
set(VCPKG_LIBRARY_LINKAGE static)
set(VCPKG_PROVIDED_FORTRAN ON)

set(VCPKG_BUILD_TYPE release)

set(VCPKG_C_FLAGS "/Brepro")
set(VCPKG_CXX_FLAGS "/Brepro")
set(VCPKG_LINKER_FLAGS "/Brepro /PDBALTPATH:%_PDB%")
