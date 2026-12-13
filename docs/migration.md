# Migration from the website repository

Fleet management moved here from `averagechris/averagechris.srht.site` at
source commit `19416e3fc0c0415e39104476565ec0c375bce69b`. This is a clean
extraction rather than filtered history.

The GitHub repository was renamed in place from `averagechris/projects`, so its
migrated issues and their SourceHut provenance remain intact. New tracker links
and label automation target <https://github.com/averagechris/fleet/issues>.

All release presets now use GitHub. Before updating the Fleet lock, remove
`fleet.packages.${system}.srht` from shells and any direct `fleet#srht` calls.
Old preset arguments such as `srhtPackage`, `srhtRepo`, and `releaseBackend`
are ignored. Remove obsolete manifests and `--submit-linux-build`. Configure a
GitHub tag workflow calling Fleet's reusable release workflow and follow the
[manual publication steps](../README.md#manual-github-release-publication).
The workflow expects the repository name to match the artifact prefix.
`srht_repo` and `sourcehut_through` still identify historical downloads.

Runner-built historical v0.8.2 bytes cannot reproduce the SourceHut artifact
because a build path leaked into it. A separate backfill copies the exact
existing assets; future releases use gander's build-path remapping fix.
