from __future__ import annotations

import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


MODULE_PATH = Path(__file__).resolve().parents[2] / "VoiceHub/build/vendor_dylibs.py"
SPEC = importlib.util.spec_from_file_location("vendor_dylibs", MODULE_PATH)
assert SPEC and SPEC.loader
VENDOR = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(VENDOR)


class VendorDylibTests(unittest.TestCase):
    def setUp(self):
        rpaths = patch.object(VENDOR, "_rpaths", return_value=[])
        rpaths.start()
        self.addCleanup(rpaths.stop)

    def test_rewrite_removes_and_verifies_rpaths(self):
        with patch.object(VENDOR, "_nonsystem_deps", return_value=[]), \
             patch.object(VENDOR, "_rpaths", side_effect=[["/tmp/build/lib"], []]), \
             patch.object(VENDOR.subprocess, "run") as run:
            VENDOR.rewrite("binary", is_lib=False)
            self.assertIn(["install_name_tool", "-delete_rpath", "/tmp/build/lib", "binary"],
                          [call.args[0] for call in run.call_args_list])

    def test_verify_rejects_remaining_rpaths(self):
        with patch.object(VENDOR, "_rpaths", return_value=["/tmp/build/lib"]):
            with self.assertRaisesRegex(RuntimeError, "unexpected rpath"):
                VENDOR.verify_rewritten("binary")

    def test_otool_failures_are_fatal(self) -> None:
        with patch.object(VENDOR.subprocess, "run") as run:
            run.side_effect = subprocess.CalledProcessError(1, ["otool"])
            with self.assertRaises(subprocess.CalledProcessError):
                VENDOR._otool_L("binary")
            self.assertTrue(run.call_args.kwargs["check"])

    def test_unresolved_nonsystem_dependency_is_fatal(self) -> None:
        with patch.object(VENDOR, "_otool_L", return_value=["@rpath/libmissing.dylib"]), \
             patch.object(VENDOR, "_install_ids", return_value=set()), \
             patch.object(VENDOR, "_rpaths", return_value=[]):
            with self.assertRaisesRegex(RuntimeError, "unresolved non-system dependency"):
                list(VENDOR._nonsystem_deps("binary"))

    def test_rewrite_checks_install_name_and_signature_commands(self) -> None:
        with patch.object(VENDOR, "_nonsystem_deps", return_value=[]), \
             patch.object(VENDOR.subprocess, "run") as run:
            VENDOR.rewrite("libexample.dylib", is_lib=True)
            self.assertGreaterEqual(run.call_count, 2)
            self.assertTrue(all(call.kwargs.get("check") for call in run.call_args_list))

    def test_dylib_install_id_is_not_treated_as_a_dependency(self) -> None:
        install_id = "@rpath/libexample.1.dylib"
        with patch.object(VENDOR, "_install_ids", return_value={install_id}), \
             patch.object(VENDOR, "_otool_L", return_value=[install_id]):
            self.assertEqual(list(VENDOR._nonsystem_deps("libexample.1.2.3.dylib")), [])

    def test_universal_binary_ids_of_every_slice_are_its_own(self) -> None:
        # protobuf's _message.abi3.so: a different relative bazel-out id per slice.
        x86 = "bazel-out/k8-opt-ST-1/bin/python/lib_message_binary.so"
        arm = "bazel-out/k8-opt-ST-2/bin/python/lib_message_binary.so"
        otool_d = f"m.so (architecture x86_64):\n{x86}\nm.so (architecture arm64):\n{arm}\n"
        otool_l = (f"m.so (architecture x86_64):\n\t{x86} (compatibility version 0.0.0)\n"
                   "\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n"
                   f"m.so (architecture arm64):\n\t{arm} (compatibility version 0.0.0)\n"
                   "\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n")
        outputs = {"-D": otool_d, "-L": otool_l}
        with patch.object(VENDOR, "_run_text", side_effect=lambda args: outputs[args[1]]):
            self.assertEqual(VENDOR._install_ids("m.so"), {x86, arm})
            self.assertEqual(VENDOR._otool_L("m.so"),
                             [x86, "/usr/lib/libSystem.B.dylib", arm, "/usr/lib/libSystem.B.dylib"])
            self.assertEqual(list(VENDOR._nonsystem_deps("m.so")), [])

    def test_unresolved_dependency_in_a_later_slice_is_still_fatal(self) -> None:
        otool_d = "m.dylib (architecture x86_64):\n@rpath/m.dylib\nm.dylib (architecture arm64):\n@rpath/m.dylib\n"
        otool_l = ("m.dylib (architecture x86_64):\n\t@rpath/m.dylib (compatibility version 0.0.0)\n"
                   "m.dylib (architecture arm64):\n\t@rpath/m.dylib (compatibility version 0.0.0)\n"
                   "\t@rpath/libmissing.dylib (compatibility version 0.0.0)\n")
        outputs = {"-D": otool_d, "-L": otool_l}
        with patch.object(VENDOR, "_run_text", side_effect=lambda args: outputs[args[1]]):
            with self.assertRaisesRegex(RuntimeError, "libmissing"):
                list(VENDOR._nonsystem_deps("m.dylib"))

    def test_basename_collisions_are_fatal(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            first = root / "first" / "libsame.dylib"
            second = root / "second" / "libsame.dylib"
            libdir = root / "lib"
            first.parent.mkdir()
            second.parent.mkdir()
            libdir.mkdir()
            first.write_bytes(b"first")
            second.write_bytes(b"second")
            with patch.object(
                VENDOR, "_nonsystem_deps", return_value=[("@rpath/libsame.dylib", str(second))]
            ):
                with self.assertRaisesRegex(RuntimeError, "basename collision"):
                    VENDOR.collect("owner", str(libdir), {"libsame.dylib": str(first)})

    def test_postverification_rejects_dependencies_not_rewritten_into_bundle(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            dependency = Path(temporary) / "external.dylib"
            dependency.write_bytes(b"external")
            with patch.object(VENDOR, "_install_ids", return_value=set()), \
                 patch.object(VENDOR, "_otool_L", return_value=[str(dependency)]):
                with self.assertRaisesRegex(RuntimeError, "was not rewritten"):
                    VENDOR.verify_rewritten("binary")

    def test_postverification_checks_signature(self) -> None:
        with patch.object(VENDOR, "_install_ids", return_value=set()), \
             patch.object(VENDOR, "_otool_L", return_value=[]), \
             patch.object(VENDOR.subprocess, "run") as run:
            VENDOR.verify_rewritten("binary")
            self.assertEqual(run.call_args.args[0][:3], ["codesign", "--verify", "--strict"])
            self.assertTrue(run.call_args.kwargs["check"])


class RealMachOTests(unittest.TestCase):
    @unittest.skipUnless(__import__("sys").platform == "darwin", "otool requires macOS")
    def test_real_runtime_rpath_and_identity_are_sanitized(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "fixture.c"
            source.write_text("int fixture(void) { return 1; }\n")
            binary = root / "libfixture.dylib"
            subprocess.run(["xcrun", "clang", "-dynamiclib", str(source), "-o", str(binary),
                            "-Wl,-rpath,/tmp/voicehub-build-fixture", "-Wl,-install_name,/tmp/build/libfixture.dylib"],
                           check=True, capture_output=True)
            self.assertIn("/tmp/voicehub-build-fixture", VENDOR._rpaths(str(binary)))
            VENDOR.sanitize_tree(str(root))
            self.assertEqual(VENDOR._rpaths(str(binary)), [])
            self.assertEqual(VENDOR._install_ids(str(binary)), {"@loader_path/libfixture.dylib"})


if __name__ == "__main__":
    unittest.main()