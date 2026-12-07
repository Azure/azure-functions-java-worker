Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ApiVersion = '2022-11-28'
$script:UserAgent = 'azure-functions-java-worker-release'

function Get-GitHubAuthorization {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryPath,
        [Parameter(Mandatory)] [string] $Repository
    )

    # Reuse the Authorization header persisted by `checkout` (persistCredentials: true).
    # The value is a short-lived Azure Pipelines GitHub App installation token. Never log it.
    $header = git -C $RepositoryPath config --get-urlmatch http.extraheader "https://github.com/$Repository"
    if ($LASTEXITCODE -ne 0 -or -not $header) {
        throw "Checkout of $Repository has no persisted GitHub Authorization header. Use persistCredentials: true."
    }

    $name, $value = ([string]$header).Split(':', 2)
    if (-not $value -or $name.Trim() -ne 'authorization') {
        throw "Checkout of $Repository has an unexpected http.extraheader."
    }
    return $value.Trim()
}

function Invoke-GitHubApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Authorization,
        [Parameter(Mandatory)] [string] $Method,
        [Parameter(Mandatory)] [string] $Path,
        [object] $Body
    )

    $request = @{
        Method             = $Method
        Uri                = "https://api.github.com/$($Path.TrimStart('/'))"
        Headers            = @{
            Authorization          = $Authorization
            Accept                 = 'application/vnd.github+json'
            'X-GitHub-Api-Version' = $script:ApiVersion
            'User-Agent'           = $script:UserAgent
        }
        SkipHttpErrorCheck = $true
        StatusCodeVariable = 'statusCode'
    }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $request.Body = ConvertTo-Json -InputObject $Body -Depth 10 -Compress
        $request.ContentType = 'application/json'
    }

    $content = Invoke-RestMethod @request
    return [pscustomobject]@{
        StatusCode = [int]$statusCode
        Content    = $content
    }
}

function Test-GitPushAccess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryPath,
        [Parameter(Mandatory)] [string] $ProbeRef
    )

    # A dry run performs the authenticated receive-pack handshake without updating any ref.
    git -C $RepositoryPath push --dry-run --porcelain origin "HEAD:$ProbeRef" 2>&1 | Out-Host
    return $LASTEXITCODE -eq 0
}

function Test-GitHubWriteEndpoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Authorization,
        [Parameter(Mandatory)] [string] $Path
    )

    # An empty body passes the permission check and then fails validation with 422.
    # 403 or 404 means the token cannot write to the endpoint. Nothing is created.
    $result = Invoke-GitHubApi -Authorization $Authorization -Method Post -Path $Path -Body @{}
    return $result.StatusCode
}

function Get-RulesetBypass {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Authorization,
        [Parameter(Mandatory)] [string] $Repository
    )

    $list = Invoke-GitHubApi -Authorization $Authorization -Method Get -Path "repos/$Repository/rulesets"
    if ($list.StatusCode -ne 200) {
        throw "Listing rulesets for $Repository failed with HTTP $($list.StatusCode)."
    }

    foreach ($ruleset in @($list.Content)) {
        $detail = Invoke-GitHubApi -Authorization $Authorization -Method Get -Path "repos/$Repository/rulesets/$($ruleset.id)"
        if ($detail.StatusCode -ne 200) {
            throw "Reading ruleset '$($ruleset.name)' for $Repository failed with HTTP $($detail.StatusCode)."
        }

        [pscustomobject]@{
            Name      = $ruleset.name
            Include   = @($detail.Content.conditions.ref_name.include) -join ', '
            Rules     = @($detail.Content.rules | ForEach-Object type) -join ', '
            CanBypass = $detail.Content.current_user_can_bypass
        }
    }
}

function Test-ReleaseVersion {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Version)

    return $Version -match '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$'
}

function Get-WorkerPomVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryPath,
        [string] $Ref
    )

    if ($PSBoundParameters.ContainsKey('Ref')) {
        $content = git -C $RepositoryPath show "${Ref}:pom.xml"
        if ($LASTEXITCODE -ne 0) {
            throw "Reading pom.xml from '$Ref' in '$RepositoryPath' failed."
        }
        $content = $content -join "`n"
        $path = "${Ref}:pom.xml"
    }
    else {
        $path = Join-Path $RepositoryPath 'pom.xml'
        $content = [System.IO.File]::ReadAllText($path)
    }

    $matches = [regex]::Matches($content, '(?s)<artifactId>azure-functions-java-worker</artifactId>\s*<version>([^<]+)</version>')
    if ($matches.Count -ne 1) {
        throw "Expected one root Java worker version in '$path', found $($matches.Count)."
    }
    return $matches[0].Groups[1].Value
}

