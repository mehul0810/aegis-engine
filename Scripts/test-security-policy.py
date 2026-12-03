#!/usr/bin/env python3
"""Synthetic regressions for the security policy checker."""
import importlib.util
import unittest
from pathlib import Path

MODULE_PATH = Path(__file__).with_name("check-security-policy.py")
SPEC = importlib.util.spec_from_file_location("check_security_policy", MODULE_PATH)
POLICY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(POLICY)


def action_row(action, revision):
    tick = chr(96)
    return f"| {tick}{action}{tick} | {tick}{revision}{tick} |"


def dependency_row(license_name="MIT", evidence="[LICENSE](https://example.test/LICENSE)"):
    tick = chr(96)
    return (
        f"| {tick}joltphysics{tick} | {tick}https://example.test/jolt.git{tick} "
        f"| {tick}{'a' * 40}{tick} | {license_name} | {evidence} |"
    )


class SecurityPolicyTests(unittest.TestCase):
    revision = "a" * 40

    def test_counts_named_step_and_direct_action_uses(self):
        workflow = (
            "name: verify\n"
            "permissions:\n"
            "  contents: read\n"
            "jobs:\n"
            "  verify:\n"
            "    steps:\n"
            "      - name: Checkout\n"
            f"        uses: actions/checkout@{self.revision}\n"
            "        with:\n"
            "          persist-credentials: false\n"
            f"      - uses: actions/checkout@{self.revision}\n"
            "        with:\n"
            "          persist-credentials: false\n"
        )
        inventory = action_row("actions/checkout", self.revision)
        self.assertEqual(POLICY.check_workflow_actions(workflow, "verify.yml", inventory), 2)

    def test_rejects_unpinned_named_step_action(self):
        workflow = (
            "steps:\n"
            "  - name: Checkout\n"
            "    uses: actions/checkout@v4\n"
        )
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_actions(workflow, "verify.yml", "")

    def test_checkout_requires_nonpersistent_credentials(self):
        workflow = (
            "steps:\n"
            "  - name: Checkout\n"
            f"    uses: actions/checkout@{self.revision}\n"
            "    with:\n"
            "      persist-credentials: true\n"
        )
        inventory = action_row("actions/checkout", self.revision)
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_actions(workflow, "verify.yml", inventory)

    def test_checkout_credentials_must_be_unambiguous(self):
        workflow = (
            "steps:\n"
            "  - name: Checkout\n"
            f"    uses: actions/checkout@{self.revision}\n"
            "    with:\n"
            "      persist-credentials: false\n"
            "      persist-credentials: true\n"
        )
        inventory = action_row("actions/checkout", self.revision)
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_actions(workflow, "verify.yml", inventory)

    def test_checkout_credentials_must_be_inside_with_block(self):
        workflow = (
            "steps:\n"
            "  - name: Checkout\n"
            f"    uses: actions/checkout@{self.revision}\n"
            "    env:\n"
            "      persist-credentials: false\n"
        )
        inventory = action_row("actions/checkout", self.revision)
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_actions(workflow, "verify.yml", inventory)

    def test_rejects_quoted_unpinned_uses_keys(self):
        workflow = (
            "steps:\n"
            "  - name: Checkout\n"
            '    "uses": actions/checkout@v4\n'
        )
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_actions(workflow, "verify.yml", "")

        reusable = (
            "jobs:\n"
            "  verify:\n"
            '    "uses": owner/repo/.github/workflows/verify.yml@main\n'
        )
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_actions(reusable, "verify.yml", "")

    def test_rejects_escaped_uses_and_permissions_keys(self):
        escaped_uses_key = '"us' + chr(92) + 'u0065s"'
        workflow = (
            "steps:\n"
            "  - name: Checkout\n"
            f"    {escaped_uses_key}: actions/checkout@v4\n"
        )
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_actions(workflow, "verify.yml", "")

        escaped_permissions_key = '"permi' + chr(92) + 'u0073sions"'
        workflow = (
            "permissions:\n"
            "  contents: read\n"
            "jobs:\n"
            "  verify:\n"
            "    runs-on: macos-15\n"
            f"    {escaped_permissions_key}:\n"
            "      deployments: write\n"
        )
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_permissions(workflow, "verify.yml")

        flow_mapping = "steps: [{ " + chr(34) + "us" + chr(92) + "u0065s" + chr(34) + ": actions/checkout@v4 }]\n"
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_actions(flow_mapping, "verify.yml", "")

    def test_quoted_hash_cannot_hide_flow_style_action_use(self):
        workflow = (
            "steps: [{ name: "
            + chr(34) + "checkout #1" + chr(34)
            + ", uses: actions/checkout@v4 }]\n"
        )
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_actions(workflow, "verify.yml", "")

    def test_reusable_workflow_use_cannot_bypass_sha_check(self):
        workflow = (
            "jobs:\n"
            "  verify:\n"
            "    uses: owner/repo/.github/workflows/verify.yml@main\n"
        )
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_actions(workflow, "verify.yml", "")

    def test_allows_explicit_read_only_top_level_and_job_permissions(self):
        workflow = (
            "permissions:\n"
            "  contents: read\n"
            "jobs:\n"
            "  verify:\n"
            "    permissions:\n"
            "      actions: read\n"
        )
        POLICY.check_workflow_permissions(workflow, "verify.yml")

    def test_alternate_job_indentation_and_quoted_permissions_are_checked(self):
        workflow = (
            '"permissions":\n'
            '   contents: read\n'
            "jobs:\n"
            "    verify:\n"
            "      runs-on: macos-15\n"
            '      "permissions":\n'
            "         actions: read\n"
        )
        POLICY.check_workflow_permissions(workflow, "verify.yml")

        unsafe = workflow.replace("actions: read", "deployments: write")
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_permissions(unsafe, "verify.yml")

    def test_rejects_write_scope_outside_original_allowlist(self):
        workflow = (
            "permissions:\n"
            "  contents: read\n"
            "jobs:\n"
            "  deploy:\n"
            "    permissions:\n"
            "      deployments: write\n"
        )
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_permissions(workflow, "verify.yml")

    def test_rejects_yaml_merge_keys(self):
        workflow = (
            "permissions:\n"
            "  contents: read\n"
            "jobs:\n"
            "  template:\n"
            "    permissions:\n"
            "      contents: read\n"
            "  build:\n"
            "    <<: *template\n"
        )
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_permissions(workflow, "verify.yml")

    def test_rejects_inline_permission_maps(self):
        workflow = (
            "permissions: { contents: read, deployments: write }\n"
            "jobs:\n"
            "  verify:\n"
            "    steps: []\n"
        )
        with self.assertRaises(SystemExit):
            POLICY.check_workflow_permissions(workflow, "verify.yml")

    def test_requires_nonempty_license_and_linked_evidence(self):
        location = "https://example.test/jolt.git"
        with self.assertRaises(SystemExit):
            POLICY.require_dependency_inventory_entry(
                dependency_row(license_name="", evidence=""),
                "joltphysics", location, self.revision, Path("inventory.md"),
            )
        with self.assertRaises(SystemExit):
            POLICY.require_dependency_inventory_entry(
                dependency_row(evidence=""), "joltphysics", location, self.revision, Path("inventory.md")
            )
        POLICY.require_dependency_inventory_entry(
            dependency_row(), "joltphysics", location, self.revision, Path("inventory.md")
        )


if __name__ == "__main__":
    unittest.main()
