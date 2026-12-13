# Contributing to ClipConveyor

For a security concern, follow the [security policy](SECURITY.md).
For other changes, search open and closed issues first. If none covers the
problem, open an issue. Use a separate branch and worktree for each issue.

## Write and run tests

Follow the [project layout](README.md#project-layout). Add a test that
fails without your fix. Update the affected guides in the same change.

Each `Tests/<Area>/*.Tests.ps1` file must run on its own without Pester.
The runner starts each file with `pwsh -NoLogo -NoProfile -File`.
Resolve paths from `$PSScriptRoot` so the test works from any folder.
On failure, throw an error or exit with a nonzero code.

Use temporary folders and synthetic data. Run the
[test suite](README.md#run-the-tests) before you open a pull request.

## Keep private data out of Git

Review the staged text for [private data](SECURITY.md) before each commit.
From the root of the clone, run the first command to scan the Git index
(the files staged for commit). Before a push, run the second command to
scan every commit reachable from `HEAD`.

```powershell
pwsh -NoProfile -File ./Tools/Test-RepositoryData.ps1
pwsh -NoProfile -File ./Tools/Test-RepositoryData.ps1 -History
```

The scan rejects video and audio extensions, binary files, Git LFS pointers
and files over the size limit. [RepositoryData.psd1](Tools/RepositoryData.psd1)
sets the default limit to 1 MiB per file. A later deletion leaves the file
in the earlier commit.

The [pre-commit hook](.githooks/pre-commit) runs the index scan.
If you already use hooks or a custom hook path, keep them and run the scan
by hand. Enable this hook only in a new clone that you trust and that has
no hooks. Review the hook and the script it runs first. Then run this
command from the root of the clone.

```powershell
git config --local core.hooksPath .githooks
```

## Open a pull request

Describe the change and include the test results. Link the issue with
`Closes #NN` and replace `NN` with its number.
GitHub Actions runs `Tests (Windows)`, `Tests (Linux)` and `Quality`.
The quality job runs PSScriptAnalyzer, Gitleaks and Markdown checks.
