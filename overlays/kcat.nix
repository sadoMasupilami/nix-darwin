# Build fix for kcat's Avro dependency libserdes on Linux. Without it kcat, and
# with it the whole Home Manager profile, fails to build there.
#
# glibc 2.44 declares the C23 once_flag and call_once in <stdlib.h> whenever
# _GNU_SOURCE is set, which libserdes' bundled tinycthread does itself, so
# -std=gnu17 does not help. tinycthread #defines both names to their pthread
# counterparts, which turns those declarations into conflicting redeclarations
# of pthread_once_t and pthread_once. The patch makes it use the C library's
# own versions when <stdlib.h> provides them.
#
# macOS gets the unmodified libserdes and kcat, which cache.nixos.org serves,
# so they are no longer compiled locally. The earlier avro-cpp and
# FMT_DEPRECATED_HEAVY_CORE fixes are gone: avro-cpp 1.12.2 includes
# <fmt/format.h> itself and builds with GCC on Hydra.
#
# Drop this once `nix build --dry-run nixpkgs#libserdes` on x86_64-linux
# fetches libserdes instead of building it, i.e. once upstream fixed it.
_final: prev:
prev.lib.optionalAttrs (prev.stdenv.hostPlatform.libc == "glibc") {
  libserdes = prev.libserdes.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./libserdes-tinycthread-libc-once.patch ];
  });
}