function Assert-ReleaseBranchVersionChange {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryPath,
        [Parameter(Mandatory)] [string] $BaseRef,
        [Parameter(Mandatory)] [string] $BranchRef,
        [Parameter(Mandatory)] [string] $Version
    )

    $mergeBase = git -C $RepositoryPath merge-base $BaseRef $BranchRef
    if ($LASTEXITCODE -ne 0 -or -not $mergeBase) {
        throw "Finding the merge base of '$BaseRef' and '$BranchRef' failed."
    }

    $baseVersion = Get-WorkerPomVersion -RepositoryPath $RepositoryPath -Ref $mergeBase
    $branchVersion = Get-WorkerPomVersion -RepositoryPath $RepositoryPath -Ref $BranchRef
    if (-not (Test-ReleaseVersion -Version $baseVersion) -or $branchVersion -ne $Version) {
        throw "Release branch '$BranchRef' has an invalid or unexpected POM version."
    }
    if ([version]::Parse($Version) -le [version]::Parse($baseVersion)) {
        throw "Release version '$Version' must be greater than the base version '$baseVersion'."
    }

    $changedFiles = @(git -C $RepositoryPath diff --name-only "$mergeBase...$BranchRef")
    if ($LASTEXITCODE -ne 0) {
        throw "Listing changes from '$BaseRef' to '$BranchRef' failed."
    }
    if ($changedFiles.Count -ne 1 -or $changedFiles[0] -cne 'pom.xml') {
        throw "Release branch '$BranchRef' must change only pom.xml; found: $($changedFiles -join ', ')."
    }

    $changedLines = @(git -C $RepositoryPath diff --unified=0 "$mergeBase...$BranchRef" -- pom.xml |
        Where-Object { $_ -match '^[+-]' -and $_ -notmatch '^(---|\+\+\+)' })
    if ($LASTEXITCODE -ne 0) {
        throw "Validating the pom.xml change on '$BranchRef' failed."
    }
    $removedVersion = @($changedLines | Where-Object { $_ -match ('^-\s*<version>' + [regex]::Escape($baseVersion) + '</version>\s*$') })
    $addedVersion = @($changedLines | Where-Object { $_ -match ('^\+\s*<version>' + [regex]::Escape($Version) + '</version>\s*$') })
    if ($changedLines.Count -ne 2 -or $removedVersion.Count -ne 1 -or $addedVersion.Count -ne 1) {
        throw "Release branch '$BranchRef' must contain only the root pom.xml version change from '$baseVersion' to '$Version'."
    }

    return [pscustomobject]@{ BaseVersion = $baseVersion; Version = $branchVersion }
}

function Assert-PublishReleaseBranch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryPath,
        [Parameter(Mandatory)] [string] $BaseRef,
        [Parameter(Mandatory)] [string] $BranchRef,
        [Parameter(Mandatory)] [string] $Version,
        [Parameter(Mandatory)] [string] $Commit
    )

    # A tag is created only after the branch passes validation. Once it exists, a
    # merged merge-back makes the release tip the merge base, so retries verify the
    # tag instead of requiring an outstanding version diff.
    $tagLines = @(git -C $RepositoryPath ls-remote --tags origin "refs/tags/$Version" "refs/tags/$Version^{}")
    if ($LASTEXITCODE -ne 0) {
        throw "Checking remote tag '$Version' failed."
    }
    if ($tagLines.Count -eq 0) {
        return Assert-ReleaseBranchVersionChange -RepositoryPath $RepositoryPath -BaseRef $BaseRef -BranchRef $BranchRef -Version $Version
    }

    $peeled = @($tagLines | Where-Object { $_ -match "\srefs/tags/$([regex]::Escape($Version))\^\{\}$" })
    $line = if ($peeled.Count -gt 0) { $peeled[0] } else { $tagLines[0] }
    $tagCommit = ([string]$line -split '\s+')[0]
    if ($tagCommit -ne $Commit) {
        throw "Tag $Version points to $tagCommit, not the official build commit $Commit."
    }
    $branchVersion = Get-WorkerPomVersion -RepositoryPath $RepositoryPath -Ref $BranchRef
    if ($branchVersion -ne $Version) {
        throw "Release branch '$BranchRef' has POM version '$branchVersion', expected '$Version'."
    }
    return [pscustomobject]@{ BaseVersion = $null; Version = $branchVersion; Tagged = $true }
}

function Assert-NoOtherActiveReleaseRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Runs,
        [Parameter(Mandatory)] [string] $CurrentBuildId
    )

    $others = @($Runs | Where-Object { $null -ne $_ -and [string]$_.id -ne $CurrentBuildId -and $_.status -ne 'completed' })
    if ($others.Count -gt 0) {
        $names = ($others | ForEach-Object { "$($_.buildNumber) ($($_.id))" }) -join ', '
        throw "Another release run is active: $names. Wait for it to finish, then rerun."
    }
}

function Get-HostJavaWorkerVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryPath,
        [string] $Ref
    )

    if ($PSBoundParameters.ContainsKey('Ref')) {
        $content = git -C $RepositoryPath show "${Ref}:eng/build/Workers.Java.props"
        if ($LASTEXITCODE -ne 0) {
            throw "Reading Workers.Java.props from '$Ref' in '$RepositoryPath' failed."
        }
        $content = $content -join "`n"
        $path = "${Ref}:eng/build/Workers.Java.props"
    }
    else {
        $path = Join-Path $RepositoryPath 'eng/build/Workers.Java.props'
        $content = [System.IO.File]::ReadAllText($path)
    }

    $matches = [regex]::Matches($content, '<PackageReference\s+Include="Microsoft\.Azure\.Functions\.JavaWorker"\s+VersionOverride="([^"]+)"\s*/>')
    if ($matches.Count -ne 1) {
        throw "Expected one Java worker VersionOverride in '$path', found $($matches.Count)."
    }
    return $matches[0].Groups[1].Value
}

function Assert-HostJavaWorkerBranchChanges {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryPath,
        [Parameter(Mandatory)] [string] $BaseRef,
        [Parameter(Mandatory)] [string] $BranchRef,
        [Parameter(Mandatory)] [string] $Version
    )

    $mergeBase = git -C $RepositoryPath merge-base $BaseRef $BranchRef
    if ($LASTEXITCODE -ne 0 -or -not $mergeBase) {
        throw "Finding the merge base of '$BaseRef' and '$BranchRef' failed."
    }

    $baseVersion = Get-HostJavaWorkerVersion -RepositoryPath $RepositoryPath -Ref $mergeBase
    $branchVersion = Get-HostJavaWorkerVersion -RepositoryPath $RepositoryPath -Ref $BranchRef
    if (-not (Test-ReleaseVersion -Version $baseVersion) -or $branchVersion -ne $Version) {
        throw "Host branch '$BranchRef' has an invalid or unexpected Java Worker VersionOverride."
    }
    if ([version]::Parse($Version) -lt [version]::Parse($baseVersion)) {
        throw "Release version '$Version' is older than Host base version '$baseVersion'."
    }

    $baseNotes = git -C $RepositoryPath show "${mergeBase}:release_notes.md"
    if ($LASTEXITCODE -ne 0) {
        throw "Reading release_notes.md from '$mergeBase' in '$RepositoryPath' failed."
    }
    $baseNotes = $baseNotes -join "`n"
    $entry = "- Update Java Worker Version to [$Version](https://github.com/Azure/azure-functions-java-worker/releases/tag/$Version)"
    $hasBaseEntry = [regex]::Matches(($baseNotes -replace "`r`n", "`n"), '(?m)^- Update Java Worker Version to \[' + [regex]::Escape($Version) + '\]\([^\r\n]+\)$').Count -gt 0

    $expectedFiles = @()
    if ($baseVersion -ne $Version) { $expectedFiles += 'eng/build/Workers.Java.props' }
    if (-not $hasBaseEntry) { $expectedFiles += 'release_notes.md' }
    $changedFiles = @(git -C $RepositoryPath diff --name-only "$mergeBase...$BranchRef")
    if ($LASTEXITCODE -ne 0) {
        throw "Listing changes from '$BaseRef' to '$BranchRef' failed."
    }
    if (Compare-Object -ReferenceObject $expectedFiles -DifferenceObject $changedFiles -CaseSensitive) {
        throw "Host branch '$BranchRef' changes unexpected files: $($changedFiles -join ', ')."
    }

    if ($baseVersion -ne $Version) {
        $propsLines = @(git -C $RepositoryPath diff --unified=0 "$mergeBase...$BranchRef" -- eng/build/Workers.Java.props |
            Where-Object { $_ -match '^[+-]' -and $_ -notmatch '^(---|\+\+\+)' })
        if ($LASTEXITCODE -ne 0) {
            throw "Validating Workers.Java.props on '$BranchRef' failed."
        }
        $removedVersion = @($propsLines | Where-Object { $_ -match ('^-\s*<PackageReference\s+Include="Microsoft\.Azure\.Functions\.JavaWorker"\s+VersionOverride="' + [regex]::Escape($baseVersion) + '"\s*/>\s*$') })
        $addedVersion = @($propsLines | Where-Object { $_ -match ('^\+\s*<PackageReference\s+Include="Microsoft\.Azure\.Functions\.JavaWorker"\s+VersionOverride="' + [regex]::Escape($Version) + '"\s*/>\s*$') })
        if ($propsLines.Count -ne 2 -or $removedVersion.Count -ne 1 -or $addedVersion.Count -ne 1) {
            throw "Host branch '$BranchRef' must contain only the Java Worker VersionOverride change from '$baseVersion' to '$Version'."
        }
    }

    if (-not $hasBaseEntry) {
        $notesDiff = @(git -C $RepositoryPath diff --unified=0 "$mergeBase...$BranchRef" -- release_notes.md)
        if ($LASTEXITCODE -ne 0) {
            throw "Validating release_notes.md on '$BranchRef' failed."
        }
        $hunks = @(for ($i = 0; $i -lt $notesDiff.Count; $i++) {
            if ($notesDiff[$i] -match '^@@ ') { $i }
        })
        if ($hunks.Count -ne 1) {
            throw "Host branch '$BranchRef' must contain only the expected Java Worker release note."
        }
        $noteLines = @($notesDiff | Select-Object -Skip ($hunks[0] + 1))
        $onlyEntry = $noteLines.Count -eq 1 -and $noteLines[0] -ceq "+$entry"
        $addedFinalNewline = $noteLines.Count -eq 4 -and
            $noteLines[0].StartsWith('-') -and
            $noteLines[1] -ceq '\ No newline at end of file' -and
            $noteLines[2] -ceq ('+' + $noteLines[0].Substring(1)) -and
            $noteLines[3] -ceq "+$entry"
        if (-not $onlyEntry -and -not $addedFinalNewline) {
            throw "Host branch '$BranchRef' must contain only the expected Java Worker release note."
        }
    }

    return [pscustomobject]@{ BaseVersion = $baseVersion; Version = $branchVersion }
}

