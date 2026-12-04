"""
PlatformIO build check: fail the build if the firmware has no TLS 1.3, or is
being built on framework libraries that lack any custom_sdkconfig setting.

The atDirectory and atServers are to refuse TLS 1.2 (at_server#2896), so a
firmware that can only offer TLS 1.2 cannot connect at all. TLS 1.3 is not in
the prebuilt Arduino framework libraries; the custom_sdkconfig lines in
platformio.ini make the platform rebuild them with it. That rebuild can be
skipped without any error, and the firmware then links libraries built for
something else:

  * the platform keeps the rebuilt libraries in one shared package and decides
    whether to rebuild from a hash in the project's generated
    sdkconfig.defaults, so building another project, or changing the platform
    release, replaces the libraries while the hash still says they are current;
  * pioarduino releases before 55.03.311 rebuild the libraries and then leave
    the prebuilt Mbed TLS in place.

Two checks, because each misses what the other finds:

  * before the link, every custom_sdkconfig line is compared with the
    sdkconfig.h the libraries were built with. Another project's libraries
    can have TLS 1.3 and still lack a setting this one depends on
    (NoPorts_CYD's CONFIG_MBEDTLS_EXTERNAL_MEM_ALLOC, without which a fourth
    TLS connection fails for want of memory), and nothing else would say so;
  * after it, the firmware is searched for TLS 1.3 symbols, because the
    releases before 55.03.311 write a sdkconfig.h that names TLS 1.3 beside
    an Mbed TLS that has none.

If this fails, delete the project's generated sdkconfig.defaults and build
again.
"""
Import("env")
import os
import re
import subprocess

_FIX = "Delete the project's generated sdkconfig.defaults and build again."


def _same_value(wanted, built):
    """Whether a custom_sdkconfig value and a sdkconfig.h one are the same.

    Numbers are compared as numbers, so that 0X10 and 0x10 are equal.
    """
    if wanted is None or built is None:
        return wanted is built
    try:
        return int(wanted, 0) == int(built, 0)
    except ValueError:
        return wanted == built


def _wanted_settings(env):
    """The CONFIG_ settings custom_sdkconfig asks for, as {name: value}.

    The value is what sdkconfig.h has to define the name as, or None for a
    setting that is to be off (which sdkconfig.h leaves undefined).
    """
    wanted = {}
    for line in env.GetProjectOption("custom_sdkconfig", "").splitlines():
        line = line.strip()
        unset = re.fullmatch(r"#\s*(CONFIG_\w+) is not set", line)
        if unset:
            wanted[unset.group(1)] = None
            continue
        # NOTE anything else that is not CONFIG_NAME=value is a comment, or
        # the file or URL custom_sdkconfig may also name; neither is checked.
        setting = re.fullmatch(r"(CONFIG_\w+)\s*=\s*(.*)", line)
        if not setting:
            continue
        name, value = setting.groups()
        # NOTE the platform drops single quotes from these lines too
        value = value.replace("'", "").strip()
        if value == "y":
            value = "1"
        elif value == "n":
            value = None
        wanted[name] = value
    return wanted


def _libraries_sdkconfig_h(env):
    """The sdkconfig.h the firmware was compiled against, or None.

    It is the one the framework libraries were last built with: a rebuild
    copies it into the shared libraries package, in a directory that is on
    the include path.
    """
    for directory in env.get("CPPPATH", []):
        path = os.path.join(env.subst(str(directory)), "sdkconfig.h")
        if os.path.isfile(path):
            return path
    return None


def _check_sdkconfig(source, target, env):
    # NOTE this runs before the link, not after: libraries built for another
    # project often fail to link at all, and the linker's undefined
    # references say nothing of the cause.
    if env.subst("$ARDUINO_LIB_COMPILE_FLAG") == "Build":
        return
    wanted = _wanted_settings(env)
    if not wanted:
        return
    path = _libraries_sdkconfig_h(env)
    if path is None:
        print("[check_tls13] ERROR: no sdkconfig.h on the include path, so "
              "custom_sdkconfig cannot be checked against the framework "
              "libraries.")
        env.Exit(1)
    built = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            define = re.match(r"#define\s+(CONFIG_\w+)\s+(.*)", line)
            if define:
                built[define.group(1)] = define.group(2).strip()
    # NOTE sdkconfig.h ends with the old names of renamed options, each
    # defined as its new name; a setting may be asked for under either.
    for name, value in built.items():
        if value in built:
            built[name] = built[value]
    wrong = [
        f"  {name}: wanted {'off' if value is None else value}, "
        f"libraries have {built.get(name, 'off')}"
        for name, value in wanted.items()
        if not _same_value(value, built.get(name))
    ]
    if wrong:
        print(
            "[check_tls13] ERROR: the framework libraries were not built for "
            f"this environment's custom_sdkconfig ({path}):\n"
            + "\n".join(wrong) + f"\n{_FIX}"
        )
        env.Exit(1)
    print(f"[check_tls13] the framework libraries have all {len(wanted)} "
          "custom_sdkconfig settings")


def _check_tls13(source, target, env):
    # NOTE the library rebuild links a placeholder program of its own, which
    # uses no TLS and so has no TLS symbols; the firmware is linked by the
    # build the platform starts after it.
    if env.subst("$ARDUINO_LIB_COMPILE_FLAG") == "Build":
        return
    elf = str(target[0])
    # NOTE only the suffix is replaced: $CC may carry a path, and a directory
    # in it may have "-gcc" in its name.
    nm = re.sub(r"-gcc(\.exe)?$", r"-nm\1", env.subst("$CC"))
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
            f"libraries were not rebuilt for custom_sdkconfig. {_FIX}"
        )
        env.Exit(1)
    print(f"[check_tls13] TLS 1.3 is linked in ({count} symbols)")


env.AddPreAction(
    "$BUILD_DIR/${PROGNAME}.elf",
    env.VerboseAction(
        _check_sdkconfig,
        "Checking the framework libraries against custom_sdkconfig",
    ),
)
env.AddPostAction(
    "$BUILD_DIR/${PROGNAME}.elf",
    env.VerboseAction(_check_tls13, "Checking that TLS 1.3 is linked in"),
)
