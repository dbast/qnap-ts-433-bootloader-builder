#!/usr/bin/env python3
# Boot an extlinux.conf entry via kexec. Requires kexec-tools and systemd.
# Mount the boot filesystem, then run:
#   sudo ./kexec-boot.py /mnt/boot/extlinux/extlinux.conf [LABEL|INDEX]
# Use --help for supported options and --dry-run to preview the commands.
# Run the embedded unit tests with: kexec-boot.py --self-test

import argparse
import os
import re
import shlex
import shutil
import subprocess
import sys
import unittest


def fail(msg):
    print(f"kexec-boot.py: {msg}", file=sys.stderr)
    sys.exit(1)


def parse_conf(path):
    default = None
    labels = {}
    current = None
    with open(path, encoding="utf-8", errors="replace", newline=None) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            key, *value = line.split(maxsplit=1)
            key = key.upper()
            rest = value[0] if value else ""
            if key == "DEFAULT":
                default = rest.split()[0] if rest else None
            elif key == "LABEL":
                if not rest:
                    fail(f"missing name after LABEL in {path}")
                current = rest.split()[0]
                if current in labels:
                    fail(f"duplicate LABEL {current!r} in {path}")
                labels[current] = {}
            elif current is None:
                continue  # global directive, irrelevant for kexec
            elif key in ("KERNEL", "LINUX"):
                labels[current]["kernel"] = rest
            elif key == "INITRD":
                if "initrd" in labels[current]:
                    fail(f"label {current!r} has multiple INITRD lines")
                labels[current]["initrd"] = rest
            elif key in ("FDT", "FDTDIR", "FDTOVERLAYS", "LOCALBOOT", "APPEND"):
                labels[current][key.lower()] = rest
            elif key == "MENU" and rest:
                directive, *title = rest.split(maxsplit=1)
                if directive.upper() == "LABEL" and title:
                    labels[current]["title"] = title[0]
    return default, labels


def resolve(conf_dir, root, p):
    # Per the syslinux spec: absolute paths start at the partition root,
    # relative paths start at the directory containing the config file.
    base = root if p.startswith("/") else conf_dir
    return os.path.normpath(os.path.join(base, p.lstrip("/")))


def cmdline_tokens(cmdline):
    # Match Linux kernel arguments without splitting double-quoted values.
    return re.findall(r'(?:[^\s"]|"[^"]*(?:"|$))+', cmdline)


def select_label(arg, labels):
    if arg.isdigit():
        index = int(arg)
        if index >= len(labels):
            fail(f"index {index} out of range (0..{len(labels) - 1})")
        return list(labels)[index]
    return arg


def _curses_menu(curses, default, labels, order):
    selected = order.index(default) if default in order else 0

    def run(stdscr):
        nonlocal selected
        curses.curs_set(0)
        while True:
            stdscr.erase()
            stdscr.addnstr(
                0, 0, "Boot entry (arrows, Enter, q to quit):", curses.COLS - 1
            )
            for i, name in enumerate(order):
                title = labels[name].get("title")
                line = f"{i}. {name}" + (f" - {title}" if title else "")
                attr = curses.A_REVERSE if i == selected else curses.A_NORMAL
                stdscr.addnstr(i + 2, 2, line, curses.COLS - 3, attr)
            key = stdscr.getch()
            if key in (curses.KEY_UP, ord("k")):
                selected = (selected - 1) % len(order)
            elif key in (curses.KEY_DOWN, ord("j")):
                selected = (selected + 1) % len(order)
            elif key in (curses.KEY_ENTER, 10, 13):
                return order[selected]
            elif key in (ord("q"), 27):
                fail("aborted")

    return curses.wrapper(run)