function Set-WorkerPomVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryPath,
        [Parameter(Mandatory)] [string] $Version
    )

    if (-not (Test-ReleaseVersion -Version $Version)) {
        throw "Release version '$Version' must be a strict X.Y.Z version."
    }
    $path = Join-Path $RepositoryPath 'pom.xml'
    $content = [System.IO.File]::ReadAllText($path)
    $pattern = '(?s)(<artifactId>azure-functions-java-worker</artifactId>\s*<version>)([^<]+)(</version>)'
    $matches = [regex]::Matches($content, $pattern)
    if ($matches.Count -ne 1) {
        throw "Expected one root Java worker version in '$path', found $($matches.Count)."
    }

    $match = $matches[0]
    if ($match.Groups[2].Value -eq $Version) {
        return
    }

    $replacement = $match.Groups[1].Value + $Version + $match.Groups[3].Value
    $updated = $content.Substring(0, $match.Index) + $replacement + $content.Substring($match.Index + $match.Length)
    [System.IO.File]::WriteAllText($path, $updated, [System.Text.UTF8Encoding]::new($false))
}

function Update-HostJavaWorkerVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryPath,
        [Parameter(Mandatory)] [string] $Version
    )

    if (-not (Test-ReleaseVersion -Version $Version)) {
        throw "Release version '$Version' must be a strict X.Y.Z version."
    }
    $propsPath = Join-Path $RepositoryPath 'eng/build/Workers.Java.props'
    $props = [System.IO.File]::ReadAllText($propsPath)
    $pattern = '(<PackageReference\s+Include="Microsoft\.Azure\.Functions\.JavaWorker"\s+VersionOverride=")[^"]+("\s*/>)'
    $matches = [regex]::Matches($props, $pattern)
    if ($matches.Count -ne 1) {
        throw "Expected one Java worker VersionOverride in '$propsPath', found $($matches.Count)."
    }

    $match = $matches[0]
    $replacement = $match.Groups[1].Value + $Version + $match.Groups[2].Value
    $updated = $props.Substring(0, $match.Index) + $replacement + $props.Substring($match.Index + $match.Length)

    $notesPath = Join-Path $RepositoryPath 'release_notes.md'
    $notes = [System.IO.File]::ReadAllText($notesPath)
    $entry = "- Update Java Worker Version to [$Version](https://github.com/Azure/azure-functions-java-worker/releases/tag/$Version)"
    $normalizedNotes = $notes -replace "`r`n", "`n"
    $existing = [regex]::Matches($normalizedNotes, '(?m)^- Update Java Worker Version to \[' + [regex]::Escape($Version) + '\]\([^\r\n]+\)$')
    if ($existing.Count -gt 1) {
        throw "Found duplicate Java worker release notes for version $Version in '$notesPath'."
    }
    if ($existing.Count -eq 1) {
        if ($existing[0].Value -cne $entry) {
            throw "The Java worker release note for $Version in '$notesPath' has an unexpected URL."
        }
    }
    else {
        $newline = if ($notes.Contains("`r`n")) { "`r`n" } else { "`n" }
        if ($notes.Length -gt 0 -and -not $notes.EndsWith("`n", [System.StringComparison]::Ordinal)) {
            $notes += $newline
        }
        $notes += $entry + $newline
    }

    if ($updated -cne $props) {
        [System.IO.File]::WriteAllText($propsPath, $updated, [System.Text.UTF8Encoding]::new($false))
    }
    if ($existing.Count -eq 0) {
        [System.IO.File]::WriteAllText($notesPath, $notes, [System.Text.UTF8Encoding]::new($false))
    }
}

