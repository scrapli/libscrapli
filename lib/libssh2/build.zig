const std = @import("std");

const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const openssl = b.dependency(
        "openssl",
        .{
            .target = target,
            .optimize = optimize,
        },
    );

    const ssl = openssl.artifact("ssl");
    const crypto = openssl.artifact("crypto");

    // openssl deliberately calls through mismatched fn pointers (lhash/doall etc.),
    // which UBSan's function check traps on; nuke sanitizers. honestly fabio (fable) helped
    // figure this out as im not 100% i understand, but i *do* understand that we hit traps related
    // to ubsan w/out this unless in ReleaseFast which skipped some checks, now we can be in
    // ReleaseSafe and w/ these flags we are gucci.
    ssl.root_module.sanitize_c = .off;
    crypto.root_module.sanitize_c = .off;

    const upstream = b.dependency(
        "libssh2",
        .{
            .target = target,
            .optimize = optimize,
        },
    );

    const translate_c = b.dependency("translate_c", .{});

    const trans: Translator = .init(
        b,
        translate_c,
        .{
            .c_source_file = b.path("include/libssh2.h"),
            .target = target,
            .optimize = optimize,
        },
    );

    trans.addIncludePath(b.path("include"));

    trans.defineCMacro("LIBSSH2_OPENSSL", "");
    trans.defineCMacro("HAVE_UNISTD_H", "");
    trans.defineCMacro("HAVE_INTTYPES_H", "");
    trans.defineCMacro("HAVE_STDLIB_H", "");
    trans.defineCMacro("HAVE_SYS_SELECT_H", "");
    trans.defineCMacro("HAVE_SYS_UIO_H", "");
    trans.defineCMacro("HAVE_SYS_SOCKET_H", "");
    trans.defineCMacro("HAVE_SYS_IOCTL_H", "");
    trans.defineCMacro("HAVE_SYS_TIME_H", "");
    trans.defineCMacro("HAVE_SYS_UN_H", "");
    trans.defineCMacro("HAVE_LONGLONG", "");
    trans.defineCMacro("HAVE_GETTIMEOFDAY", "");
    trans.defineCMacro("HAVE_INET_ADDR", "");
    trans.defineCMacro("HAVE_POLL", "");
    trans.defineCMacro("HAVE_SELECT", "");
    trans.defineCMacro("HAVE_SOCKET", "");
    trans.defineCMacro("HAVE_STRTOLL", "");
    trans.defineCMacro("HAVE_SNPRINTF", "");
    trans.defineCMacro("HAVE_O_NONBLOCK", "");

    const lib_mod = b.createModule(
        .{
            .root_source_file = null,
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        },
    );

    lib_mod.linkLibrary(openssl.artifact("ssl"));
    lib_mod.linkLibrary(openssl.artifact("crypto"));
    lib_mod.addIncludePath(upstream.path("include"));
    lib_mod.addCSourceFiles(
        .{
            .root = upstream.path(""),
            .files = &.{
                "src/agent.c",
                "src/agent_win.c",
                "src/bcrypt_pbkdf.c",
                "src/blowfish.c",
                "src/chacha.c",
                "src/channel.c",
                "src/cipher-chachapoly.c",
                "src/comp.c",
                "src/crypt.c",
                "src/crypto.c",
                "src/global.c",
                "src/hostkey.c",
                "src/keepalive.c",
                "src/kex.c",
                "src/knownhost.c",
                "src/libgcrypt.c",
                "src/mac.c",
                "src/misc.c",
                "src/openssl.c",
                "src/os400qc3.c",
                "src/packet.c",
                "src/pem.c",
                "src/poly1305.c",
                "src/publickey.c",
                "src/scp.c",
                "src/session.c",
                "src/sftp.c",
                "src/transport.c",
                "src/userauth.c",
                "src/userauth_kbd_packet.c",
                "src/version.c",
                "src/wincng.c",
            },
            .flags = &.{
                "-fPIC",
                "-DWITH_OPENSSL=ON",
                "-DBUILD_STATIC_LIBS=ON",
                "-DBUILD_SHARED_LIBS=OFF",
                "-DENABLE_CRYPT_NONE=ON",
                "-DENABLE_MAC_NONE=ON",
                "-DCRYPTO_BACKEND=OpenSSL",
                "-DBUILD_EXAMPLES=OFF",
                "-DBUILD_TESTING=OFF",
                "-DLIBSSH2_NO_DEPRECATED",
                "-DLIBSSH2DEBUG", // for enabling debug logging/trace
            },
        },
    );

    lib_mod.addCMacro("LIBSSH2_OPENSSL", "");
    lib_mod.addCMacro("HAVE_UNISTD_H", "");
    lib_mod.addCMacro("HAVE_INTTYPES_H", "");
    lib_mod.addCMacro("HAVE_STDLIB_H", "");
    lib_mod.addCMacro("HAVE_SYS_SELECT_H", "");
    lib_mod.addCMacro("HAVE_SYS_UIO_H", "");
    lib_mod.addCMacro("HAVE_SYS_SOCKET_H", "");
    lib_mod.addCMacro("HAVE_SYS_IOCTL_H", "");
    lib_mod.addCMacro("HAVE_SYS_TIME_H", "");
    lib_mod.addCMacro("HAVE_SYS_UN_H", "");
    lib_mod.addCMacro("HAVE_LONGLONG", "");
    lib_mod.addCMacro("HAVE_GETTIMEOFDAY", "");
    lib_mod.addCMacro("HAVE_INET_ADDR", "");
    lib_mod.addCMacro("HAVE_POLL", "");
    lib_mod.addCMacro("HAVE_SELECT", "");
    lib_mod.addCMacro("HAVE_SOCKET", "");
    lib_mod.addCMacro("HAVE_STRTOLL", "");
    lib_mod.addCMacro("HAVE_SNPRINTF", "");
    lib_mod.addCMacro("HAVE_O_NONBLOCK", "");

    _ = trans.addModule(b, "ssh2");

    const lib = b.addLibrary(
        .{
            .name = "ssh2",
            .linkage = .static,
            .root_module = lib_mod,
        },
    );

    lib.installHeadersDirectory(b.path("include"), ".", .{});

    b.installArtifact(lib);
}