def pick_label(default, labels):
    order = list(labels)
    if sys.stdin.isatty() and sys.stdout.isatty() and os.environ.get("TERM"):
        try:
            import curses
        except ImportError:
            curses = None
        if curses is not None:
            try:
                return _curses_menu(curses, default, labels, order)
            except curses.error as e:
                print(f"warning: menu failed ({e}); using prompt", file=sys.stderr)
    print("Available labels:")
    for i, name in enumerate(order, 1):
        title = labels[name].get("title")
        mark = " (default)" if name == default else ""
        print(f"  {i}. {name}{': ' + title if title else ''}{mark}")
    fallback = default if default in labels else order[0]
    try:
        choice = input(f"Label [{fallback}]: ").strip()
    except EOFError:
        fail("no label given and stdin is not a terminal")
    if not choice:
        return fallback
    if choice.isdigit():  # menu prints 1-based numbers
        index = int(choice) - 1
        if not 0 <= index < len(order):
            fail(f"menu number {choice} out of range (1..{len(order)})")
        return order[index]
    if choice not in labels:
        fail(f"unknown label {choice!r}")
    return choice


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="kexec into an extlinux.conf entry from the Grml recovery system"
    )
    ap.add_argument(
        "conf", nargs="?", help="path to extlinux.conf on the mounted boot partition"
    )
    ap.add_argument(
        "label",
        nargs="?",
        help="LABEL to boot, or index N (0 = first entry; default: DEFAULT entry)",
    )
    ap.add_argument(
        "--boot-root",
        metavar="DIR",
        help="boot partition mount point (default: parent of the config directory)",
    )
    ap.add_argument("-y", "--yes", action="store_true", help="skip confirmation")
    ap.add_argument(
        "--append-extra",
        metavar="PARAMS",
        help="extra kernel parameters appended to the APPEND line",
    )
    ap.add_argument(
        "--no-nomsi",
        action="store_true",
        help="do not append pci=nomsi (default: appended, since MSI is "
        "broken after kexec on RK3568)",
    )
    ap.add_argument(
        "-n",
        "--dry-run",
        action="store_true",
        help="print the commands instead of running them (automatic without root)",
    )
    ap.add_argument("--self-test", action="store_true", help="execute integrated tests")
    args = ap.parse_args(argv)
    if args.self_test:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(Tests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if result.wasSuccessful() else 1
    if not args.conf:
        ap.error("the following arguments are required: conf")

    dry_run = args.dry_run or os.geteuid() != 0
    if not shutil.which("kexec"):
        msg = "kexec not found (install kexec-tools)"
        if not dry_run:
            fail(msg)
        print(f"warning: {msg}", file=sys.stderr)
    if not dry_run and (
        not shutil.which("systemctl") or not os.path.isdir("/run/systemd/system")
    ):
        fail("systemctl and a running systemd are required for kexec")
    if not os.path.isfile(args.conf):
        fail(f"{args.conf} not found (is the boot partition mounted?)")

    conf_dir = os.path.dirname(os.path.abspath(args.conf))
    root = (
        os.path.abspath(args.boot_root) if args.boot_root else os.path.dirname(conf_dir)
    )
    if not os.path.isdir(root):
        fail(f"boot partition root is not a directory: {root}")
    default, labels = parse_conf(args.conf)
    if not labels:
        fail(f"no LABEL entries in {args.conf}")
    label = (
        select_label(args.label, labels) if args.label else pick_label(default, labels)
    )
    if label not in labels:
        fail(f"label {label!r} not found in {args.conf} (have: {', '.join(labels)})")
    entry = labels[label]

    for directive in ("fdtoverlays", "localboot"):
        if directive in entry:
            fail(f"label {label!r}: {directive.upper()} is not supported")
    if "fdtdir" in entry and not entry.get("fdt"):
        fail(f"label {label!r}: FDTDIR requires an explicit FDT path for kexec")

    kernel = entry.get("kernel") or fail(f"label {label!r} has no LINUX/KERNEL line")
    kernel = resolve(conf_dir, root, kernel)
    if not os.path.isfile(kernel):
        fail(f"kernel not found: {kernel}")

    append = entry.get("append", "")
    initrd = entry.get("initrd")
    if initrd is None:
        initrds = [
            token[7:].strip('"')
            for token in cmdline_tokens(append)
            if token.startswith("initrd=")
        ]
        if len(initrds) > 1:
            fail(f"label {label!r} has multiple initrd= arguments")
        initrd = initrds[0] if initrds else None
    if initrd is not None:
        if not initrd:
            fail(f"label {label!r} has an empty initrd path")
        if "," in initrd:
            fail(f"label {label!r}: multiple initrd images are not supported")
        initrd = resolve(conf_dir, root, initrd)
        if not os.path.isfile(initrd):
            fail(f"initrd declared but missing: {initrd}")
    else:
        print("warning: no initrd specified", file=sys.stderr)
    if not append and not args.append_extra:
        print("warning: no kernel parameters specified in APPEND", file=sys.stderr)

    cmd = ["kexec", "-l", kernel]
    if initrd:
        cmd.append(f"--initrd={initrd}")
    if "fdt" in entry:
        fdt = resolve(conf_dir, root, entry["fdt"])
        if not os.path.isfile(fdt):
            fail(f"FDT declared but missing: {fdt}")
        cmd.append(f"--dtb={fdt}")
    extra = args.append_extra or ""
    nomsi = ""
    if not args.no_nomsi and "pci=nomsi" not in cmdline_tokens(f"{append} {extra}"):
        nomsi = "pci=nomsi"
    append = " ".join(filter(None, (append, nomsi, extra)))
    if append:
        cmd.append(f"--append={append}")

    reboot = ["systemctl", "kexec"]
    print(f"Label: {label}")
    print(f"Command to run: {shlex.join(cmd)} && {shlex.join(reboot)}", flush=True)
    if dry_run:
        print(
            "dry run: rerun as root / via sudo without --dry-run to execute these commands"
        )
        return
    if not args.yes:
        try:
            if input("Load and boot now? [y/N] ").strip().lower() not in ("y", "yes"):
                return
        except EOFError:
            fail("confirmation needs a terminal, or pass -y")

    try:
        subprocess.run(cmd, check=True)
    except (OSError, subprocess.CalledProcessError) as error:
        fail(f"could not load the kernel: {error}")
    try:
        subprocess.run(reboot, check=True)
    except (OSError, subprocess.CalledProcessError) as error:
        fail(
            f"systemctl kexec failed: {error}; the target kernel may still be loaded "
            "and a regular reboot can use it"
        )


# Adapted from a real NixOS generic-extlinux-compatible extlinux.conf.
SAMPLE_CONF = """\
DEFAULT nixos-default
TIMEOUT 50
MENU TITLE NixOS boot menu

LABEL nixos-default
  MENU LABEL NixOS - Default
  LINUX ../nixos/linux-7.3.8-Image
  INITRD ../nixos/initrd-linux-7.3.8
  APPEND init=/nix/store/nixos-system-qnas-26.11/init console=ttyS2,115200n8 root=fstab
  FDT ../nixos/dtbs/rockchip/rk3568-qnap-ts433-pcb-12-10.dtb

LABEL nixos-155-default
  MENU LABEL NixOS - Configuration 155-default (2026-12-17 17:19 - 26.11)
  LINUX ../nixos/linux-7.3.8-Image

LABEL nixos-151-default
  LINUX /nixos/linux-7.3.7-Image
"""


class Tests(unittest.TestCase):
    def setUp(self):
        import tempfile

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = tmp.name
        self.conf = self.write_file("extlinux/extlinux.conf", SAMPLE_CONF)
        self.conf_dir = os.path.dirname(self.conf)
        self.default, self.labels = parse_conf(self.conf)
        self.kernel = self.write_file("nixos/linux-7.3.8-Image")
        self.initrd = self.write_file("nixos/initrd-linux-7.3.8")
        self.fdt = self.write_file(
            "nixos/dtbs/rockchip/rk3568-qnap-ts433-pcb-12-10.dtb"
        )

    def write_file(self, relative, contents=""):
        path = os.path.join(self.root, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as file:
            file.write(contents)
        return path

    def test_parse_default_and_order(self):
        self.assertEqual(self.default, "nixos-default")
        self.assertEqual(
            list(self.labels),
            ["nixos-default", "nixos-155-default", "nixos-151-default"],
        )

    def test_parse_entry_fields(self):
        e = self.labels["nixos-default"]
        self.assertTrue(e["kernel"].endswith("linux-7.3.8-Image"))
        self.assertTrue(e["initrd"].endswith("initrd-linux-7.3.8"))
        self.assertTrue(e["fdt"].endswith("rk3568-qnap-ts433-pcb-12-10.dtb"))
        self.assertIn("console=ttyS2,115200n8", e["append"])
        self.assertEqual(e["title"], "NixOS - Default")

    def test_relative_paths_resolve_against_conf_dir(self):
        # ../nixos/x from <root>/extlinux/ must land in <root>/nixos/x,
        # not in the parent of the mount point.
        e = self.labels["nixos-default"]
        p = resolve(self.conf_dir, self.root, e["kernel"])
        self.assertEqual(p, self.kernel)

    def test_absolute_paths_resolve_against_partition_root(self):
        e = self.labels["nixos-151-default"]
        p = resolve(self.conf_dir, self.root, e["kernel"])
        self.assertEqual(p, os.path.join(self.root, "nixos/linux-7.3.7-Image"))

    def test_select_label(self):
        self.assertEqual(select_label("0", self.labels), "nixos-default")
        self.assertEqual(select_label("2", self.labels), "nixos-151-default")
        self.assertEqual(
            select_label("nixos-155-default", self.labels), "nixos-155-default"
        )

    def test_select_label_out_of_range_exits(self):
        with self.assertRaises(SystemExit):
            select_label("3", self.labels)

    def pick_with_input(self, line):
        import contextlib
        import io
        from unittest import mock

        with (
            mock.patch.object(sys, "stdin", io.StringIO(line)),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            return pick_label(self.default, self.labels)

    def test_pick_label_empty_input_uses_default(self):
        self.default = "nixos-155-default"
        self.assertEqual(self.pick_with_input("\n"), "nixos-155-default")
        self.default = "missing"
        self.assertEqual(self.pick_with_input("\n"), "nixos-default")

    def test_pick_label_menu_number_is_one_based(self):
        self.assertEqual(self.pick_with_input("2\n"), "nixos-155-default")

    def test_pick_label_by_name(self):
        self.assertEqual(
            self.pick_with_input("nixos-151-default\n"), "nixos-151-default"
        )

    def test_pick_label_unknown_exits(self):
        with self.assertRaises(SystemExit):
            self.pick_with_input("nope\n")

    def run_cli(
        self, *args, conf=None, status=0, uid=0, missing=None, run_results=None
    ):
        import contextlib
        import io
        from unittest import mock

        out, err = io.StringIO(), io.StringIO()
        isdir = os.path.isdir
        with (
            mock.patch.object(os, "geteuid", return_value=uid),
            mock.patch.object(
                shutil,
                "which",
                side_effect=lambda tool: None if tool == missing else tool,
            ),
            mock.patch.object(
                os.path,
                "isdir",
                side_effect=lambda path: path == "/run/systemd/system" or isdir(path),
            ),
            mock.patch.object(subprocess, "run", side_effect=run_results) as run,
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(err),
        ):
            try:
                result = main([*args, conf or self.conf, "0"])
            except SystemExit as error:
                result = error.code
        self.assertEqual(result or 0, status, err.getvalue())
        return out.getvalue(), err.getvalue(), run

    def test_dry_run_prints_exact_commands(self):
        cmd = [
            "kexec",
            "-l",
            self.kernel,
            f"--initrd={self.initrd}",
            f"--dtb={self.fdt}",
            (
                "--append=init=/nix/store/nixos-system-qnas-26.11/init "
                "console=ttyS2,115200n8 root=fstab pci=nomsi"
            ),
        ]
        for args, uid in [((), 1000), (("--dry-run",), 0)]:
            with self.subTest(uid=uid):
                out, _, run = self.run_cli(*args, uid=uid, missing="kexec")
                self.assertIn(
                    f"Command to run: {shlex.join(cmd)} && systemctl kexec\n", out
                )
                self.assertIn("run as root / via sudo", out)
                run.assert_not_called()

    def test_append_extra(self):
        extra = 'pci=nomsi example="one two  two three"'
        out, _, _ = self.run_cli("--dry-run", "--append-extra", extra)
        self.assertIn(f"{extra}' && systemctl kexec", out)
        self.assertEqual(out.count("pci=nomsi"), 1)

    def test_no_nomsi_opt_out(self):
        out, _, _ = self.run_cli("--dry-run", "--no-nomsi")
        self.assertNotIn("pci=nomsi", out)

    def test_boot_root_override_and_initrd_from_append(self):
        kernel = self.write_file("Image")
        initrd = self.write_file("boot/initrd image")
        conf = self.write_file(
            "boot/extlinux/extlinux.conf",
            'LABEL\tlinux\nLINUX\t/Image\nAPPEND\troot=fstab initrd="../initrd image" pci=nomsi\n',
        )
        out, _, _ = self.run_cli("--dry-run", "--boot-root", self.root, conf=conf)
        self.assertIn(
            f"kexec -l {shlex.quote(kernel)} {shlex.quote(f'--initrd={initrd}')}", out
        )
        self.assertEqual(out.count("pci=nomsi"), 1)

    def test_rejects_unsupported_or_incomplete_entries(self):
        self.write_file("Image")
        for config, message in (
            ("INITRD /one,/two", "multiple initrd images"),
            ("APPEND initrd=/one,/two", "multiple initrd images"),
            ("FDTDIR /dtbs", "FDTDIR requires an explicit FDT"),
            ("FDTOVERLAYS /overlay.dtbo", "FDTOVERLAYS is not supported"),
            ("LOCALBOOT 0", "LOCALBOOT is not supported"),
        ):
            with self.subTest(config=config):
                conf = self.write_file(
                    "extlinux/unsupported.conf",
                    f"LABEL linux\nLINUX /Image\n{config}\n",
                )
                out, err, run = self.run_cli("--dry-run", conf=conf, status=1)
                self.assertIn(message, err)
                self.assertNotIn("Command to run:", out)
                run.assert_not_called()

    def test_rejects_missing_label_name(self):
        conf = self.write_file("extlinux/unnamed.conf", "LABEL\n")
        _, err, _ = self.run_cli("--dry-run", conf=conf, status=1)
        self.assertIn("missing name after LABEL", err)

    def test_missing_systemctl_prevents_load(self):
        _, err, run = self.run_cli("--yes", status=1, missing="systemctl")
        self.assertIn("systemctl and a running systemd are required", err)
        run.assert_not_called()

    def test_failed_handoff_warns_kernel_may_still_be_loaded(self):
        reboot = ["systemctl", "kexec"]
        _, err, run = self.run_cli(
            "--yes",
            status=1,
            run_results=[None, subprocess.CalledProcessError(1, reboot)],
        )
        self.assertEqual(run.call_count, 2)
        run.assert_called_with(reboot, check=True)
        self.assertIn("the target kernel may still be loaded", err)


if __name__ == "__main__":
    sys.exit(main())
