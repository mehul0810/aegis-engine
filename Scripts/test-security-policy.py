#!/usr/bin/env python3
"""Synthetic transitions and scope checks for the repository policy recognizer."""
import importlib.util
import unittest
from pathlib import Path

MODULE_PATH = Path(__file__).with_name("check-security-policy.py")
SPEC = importlib.util.spec_from_file_location("check_security_policy", MODULE_PATH)
POLICY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(POLICY)

REVISION = "a" * 40
INVENTORY = f"| `actions/checkout` | `{REVISION}` |"
WORKFLOW = f"""name: Verify
on:
  pull_request:
permissions:
  contents: read
jobs:
  verify:
    name: Compile and test
    runs-on: ubuntu-24.04
    timeout-minutes: 15
    steps:
      - name: Check source
        uses: actions/checkout@{REVISION} # v4
        with:
          persist-credentials: false
      - run: python3 Scripts/test.py
      - name: Multiline test
        run: >-
          python3 Scripts/test.py
          --format text
"""


def dependency_row(license_name="MIT", evidence="[LICENSE](https://example.test/LICENSE)"):
    return (
        "| `joltphysics` | `https://example.test/jolt.git` "
        f"| `{REVISION}` | {license_name} | {evidence} |"
    )


class SecurityPolicyTests(unittest.TestCase):
    def validate(self, workflow=WORKFLOW, inventory=INVENTORY):
        return POLICY.validate_workflow(workflow, "verify.yml", inventory)

    def test_actual_checked_in_workflow_uses_supported_layout(self):
        root = MODULE_PATH.parents[1]
        inventory = (root / "Documentation/security/quality-gates.md").read_text(encoding="utf-8")
        workflow = (root / ".github/workflows/verify.yml").read_bytes().decode("utf-8")
        self.assertGreaterEqual(self.validate(workflow, inventory), 1)

    def test_only_pull_requests_trigger_verification(self):
        for events in ("  push:", "  push:\n  pull_request:", "  pull_request:\n  push:",
                       "  pull_request_target:", "  workflow_dispatch:"):
            with self.subTest(events=events), self.assertRaisesRegex(SystemExit, "unsupported workflow event"):
                self.validate(WORKFLOW.replace("  pull_request:", events))

    def test_named_and_direct_checkout_steps_and_comments(self):
        self.assertEqual(self.validate(), 1)
        direct = WORKFLOW.replace("      - name: Check source\n        uses:", "      - uses:")
        self.assertEqual(self.validate(direct), 1)
        self.assertEqual(self.validate("# test comment\n" + WORKFLOW), 1)

    def test_only_the_reviewed_ubuntu_runner_is_allowed_in_every_job(self):
        second = WORKFLOW.split("jobs:\n", 1)[1].replace("  verify:", "  another:")
        self.assertEqual(self.validate(WORKFLOW + second), 2)
        for runner in ("macos-26", "macos-latest", "ubuntu-latest", "self-hosted",
                       "windows-2025", "${{ matrix.os }}", "[ubuntu-24.04, macos-26]"):
            with self.subTest(runner=runner), self.assertRaisesRegex(SystemExit, "runs-on"):
                self.validate(WORKFLOW + second.replace("ubuntu-24.04", runner))

    def test_run_blocks_preserve_indented_body_as_shell_data(self):
        literal = WORKFLOW.replace(
            "        run: >-\n          python3 Scripts/test.py\n          --format text",
            "        run: |\n          # shell comment\n          printf 'name: not a workflow field\\n'\n"
            "            # indented block content",
        )
        self.assertEqual(self.validate(literal), 1)
        next_step = literal + "      - run: swift --version\n"
        self.assertEqual(self.validate(next_step), 1)

    def test_explicit_read_only_job_permissions_supported(self):
        workflow = WORKFLOW.replace("    steps:", "    permissions:\n      actions: read\n    steps:")
        self.assertEqual(self.validate(workflow), 1)

    def test_pin_must_be_exact_and_documented(self):
        with self.assertRaisesRegex(SystemExit, "full-SHA"):
            self.validate(WORKFLOW.replace(REVISION, "v4"))
        with self.assertRaisesRegex(SystemExit, "action inventory"):
            self.validate(inventory="")

    def test_explicit_checkout_credential_setting_required(self):
        for modified in [
            WORKFLOW.replace("persist-credentials: false", "persist-credentials: true"),
            WORKFLOW.replace("        with:\n          persist-credentials: false\n", ""),
            WORKFLOW.replace("persist-credentials: false", "persist-credentials: false\n"
                            "          persist-credentials: false"),
        ]:
            with self.subTest(workflow=modified), self.assertRaises(SystemExit):
                self.validate(modified)

    def test_rejects_layouts_outside_the_supported_contract(self):
        cases = [
            WORKFLOW.replace("on:\n  pull_request:", "on: [pull_request]"),
            WORKFLOW.replace("permissions:", "'permissions':", 1),
            WORKFLOW.replace("  contents: read", "   contents: read"),
            WORKFLOW.replace("    timeout-minutes: 15", "    timeout-minutes: 15\n    timeout-minutes: 15"),
            WORKFLOW.replace("    timeout-minutes: 15", "    strategy: {}"),
            WORKFLOW.replace("  verify:\n", "  verify: &job\n"),
            WORKFLOW.replace("      - run: python3 Scripts/test.py", "      - run: 'python3 Scripts/test.py'"),
            WORKFLOW.replace("\n", "\r\n"),
        ]
        for workflow in cases:
            with self.subTest(workflow=workflow), self.assertRaises(SystemExit):
                self.validate(workflow)

    def test_permissions_must_match_read_only_policy(self):
        for workflow in [
            WORKFLOW.replace("contents: read", "contents: write"),
            WORKFLOW.replace("    steps:", "    permissions:\n      packages: write\n    steps:"),
        ]:
            with self.subTest(workflow=workflow), self.assertRaises(SystemExit):
                self.validate(workflow)

    def test_requires_nonempty_license_and_linked_evidence(self):
        location = "https://example.test/jolt.git"
        for malformed in (dependency_row(license_name="", evidence=""), dependency_row(evidence="")):
            with self.assertRaises(SystemExit):
                POLICY.require_dependency_inventory_entry(
                    malformed, "joltphysics", location, REVISION, Path("inventory.md")
                )
        POLICY.require_dependency_inventory_entry(
            dependency_row(), "joltphysics", location, REVISION, Path("inventory.md")
        )


if __name__ == "__main__":
    unittest.main()
