from __future__ import annotations

import inspect
import os
from pathlib import Path
import sys
import tempfile
import unittest


python_dir = os.environ.get("OUTFIT_TEST_PYTHON_DIR")
if not python_dir:
    raise RuntimeError("OUTFIT_TEST_PYTHON_DIR must point to the built extensions")
sys.path.insert(0, str(Path(python_dir).resolve()))

import Outfit3baToUBE  # noqa: E402
import OutfitTo3ba  # noqa: E402


class BindingContractTest(unittest.TestCase):
    def test_signatures(self) -> None:
        self.assertEqual(
            str(inspect.signature(Outfit3baToUBE.convert)),
            "(mod_dir, default_config=None, configs=None, ref_root='ref', out_dir='.')",
        )
        self.assertEqual(
            str(inspect.signature(OutfitTo3ba.convert)),
            "(mod_dir, ref_root='ref', out_dir='.')",
        )

    def test_ube_empty_project_stats(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            mod = root / "Empty Mod"
            mod.mkdir()
            result = Outfit3baToUBE.convert(
                str(mod),
                default_config=None,
                ref_root=str(root / "ref"),
                out_dir=str(root / "out"),
            )
            self.assertEqual(result, {"converted": 0, "skipped": 0})

    def test_ube_omitted_reference_uses_release_for_empty_project(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            mod = root / "Empty Mod"
            mod.mkdir()
            result = Outfit3baToUBE.convert(
                str(mod), ref_root=str(root / "ref"), out_dir=str(root / "out")
            )
            self.assertEqual(result, {"converted": 0, "skipped": 0})

    def test_ube_unknown_reference_is_not_loaded_without_tasks(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            mod = root / "Empty Mod"
            mod.mkdir()
            expected = {"converted": 0, "skipped": 0}
            self.assertEqual(
                Outfit3baToUBE.convert(
                    str(mod),
                    default_config={"ref": "not-a-reference"},
                    ref_root=str(root / "ref"),
                    out_dir=str(root / "out"),
                ),
                expected,
            )

    def test_ube_rejects_unknown_reference_before_loading_task_nif(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            mod = root / "Test Mod"
            bodyslide = mod / "CalienteTools" / "BodySlide"
            slider_sets = bodyslide / "SliderSets"
            shape_data = bodyslide / "ShapeData" / "Test Outfit"
            slider_sets.mkdir(parents=True)
            shape_data.mkdir(parents=True)
            (slider_sets / "Test Outfit.osp").write_text(
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<SliderSetInfo version="1">\n'
                '  <SliderSet name="Test Outfit">\n'
                '    <DataFolder>Test Outfit</DataFolder>\n'
                '    <SourceFile>Test Outfit.nif</SourceFile>\n'
                '    <OutputPath>meshes/test</OutputPath>\n'
                '    <OutputFile>Test Outfit</OutputFile>\n'
                '    <Shape target="Outfit">Outfit</Shape>\n'
                '  </SliderSet>\n'
                '</SliderSetInfo>\n',
                encoding="utf-8",
            )
            # Discovery needs an existing source; parsing this placeholder must
            # never happen before the unknown reference is rejected.
            (shape_data / "Test Outfit.nif").write_bytes(b"not a NIF")
            with self.assertRaisesRegex(RuntimeError, "^InvalidReference$"):
                Outfit3baToUBE.convert(
                    str(mod),
                    default_config={"ref": "not-a-reference"},
                    ref_root=str(root / "ref"),
                    out_dir=str(root / "out"),
                )

    def test_ube_rejects_invalid_per_outfit_config(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "^InvalidConf$"):
            Outfit3baToUBE.convert("__missing_mod__", configs=[{}])
        with self.assertRaisesRegex(RuntimeError, "^InvalidConf$"):
            Outfit3baToUBE.convert(
                "__missing_mod__",
                configs=[{"outfit": "A", "outfits": ["B"]}],
            )

    def test_ba3_empty_project_when_refs_are_provided(self) -> None:
        ref_root = os.environ.get("OUTFIT_TEST_REF_ROOT")
        if not ref_root:
            self.skipTest("OUTFIT_TEST_REF_ROOT is not set")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            mod = root / "Empty Mod"
            mod.mkdir()
            result = OutfitTo3ba.convert(
                str(mod), ref_root=ref_root, out_dir=str(root / "out")
            )
            self.assertIsNone(result)


if __name__ == "__main__":
    unittest.main(verbosity=2)
