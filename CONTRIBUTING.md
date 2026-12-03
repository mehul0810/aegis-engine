# Contributing

Discuss new subsystems or significant API and dependency changes before implementation. Keep changes focused, include tests, and report the relevant hardware and settings for performance claims. Follow [TESTING.md](TESTING.md) before opening a pull request.

The repository is public, but a project license has not been selected. Public visibility alone does not grant an open-source license. Do not submit third-party code or assets until their provenance and terms are verified and the maintainer confirms contribution terms.

## Architecture decision records

Before choosing an ID, check the records on current `main` and the ADR filenames in open pull requests. Use an unused four-digit ID in `Documentation/adr/NNNN-lowercase-slug.md`. Start the file with `# ADR NNNN: Title`. Existing headings with an em dash before the title are also accepted.

Link to the decision using a relative Markdown path. If two decisions reach `main` with the same ID, keep the ID that appeared first in its first-parent history. Renumber the other record, link back to the original revision, and update incoming links and capability evidence paths together.

Run `python3 Scripts/test-adrs.py` to check the repository and the lint fixtures. Run `python3 Scripts/validate-capabilities.py` to check registry evidence paths.
