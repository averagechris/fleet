"""Contract tests for the shared release orchestrator.

These deliberately inspect the generated shell template boundary. Consumer
flakes evaluate this file into a writeShellApplication, so ordering in this
template is the stable fleet-wide behavior (and can be checked without network
access, credentials, or a real home directory).
"""

from pathlib import Path
import unittest


SOURCE = (Path(__file__).parents[1] / "nix" / "fleet-apps.nix").read_text()


def _position(fragment: str) -> int:
    position = SOURCE.find(fragment)
    assert position >= 0, f"missing release contract fragment: {fragment}"
    return position


class ReleaseSafetyContract(unittest.TestCase):
    def test_help_and_check_are_a_small_safe_interface(self) -> None:
        self.assertIn("release --version X.Y.Z [--check]", SOURCE)
        self.assertIn("--check) check_only=1", SOURCE)
        for footgun in ("--skip-validate", "--skip-tag", "--skip-artifact"):
            self.assertNotIn(footgun, SOURCE)

    def test_every_rejection_precedes_preparation(self) -> None:
        prepare = _position('nix run .#prepare-release --')
        for rejection in ("release requires a jj Git-backed repository", "working-copy commit @ is not empty", "stale/diverged checkout", "existing tag %s is not an exact resumable release"):
            self.assertLess(_position(rejection), prepare)

    def test_rust_presets_append_additional_release_validation_apps(self) -> None:
        self.assertIn("releaseValidationApps ? []", SOURCE)
        self.assertIn('ciApps = ["ci-fmt" "ci-clippy" "ci-test"] ++ releaseValidationApps;', SOURCE)


if __name__ == "__main__":
    unittest.main()