function Get-NuGetPackageMetadata {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $PackagePath)

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($PackagePath)
    try {
        $nuspecs = @($archive.Entries | Where-Object { $_.FullName -like '*.nuspec' })
        if ($nuspecs.Count -ne 1) {
            throw "Expected one .nuspec in '$PackagePath', found $($nuspecs.Count)."
        }

        $stream = $nuspecs[0].Open()
        try {
            $reader = [System.IO.StreamReader]::new($stream)
            try {
                [xml] $nuspec = $reader.ReadToEnd()
            }
            finally {
                $reader.Dispose()
            }
        }
        finally {
            $stream.Dispose()
        }

        $namespaces = [System.Xml.XmlNamespaceManager]::new($nuspec.NameTable)
        $namespaces.AddNamespace('n', $nuspec.DocumentElement.NamespaceURI)
        $id = $nuspec.SelectSingleNode('/n:package/n:metadata/n:id', $namespaces)
        $version = $nuspec.SelectSingleNode('/n:package/n:metadata/n:version', $namespaces)
        if (-not $id -or -not $version) {
            throw "The .nuspec in '$PackagePath' is missing package id or version metadata."
        }

        return [pscustomobject]@{ Id = $id.InnerText; Version = $version.InnerText }
    }
    finally {
        $archive.Dispose()
    }
}

function Get-HostJavaWorkerPullRequestBody {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Version)

    if (-not (Test-ReleaseVersion -Version $Version)) {
        throw "Release version '$Version' must be a strict X.Y.Z version."
    }
    return @"
<!-- Please provide all the information below.  -->

### Issue describing the changes in this PR

N/A. No tracking issue. This updates the shared Java Worker package to version $Version.

Java Worker Release note [$Version](https://github.com/Azure/azure-functions-java-worker/releases/tag/$Version)

### Pull request checklist

* [x] My changes **do not** require documentation changes
    * [ ] Otherwise: Documentation issue linked to PR
* [ ] My changes **should not** be added to the release notes for the next release
    * [x] Otherwise: I've added my notes to ``release_notes.md``
* [x] My changes **do not** need to be backported to a previous version
    * [ ] Otherwise: Backport tracked by issue/PR #issue_or_pr
* [x] My changes **do not** require diagnostic events changes
    * Otherwise: I have added/updated all related diagnostic events and their documentation (Documentation issue linked to PR)
* [x] I have added all required tests (Unit tests, E2E tests)

<!-- Optional: delete if not applicable  -->
### Additional information

The Host uses this shared Java Worker package across its supported Java runtimes and SKUs. The worker targets Java 8 bytecode.
"@.TrimEnd()
}

function Get-WorkerMergeBackPullRequestBody {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Version)

    if (-not (Test-ReleaseVersion -Version $Version)) {
        throw "Release version '$Version' must be a strict X.Y.Z version."
    }
    return @"
<!-- Please provide all the information below.  -->

### Issue describing the changes in this PR

N/A. This carries the release version change for $Version from ``release/$Version`` back to ``dev``.

### Pull request checklist

* [x] My changes **do not** require documentation changes
  * [ ] Otherwise: Documentation issue linked to PR
* [x] My changes **should not** be added to the release notes for the next release
  * [ ] Otherwise: I've added my notes to ``release_notes.md``
