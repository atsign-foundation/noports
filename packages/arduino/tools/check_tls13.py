"""
PlatformIO post-build check: fail the build if the firmware has no TLS 1.3.

The atDirectory and atServers are to refuse TLS 1.2 (at_server#2896), so a
firmware that can only offer TLS 1.2 cannot connect at all. TLS 1.3 is not in
the prebuilt Arduino framework libraries; the custom_sdkconfig lines in
platformio.ini make the platform rebuild them with it. That rebuild can be
skipped without any error, and the firmware then links the prebuilt Mbed TLS:

  * the platform keeps the rebuilt libraries in one shared package and decides
    whether to rebuild from a hash in the project's generated
    sdkconfig.defaults, so building another project, or changing the platform
    release, replaces the libraries while the hash still says they are current;
  * pioarduino releases before 55.03.311 rebuild the libraries and then leave
    the prebuilt Mbed TLS in place.

If this fails, delete the project's generated sdkconfig.defaults and build
again.
"""
Import("env")
import subprocess


def _check_tls13(source, target, env):
    # NOTE the library rebuild links a placeholder program of its own, which
    # uses no TLS and so has no TLS symbols; the firmware is linked by the
    # build the platform starts after it.
    if env.subst("$ARDUINO_LIB_COMPILE_FLAG") == "Build":
        return
    elf = str(target[0])
    nm = env.subst("$CC").replace("-gcc", "-nm")
    try:
        symbols = subprocess.run(
            [nm, elf], check=True, capture_output=True, text=True
        ).stdout
    except (OSError, subprocess.CalledProcessError) as e:
        print(f"[check_tls13] could not read the symbols of {elf}: {e}")
        env.Exit(1)
    count = sum(1 for line in symbols.splitlines() if "mbedtls_ssl_tls13_" in line)
    if count == 0:
        print(
            f"[check_tls13] ERROR: {elf} has no TLS 1.3 code: the framework "
            "libraries were not rebuilt for custom_sdkconfig. Delete the "
            "project's generated sdkconfig.defaults and build again."
        )
        env.Exit(1)
    print(f"[check_tls13] TLS 1.3 is linked in ({count} symbols)")


env.AddPostAction(
    "$BUILD_DIR/${PROGNAME}.elf",
    env.VerboseAction(_check_tls13, "Checking that TLS 1.3 is linked in"),
)
