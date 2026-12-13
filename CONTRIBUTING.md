# Contributing to ClipConveyor

For a security concern, follow the [security policy](SECURITY.md).
For other changes, search open and closed issues first. If none covers the
problem, open an issue. Use a separate branch and worktree for each issue.

## Write and run tests

Follow the [project layout](README.md#project-layout). Add a test that
fails without your fix. Update the affected guides in the same change.

Each `Tests/<Area>/*.Tests.ps1` file must run on its own without Pester.
The runner starts each file with `pwsh -NoLogo -NoProfile -NonInteractive -File`.
It skips the `.samples` download cache.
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

The [data policy](Tools/RepositoryData.psd1) lists the media extensions
and sets the limit to 1 MiB per file. The scan rejects known local data
paths, submodules, Git LFS pointers, invalid UTF-8 and zero bytes.
Some formats can look like text. Inspect the files before you commit.
For a staged object, look up its ID with `git ls-files --stage`.
For an object in history, replace `ID` in the next command with its ID.
Keep the output private because it contains file names.

```powershell
git log -m --format=%h --name-only --find-object=ID HEAD
```

The [pre-commit hook](.githooks/pre-commit) runs the index scan.
Git can import commits without the hook. A later deletion leaves the file
in the earlier commit. Always scan the history before a push.
If you already use hooks or a custom hook path, keep them and run the scan
by hand. Enable this hook only in a new clone that you trust and that has
no hooks. Review the hook and the script it runs first. Then run this
command from the root of the clone.

```powershell
git config --local core.hooksPath .githooks
```

## Scan for secrets

Before a push, run both CI scans from the root of a full clone.
Use [Gitleaks 8.30.1](https://github.com/gitleaks/gitleaks/releases/tag/v8.30.1).
The [project rules](.gitleaks.toml) add bot tokens to the default scan.
The first scan reads file changes. The second reads commit messages.

```powershell
$options = @(
  '--config', '.gitleaks.toml', '--redact', '--no-banner', '--ignore-gitleaks-allow'
  '--gitleaks-ignore-path', (git rev-parse --absolute-git-dir)
)
gitleaks git @options --log-opts="--full-history -m --root HEAD" &&
  git log --format=%B HEAD | gitleaks stdin @options
```

If either scan fails, stop the push. Review the [security policy](SECURITY.md).

## Open a pull request

Describe the change and include the test results. Link the issue with
`Closes #NN` and replace `NN` with its number.
GitHub Actions runs `Tests (Windows)`, `Tests (Linux)` and `Quality`.
The quality job runs PSScriptAnalyzer, Gitleaks and Markdown checks.

The [analysis script](Tools/Test-PowerShell.ps1) uses the `RUNNER_TEMP` folder
that GitHub Actions provides for the job. It downloads PSScriptAnalyzer
from its GitHub release and compares the SHA-256 hash before extraction.
To update the analyzer, compare the release package with the same version
from [PowerShell Gallery](https://www.powershellgallery.com/packages/PSScriptAnalyzer).
If the hashes match, update the version and hash in both the script and
the [analyzer tests](Tests/Repository/Analyzer.Tests.ps1).
