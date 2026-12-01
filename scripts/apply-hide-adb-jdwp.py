#!/usr/bin/env python3
"""
Apply SUSFS ADB/JDWP socket hiding cleanly on Linux 6.12.69 + SUSFS 2.4.0+.

Hides /dev/socket/adbd and @jdwp-control from non-system apps (UID >= 10000) across:
  1. include/linux/susfs_def.h  (SUSFS_FILLDIR_SKIP helper)
  2. fs/readdir.c               (all 5 filldir variants)
  3. fs/susfs.c                 (susfs_is_inode_sus_path socket check)
  4. net/unix/af_unix.c         (unix bind/connect & /proc/net/unix filtering, CFI-safe)

Every anchor is verified strictly; any mismatch aborts the build.
"""
import pathlib
import sys


def patch_file(path: pathlib.Path, fn):
    orig = path.read_text(encoding="utf-8")
    updated = fn(orig)
    if updated == orig:
        sys.exit(f"ERROR: no changes produced for {path}")
    path.write_text(updated, encoding="utf-8")
    print(f"hide_adb_jdwp: patched {path}")


def patch_susfs_def(s: str) -> str:
    if "SUSFS_FILLDIR_SKIP" in s:
        return s
    anchor = "#include <linux/string.h>\n"
    if s.count(anchor) != 1:
        sys.exit(f"susfs_def.h: expected 1 anchor, found {s.count(anchor)}")
    add = (
        "#include <linux/cred.h>\n"
        "#include <linux/version.h>\n\n"
        "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0)\n"
        "#define SUSFS_FILLDIR_SKIP true\n"
        "#else\n"
        "#define SUSFS_FILLDIR_SKIP 0\n"
        "#endif\n"
    )
    return s.replace(anchor, anchor + add, 1)


def patch_readdir(s: str) -> str:
    old = (
        "\tinode = ilookup(buf->sb, ino);\n"
        "\tif (!inode) {\n"
        "\t\tgoto orig_flow;\n"
        "\t}\n"
    )
    new = (
        "\tinode = ilookup(buf->sb, ino);\n"
        "\tif (!inode) {\n"
        "\t\tif (unlikely(d_type == DT_SOCK && namlen == 4 &&\n"
        "\t\t\t     !memcmp(name, \"adbd\", 4) &&\n"
        "\t\t\t     susfs_is_current_app_uid()))\n"
        "\t\t\treturn SUSFS_FILLDIR_SKIP;\n"
        "\t\tgoto orig_flow;\n"
        "\t}\n"
    )
    count = s.count(old)
    if count != 5:
        sys.exit(f"fs/readdir.c: expected 5 SUSFS ilookup blocks, found {count}")
    return s.replace(old, new)


def patch_susfs_c(s: str) -> str:
    marker = "bool susfs_is_inode_sus_path(struct inode *inode)\n{"
    idx = s.find(marker)
    if idx < 0:
        sys.exit("fs/susfs.c: susfs_is_inode_sus_path() not found")
    anchor = "\tif (uid < 10000) {\n\t\treturn false;\n\t}\n"
    pos = s.find(anchor, idx)
    if pos < 0 or pos - idx > 400:
        sys.exit("fs/susfs.c: uid < 10000 anchor inside susfs_is_inode_sus_path() not found")
    insert = (
        "\tif (unlikely(S_ISSOCK(inode->i_mode))) {\n"
        "\t\tstruct dentry *dentry;\n"
        "\t\trcu_read_lock();\n"
        "\t\tdentry = hlist_entry_safe(READ_ONCE(inode->i_dentry.first),\n"
        "\t\t\t\t\t  struct dentry, d_u.d_alias);\n"
        "\t\tif (dentry && !strcmp(dentry->d_name.name, \"adbd\") &&\n"
        "\t\t    dentry->d_parent && !strcmp(dentry->d_parent->d_name.name, \"socket\")) {\n"
        "\t\t\trcu_read_unlock();\n"
        "\t\t\treturn true;\n"
        "\t\t}\n"
        "\t\trcu_read_unlock();\n"
        "\t}\n"
    )
    cut = pos + len(anchor)
    return s[:cut] + insert + s[cut:]


