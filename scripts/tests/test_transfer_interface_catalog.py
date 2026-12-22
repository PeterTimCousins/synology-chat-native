import json
import importlib.util
from pathlib import Path
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("transfer_format_contracts", ROOT / "scripts/native_localization_formats.py")
FORMATS = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(FORMATS)


class TransferInterfaceCatalogTests(unittest.TestCase):
    def test_named_failure_constructors_localize_only_source_owned_literals(self):
        sources = list((ROOT / "Sources/SynologyChatNative").rglob("*.swift"))
        types = set()
        for source in sources:
            types.update(re.findall(r'(?:struct|enum)\s+(\w+)\s*:[^{\n]*LocalizedError', source.read_text()))
        types -= {"ChatTransferError", "Failure"}
        pattern = re.compile(r'\b(' + '|'.join(sorted(types)) + r')\([^\n]*?\bmessage:\s*"')
        offenders = []
        for source in sources:
            if any(part in source.name for part in ("Probe", "Fixture", "Checks")) or source.name == "main.swift":
                continue
            if pattern.search(source.read_text()):
                offenders.append(str(source.relative_to(ROOT)))
        self.assertEqual(offenders, [], "Localize known constructor literals at their producer; preserve supplied message values")

    def test_native_error_description_fallbacks_use_explicit_interface_keys(self):
        offenders = []
        for source in (ROOT / "Sources/SynologyChatNative").rglob("*.swift"):
            # CLI diagnostics and the original wrapper are outside this native
            # product-presentation pass. Supplied error descriptions stay raw.
            if any(part in source.name for part in ("Probe", "Fixture", "Checks")) or source.name in ("main.swift", "SetupWindowController.swift"):
                continue
            if re.search(r'\?\.errorDescription\s*\?\?\s*"', source.read_text()):
                offenders.append(str(source.relative_to(ROOT)))
        self.assertEqual(offenders, [])

    def test_explicit_producer_keys_exist_and_use_typed_formats(self):
        catalog = json.loads(subprocess.check_output([
            "plutil", "-convert", "json", "-o", "-",
            str(ROOT / "Sources/SynologyChatNative/Resources/en.lproj/Localizable.strings"),
        ]))
        contracts = {"text": {}, "integer": {1: "signed:ll"}, "object": {1: "object"}, "objects": {1: "object", 2: "object"}}
        audited = 0
        for source in (ROOT / "Sources/SynologyChatNative").rglob("*.swift"):
            for method, literal in re.findall(r'NativeLocalizedStrings\.(text|integer|object|objects)\(\s*("(?:\\.|[^"\\])*")', source.read_text()):
                key = json.loads(literal)
                self.assertTrue(key in catalog, (source.name, key))
                self.assertEqual(FORMATS.scalar_format_contract(key), contracts[method], (source.name, key))
                audited += 1
        self.assertGreater(audited, 100)

    def test_migrated_recovery_producers_and_fallbacks_do_not_emit_raw_literals(self):
        for source in (ROOT / "Sources/SynologyChatNative").rglob("*.swift"):
            states = r"\w*(?:Recovery|recovery)(?:Error|Notice)"
            self.assertEqual(re.findall(r'\b' + states + r'\s*(?:=|\?\?)\s*"', source.read_text()), [], source.name)

    def test_channel_validation_producer_keys_are_real_catalog_entries(self):
        text = (ROOT / "Sources/SynologyChatNative/API/ChatAPI.swift").read_text()
        body = text.split("enum ChatNamedChannelInput {", 1)[1].split("struct ChatChannelCreatedError", 1)[0]
        keys = [json.loads(v) for v in re.findall(r'return text\(("(?:\\.|[^"\\])*")\)', body)]
        self.assertEqual(len(keys), 3)
        catalog = json.loads(subprocess.check_output([
            "plutil", "-convert", "json", "-o", "-",
            str(ROOT / "Sources/SynologyChatNative/Resources/en.lproj/Localizable.strings"),
        ]))
        for key in keys:
            self.assertIn(key, catalog)
            self.assertEqual(FORMATS.scalar_format_contract(key), {})

    def test_explicit_transfer_keys_exist_in_the_english_catalog(self):
        keys = set()
        for source in (ROOT / "Sources/SynologyChatNative").rglob("*.swift"):
            for literal in re.findall(r'ChatTransferError\(interfaceKey:\s*("(?:\\.|[^"\\])*")', source.read_text()):
                keys.add(json.loads(literal))
        catalog = json.loads(subprocess.check_output([
            "plutil", "-convert", "json", "-o", "-",
            str(ROOT / "Sources/SynologyChatNative/Resources/en.lproj/Localizable.strings"),
        ]))
        self.assertGreater(len(keys), 250, "Audit the real migrated error surface")
        self.assertEqual(keys - catalog.keys(), set(), "Custom StaticString error keys must not rely on source-key fallback")
        for key in keys:
            self.assertIsInstance(catalog[key], str)
            self.assertTrue(catalog[key], key)

    def test_product_literals_do_not_bypass_the_explicit_interface_boundary(self):
        offenders = []
        pattern = re.compile(r'ChatTransferError\(message:\s*"(?:\\.|[^"\\])*"\s*(?=[,)])')
        for source in (ROOT / "Sources/SynologyChatNative").rglob("*.swift"):
            if pattern.search(source.read_text()):
                offenders.append(str(source.relative_to(ROOT)))
        self.assertEqual(offenders, [], "Use interfaceKey for app-owned literals; message preserves verbatim data")

    def test_formatted_error_keys_use_the_explicit_object_argument_path(self):
        for source in (ROOT / "Sources/SynologyChatNative").rglob("*.swift"):
            text = source.read_text()
            for match in re.finditer(r'ChatTransferError\(interfaceKey:\s*("(?:\\.|[^"\\])*")', text):
                key = json.loads(match.group(1))
                contract = FORMATS.scalar_format_contract(key)
                has_argument = re.match(r"\s*,\s*argument:", text[match.end():]) is not None
                self.assertEqual(contract, {1: "object"} if has_argument else {}, (source.name, key))


if __name__ == "__main__":
    unittest.main()
