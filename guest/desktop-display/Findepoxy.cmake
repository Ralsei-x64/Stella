# SteamOS ships epoxy's pkg-config file and KWin's CMake target, which imports
# epoxy::epoxy, but omits the KDE build-time find module that creates it.
find_package(PkgConfig REQUIRED)
pkg_check_modules(epoxy REQUIRED IMPORTED_TARGET epoxy)
add_library(epoxy::epoxy ALIAS PkgConfig::epoxy)