def patch_af_unix(s: str) -> str:
    inc_anchor = "#include <linux/mount.h>\n"
    if s.count(inc_anchor) != 1:
        sys.exit("af_unix.c: #include <linux/mount.h> anchor mismatch")
    s = s.replace(
        inc_anchor,
        inc_anchor + "#ifdef CONFIG_KSU_SUSFS\n#include <linux/susfs_def.h>\n#endif\n",
        1,
    )

    ops_anchor = "static const struct proto_ops unix_stream_ops = {\n"
    if s.count(ops_anchor) != 1:
        sys.exit("af_unix.c: unix_stream_ops anchor mismatch")

    helpers = """#ifdef CONFIG_KSU_SUSFS
static bool susfs_is_hidden_adb_jdwp_addr(struct sockaddr *uaddr, int addr_len)
{
\tstruct sockaddr_un *sunaddr = (struct sockaddr_un *)uaddr;
\tint path_len;

\tif (!uaddr || addr_len <= offsetof(struct sockaddr_un, sun_path) ||
\t    addr_len > sizeof(*sunaddr) || sunaddr->sun_family != AF_UNIX)
\t\treturn false;

\tif (!susfs_is_current_app_uid())
\t\treturn false;

\tpath_len = addr_len - offsetof(struct sockaddr_un, sun_path);
\tif (!sunaddr->sun_path[0]) {
\t\treturn (path_len == 13 &&
\t\t\t!memcmp(sunaddr->sun_path + 1, "jdwp-control", 12)) ||
\t\t       (path_len > 13 &&
\t\t\t!memcmp(sunaddr->sun_path + 1, "jdwp-control", 12) &&
\t\t\tsunaddr->sun_path[13] == '\\0');
\t}

\treturn (path_len >= 16 &&
\t\t!strncmp(sunaddr->sun_path, "/dev/socket/adbd", 16) &&
\t\t(path_len == 16 || sunaddr->sun_path[16] == '\\0')) ||
\t       (path_len >= 11 &&
\t\t!strncmp(sunaddr->sun_path, "/dev/socket", 11) &&
\t\tstrnstr(sunaddr->sun_path, "/adbd", path_len));
}

static int susfs_unix_bind(struct socket *sock, struct sockaddr *uaddr, int addr_len)
{
\tif (unlikely(susfs_is_hidden_adb_jdwp_addr(uaddr, addr_len))) {
\t\tstruct sockaddr_un *sunaddr = (struct sockaddr_un *)uaddr;

\t\tif (sunaddr->sun_path[0])
\t\t\treturn -EACCES;
\t\treturn 0;
\t}
\treturn unix_bind(sock, uaddr, addr_len);
}

static int susfs_unix_stream_connect(struct socket *sock, struct sockaddr *uaddr,
\t\t\t\t     int addr_len, int flags)
{
\tif (unlikely(susfs_is_hidden_adb_jdwp_addr(uaddr, addr_len))) {
\t\tstruct sockaddr_un *sunaddr = (struct sockaddr_un *)uaddr;

\t\treturn sunaddr->sun_path[0] ? -ENOENT : -ECONNREFUSED;
\t}
\treturn unix_stream_connect(sock, uaddr, addr_len, flags);
}

static int susfs_unix_dgram_connect(struct socket *sock, struct sockaddr *addr,
\t\t\t\t    int alen, int flags)
{
\tif (unlikely(susfs_is_hidden_adb_jdwp_addr(addr, alen))) {
\t\tstruct sockaddr_un *sunaddr = (struct sockaddr_un *)addr;

\t\treturn sunaddr->sun_path[0] ? -ENOENT : -ECONNREFUSED;
\t}
\treturn unix_dgram_connect(sock, addr, alen, flags);
}
#endif

"""
    s = s.replace(ops_anchor, helpers + ops_anchor, 1)

    stream_bind = "\t.bind =\t\tunix_bind,\n\t.connect =\tunix_stream_connect,\n"
    stream_repl = (
        "#ifdef CONFIG_KSU_SUSFS\n"
        "\t.bind =\t\tsusfs_unix_bind,\n"
        "\t.connect =\tsusfs_unix_stream_connect,\n"
        "#else\n"
        "\t.bind =\t\tunix_bind,\n"
        "\t.connect =\tunix_stream_connect,\n"
        "#endif\n"
    )
    if s.count(stream_bind) != 2:
        sys.exit(f"af_unix.c: expected 2 stream/seqpacket proto_ops blocks, found {s.count(stream_bind)}")
    s = s.replace(stream_bind, stream_repl)

    dgram_bind = "\t.bind =\t\tunix_bind,\n\t.connect =\tunix_dgram_connect,\n"
    dgram_repl = (
        "#ifdef CONFIG_KSU_SUSFS\n"
        "\t.bind =\t\tsusfs_unix_bind,\n"
        "\t.connect =\tsusfs_unix_dgram_connect,\n"
        "#else\n"
        "\t.bind =\t\tunix_bind,\n"
        "\t.connect =\tunix_dgram_connect,\n"
        "#endif\n"
    )
    if s.count(dgram_bind) != 1:
        sys.exit(f"af_unix.c: expected 1 dgram proto_ops block, found {s.count(dgram_bind)}")
    s = s.replace(dgram_bind, dgram_repl, 1)

    seq_anchor = "\t\tstruct unix_sock *u = unix_sk(s);\n\t\tunix_state_lock(s);\n"
    seq_add = """#ifdef CONFIG_KSU_SUSFS
\t\tif (u->addr && susfs_is_current_app_uid()) {
\t\t\tint path_len = u->addr->len - offsetof(struct sockaddr_un, sun_path);
\t\t\tconst char *sp = u->addr->name->sun_path;
\t\t\tif (path_len > 0) {
\t\t\t\tif (!sp[0] && path_len >= 13 && !memcmp(sp + 1, "jdwp-control", 12)) {
\t\t\t\t\tunix_state_unlock(s);
\t\t\t\t\treturn 0;
\t\t\t\t}
\t\t\t\tif (sp[0] && path_len >= 16 && !memcmp(sp, "/dev/socket/adbd", 16)) {
\t\t\t\t\tunix_state_unlock(s);
\t\t\t\t\treturn 0;
\t\t\t\t}
\t\t\t}
\t\t}
#endif
"""
    if s.count(seq_anchor) != 1:
        sys.exit(f"af_unix.c: expected 1 unix_seq_show anchor, found {s.count(seq_anchor)}")
    s = s.replace(seq_anchor, seq_anchor + seq_add, 1)
    return s


def main():
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
    patch_file(root / "include/linux/susfs_def.h", patch_susfs_def)
    patch_file(root / "fs/readdir.c", patch_readdir)
    patch_file(root / "fs/susfs.c", patch_susfs_c)
    patch_file(root / "net/unix/af_unix.c", patch_af_unix)


if __name__ == "__main__":
    main()