* [x] My changes **do not** need to be backported to a previous version
  * [ ] Otherwise: Backport tracked by issue/PR #issue_or_pr
* [x] I have added all required tests (Unit tests, E2E tests)

<!-- Optional: delete if not applicable  -->
### Additional information

This keeps the worker's Maven version in sync on ``dev`` after release $Version.
"@.TrimEnd()
}

function New-GitHubTag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Authorization,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $Version,
        [Parameter(Mandatory)] [string] $Commit
    )

    if (-not (Test-ReleaseVersion -Version $Version)) {
        throw "Release version '$Version' must be a strict X.Y.Z version."
    }
    if ($Commit -notmatch '^[0-9a-fA-F]{40}$') {
        throw "Commit '$Commit' is not a full Git SHA."
    }

    $path = "repos/$Repository/git/ref/tags/$Version"
    $existing = Invoke-GitHubApi -Authorization $Authorization -Method Get -Path $path
    if ($existing.StatusCode -eq 200) {
        $object = $existing.Content.object
        $depth = 0
        while ($object.type -eq 'tag' -and $depth -lt 5) {
            $tag = Invoke-GitHubApi -Authorization $Authorization -Method Get -Path "repos/$Repository/git/tags/$($object.sha)"
            if ($tag.StatusCode -ne 200) {
                throw "Resolving existing tag $Version in $Repository failed with HTTP $($tag.StatusCode)."
            }
            $object = $tag.Content.object
            $depth++
        }
        if ($object.type -ne 'commit') {
            throw "Existing tag $Version in $Repository does not resolve to a commit."
        }
        if ($object.sha -ne $Commit) {
            throw "Tag $Version in $Repository points to $($object.sha), not the official build commit $Commit."
        }
        return [pscustomobject]@{ Created = $false; Commit = $object.sha }
    }
    if ($existing.StatusCode -ne 404) {
        throw "Reading tag $Version in $Repository failed with HTTP $($existing.StatusCode)."
    }

    $created = Invoke-GitHubApi -Authorization $Authorization -Method Post -Path "repos/$Repository/git/refs" -Body @{
        ref = "refs/tags/$Version"
        sha = $Commit
    }
    if ($created.StatusCode -eq 201) {
        return [pscustomobject]@{ Created = $true; Commit = $Commit }
    }
    if ($created.StatusCode -eq 422) {
        $existing = Invoke-GitHubApi -Authorization $Authorization -Method Get -Path $path
        if ($existing.StatusCode -eq 200 -and $existing.Content.object.type -eq 'commit' -and $existing.Content.object.sha -eq $Commit) {
            return [pscustomobject]@{ Created = $false; Commit = $Commit }
        }
    }

    throw "Creating tag $Version in $Repository failed with HTTP $($created.StatusCode): $($created.Content.message)"
}

function New-GitHubPullRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Authorization,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $Title,
        [Parameter(Mandatory)] [string] $Head,
        [Parameter(Mandatory)] [string] $Base,
        [Parameter(Mandatory)] [string] $Body
    )

    $headQuery = [uri]::EscapeDataString("Azure:$Head")
    $baseQuery = [uri]::EscapeDataString($Base)
    $path = "repos/$Repository/pulls?state=all&base=$baseQuery&head=$headQuery&per_page=100"
    $existing = Invoke-GitHubApi -Authorization $Authorization -Method Get -Path $path
    if ($existing.StatusCode -ne 200) {
        throw "Listing open pull requests for $Repository ($Head -> $Base) failed with HTTP $($existing.StatusCode)."
    }

    $pullRequests = @($existing.Content)
    $openPullRequests = @($pullRequests | Where-Object { $_.state -eq 'open' })
    if ($openPullRequests.Count -gt 1) {
        throw "Found multiple open pull requests for $Repository ($Head -> $Base)."
    }
    if ($openPullRequests.Count -eq 1) {
        $actualBody = ([string]$openPullRequests[0].body -replace "`r`n", "`n").TrimEnd()
        $expectedBody = ($Body -replace "`r`n", "`n").TrimEnd()
        return [pscustomobject]@{
            Number       = $openPullRequests[0].number
            Url          = $openPullRequests[0].html_url
            HeadSha      = $openPullRequests[0].head.sha
            State        = 'open'
            Created      = $false
            TitleMatches = $openPullRequests[0].title -ceq $Title
            BodyMatches  = $actualBody -ceq $expectedBody
        }
    }
    $mergedPullRequests = @($pullRequests | Where-Object { $_.merged_at })
    if ($mergedPullRequests.Count -eq 1) {
        return [pscustomobject]@{
            Number  = $mergedPullRequests[0].number
            Url     = $mergedPullRequests[0].html_url
            HeadSha = $mergedPullRequests[0].head.sha
            State   = 'merged'
            Created = $false
            TitleMatches = $null
            BodyMatches  = $null
        }
    }
    if ($pullRequests.Count -gt 0) {
        throw "A closed, unmerged pull request already exists for $Repository ($Head -> $Base). Reopen or close it before retrying."
    }

    $created = Invoke-GitHubApi -Authorization $Authorization -Method Post -Path "repos/$Repository/pulls" -Body @{
        title = $Title
        head  = $Head
        base  = $Base
        body  = $Body
    }
    if ($created.StatusCode -eq 201) {
        return [pscustomobject]@{
            Number  = $created.Content.number
            Url     = $created.Content.html_url
            HeadSha = $created.Content.head.sha
            State   = 'open'
            Created = $true
            TitleMatches = $true
            BodyMatches  = $true
        }
    }
    if ($created.StatusCode -eq 422) {
        $existing = Invoke-GitHubApi -Authorization $Authorization -Method Get -Path $path
        if ($existing.StatusCode -eq 200) {
            $pullRequests = @($existing.Content)
            $openPullRequests = @($pullRequests | Where-Object { $_.state -eq 'open' })
            if ($openPullRequests.Count -eq 1) {
                $actualBody = ([string]$openPullRequests[0].body -replace "`r`n", "`n").TrimEnd()
                $expectedBody = ($Body -replace "`r`n", "`n").TrimEnd()
                return [pscustomobject]@{
                    Number       = $openPullRequests[0].number
                    Url          = $openPullRequests[0].html_url
                    HeadSha      = $openPullRequests[0].head.sha
                    State        = 'open'
                    Created      = $false
                    TitleMatches = $openPullRequests[0].title -ceq $Title
                    BodyMatches  = $actualBody -ceq $expectedBody
                }
            }
            $mergedPullRequests = @($pullRequests | Where-Object { $_.merged_at })
            if ($mergedPullRequests.Count -eq 1) {
                return [pscustomobject]@{
                    Number  = $mergedPullRequests[0].number
                    Url     = $mergedPullRequests[0].html_url
                    HeadSha = $mergedPullRequests[0].head.sha
                    State   = 'merged'
                    Created = $false
                    TitleMatches = $null
                    BodyMatches  = $null
                }
            }
        }
    }

    throw "Creating pull request for $Repository ($Head -> $Base) failed with HTTP $($created.StatusCode): $($created.Content.message)"
}

function Close-GitHubPullRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Authorization,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [int] $Number
    )

    $result = Invoke-GitHubApi -Authorization $Authorization -Method Patch -Path "repos/$Repository/pulls/$Number" -Body @{ state = 'closed' }
    if ($result.StatusCode -ne 200 -or $result.Content.state -ne 'closed') {
        throw "Closing pull request $Repository#$Number failed with HTTP $($result.StatusCode)."
    }
}

function Get-GitHubReleaseByTag {
    param(
        [Parameter(Mandatory)] [string] $Authorization,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $Version
    )

    $match = $null
    $page = 1
    do {
        $response = Invoke-GitHubApi -Authorization $Authorization -Method Get -Path "repos/$Repository/releases?per_page=100&page=$page"
        if ($response.StatusCode -ne 200) {
            throw "Listing releases in $Repository failed with HTTP $($response.StatusCode)."
        }
        $releases = @($response.Content | Where-Object { $null -ne $_ })
        foreach ($release in $releases) {
            if ($release.tag_name -ceq $Version) {
                if ($null -ne $match) {
                    throw "Multiple releases for tag $Version exist in $Repository."
                }
                $match = $release
            }
        }
        $page++
    } while ($releases.Count -eq 100)

    return $match
}

function Assert-GitHubPreviousRelease {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Authorization,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $Version,
        [Parameter(Mandatory)] [string] $PreviousTag
    )

    if (-not (Test-ReleaseVersion -Version $Version)) {
        throw "Release version '$Version' must be a strict X.Y.Z version."
    }
    if (-not (Test-ReleaseVersion -Version $PreviousTag) -or
        [version]::Parse($PreviousTag) -ge [version]::Parse($Version)) {
        throw "The previous tag '$PreviousTag' must be a strict X.Y.Z version lower than $Version."
    }
    $previous = Invoke-GitHubApi -Authorization $Authorization -Method Get -Path "repos/$Repository/releases/tags/$PreviousTag"
    if ($previous.StatusCode -ne 200) {
        throw "Reading previous release '$PreviousTag' in $Repository failed with HTTP $($previous.StatusCode)."
    }
    if ($previous.Content.tag_name -cne $PreviousTag -or $previous.Content.draft -or $previous.Content.prerelease) {
        throw "The previous release '$PreviousTag' in $Repository must be a published stable release."
    }
}

function Get-GitHubReleaseNotes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Authorization,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $Version,
        [Parameter(Mandatory)] [string] $Commit,
        [Parameter(Mandatory)] [string] $PreviousTag
    )

    $notes = Invoke-GitHubApi -Authorization $Authorization -Method Post -Path "repos/$Repository/releases/generate-notes" -Body @{
        tag_name          = $Version
        target_commitish  = $Commit
        previous_tag_name = $PreviousTag
    }
    if ($notes.StatusCode -ne 200) {
        throw "Generating release notes for $Version in $Repository failed with HTTP $($notes.StatusCode)."
    }
    $body = [string]$notes.Content.body
    $comparisonUrl = "https://github.com/$Repository/compare/$PreviousTag...$Version"
    if (-not $body.Contains($comparisonUrl)) {
        throw "Generated notes for $Version do not contain the expected comparison '$comparisonUrl'."
    }
    return $body
}

function New-GitHubDraftRelease {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Authorization,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $Version,
        [Parameter(Mandatory)] [string] $Commit,
        [Parameter(Mandatory)] [string] $PreviousTag,
        [string] $ReleaseHighlights = ''
    )

    Assert-GitHubPreviousRelease -Authorization $Authorization -Repository $Repository -Version $Version -PreviousTag $PreviousTag
    $comparisonUrl = "https://github.com/$Repository/compare/$PreviousTag...$Version"
    $existing = Get-GitHubReleaseByTag -Authorization $Authorization -Repository $Repository -Version $Version
    $wasCreated = $false
    if ($null -eq $existing) {
        $body = Get-GitHubReleaseNotes -Authorization $Authorization -Repository $Repository -Version $Version -Commit $Commit -PreviousTag $PreviousTag
        if (-not [string]::IsNullOrWhiteSpace($ReleaseHighlights)) {
            $body = "## Highlights`n$($ReleaseHighlights.Trim())`n`n$body"
        }
        $created = Invoke-GitHubApi -Authorization $Authorization -Method Post -Path "repos/$Repository/releases" -Body @{
            tag_name         = $Version
            target_commitish = $Commit
            name             = $Version
            draft            = $true
            body             = $body
        }
        if ($created.StatusCode -eq 201) {
            $existing = $created.Content
            $wasCreated = $true
        }
        elseif ($created.StatusCode -eq 422) {
            $existing = Get-GitHubReleaseByTag -Authorization $Authorization -Repository $Repository -Version $Version
        }
        if ($null -eq $existing) {
            throw "Creating draft release $Version in $Repository failed with HTTP $($created.StatusCode): $($created.Content.message)"
        }
    }
    if (-not $existing.draft) {
        throw "Release $Version in $Repository already exists as a published release, not a draft."
    }
    if (-not ([string]$existing.body).Contains($comparisonUrl)) {
        throw "Draft release $Version does not contain the expected comparison '$comparisonUrl'. Review its notes before retrying."
    }
    if (-not $wasCreated -and -not [string]::IsNullOrWhiteSpace($ReleaseHighlights)) {
        Write-Warning "Reusing draft release $Version without changing its notes. The releaseHighlights from this run were not applied."
    }
    return [pscustomobject]@{
        Id      = $existing.id
        Url     = $existing.html_url
        Draft   = $existing.draft
        Created = $wasCreated
    }
}

Export-ModuleMember -Function Get-GitHubAuthorization, Invoke-GitHubApi, Test-GitPushAccess, Test-GitHubWriteEndpoint, Get-RulesetBypass, Test-ReleaseVersion, Get-WorkerPomVersion, Assert-ReleaseBranchVersionChange, Assert-PublishReleaseBranch, Assert-NoOtherActiveReleaseRun, Get-HostJavaWorkerVersion, Assert-HostJavaWorkerBranchChanges, Set-WorkerPomVersion, Update-HostJavaWorkerVersion, Get-NuGetPackageMetadata, Get-HostJavaWorkerPullRequestBody, Get-WorkerMergeBackPullRequestBody, New-GitHubTag, New-GitHubPullRequest, Close-GitHubPullRequest, Assert-GitHubPreviousRelease, Get-GitHubReleaseNotes, New-GitHubDraftRelease
