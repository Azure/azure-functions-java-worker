$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\JavaWorkerRelease.psm1') -Force

$pipelinePath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') '..') 'release.yml'
$pipeline = [System.IO.File]::ReadAllText((Resolve-Path $pipelinePath))
& (Get-Module JavaWorkerRelease) {
    param([string] $Pipeline)

    $script:responses = [System.Collections.Generic.Queue[object]]::new()
    $script:requests = [System.Collections.Generic.List[string]]::new()
    $script:requestBodies = [System.Collections.Generic.List[object]]::new()

    function Invoke-GitHubApi {
        param($Authorization, $Method, $Path, $Body)
        $script:requests.Add("$Method $Path")
        $script:requestBodies.Add($Body)
        if ($script:responses.Count -eq 0) {
            throw "Unexpected GitHub request: $Method $Path"
        }
        return $script:responses.Dequeue()
    }

    function Set-Responses {
        param([object[]] $Responses)
        $script:responses.Clear()
        $script:requests.Clear()
        $script:requestBodies.Clear()
        foreach ($response in $Responses) {
            $script:responses.Enqueue($response)
        }
    }

    function Assert-Throws {
        param([scriptblock] $Action, [string] $ExpectedMessage)
        $caught = $false
        try {
            & $Action
        }
        catch {
            if ($_.Exception.Message -notlike "*$ExpectedMessage*") {
                throw
            }
            $caught = $true
        }
        if (-not $caught) {
            throw "Expected an error containing '$ExpectedMessage'."
        }
    }

    $releaseArgs = @{
        Authorization = 'Bearer test'
        Repository = 'Azure/example'
        Version = '1.2.3'
        Commit = '0123456789012345678901234567890123456789'
        PreviousTag = '1.2.2'
    }
    $previous = [pscustomobject]@{
        StatusCode = 200
        Content = [pscustomobject]@{ tag_name = '1.2.2'; draft = $false; prerelease = $false }
    }
    $notes = "## What's Changed`n* A runtime fix (#123)`n`n**Full Changelog**: https://github.com/Azure/example/compare/1.2.2...1.2.3"
    $generated = [pscustomobject]@{ StatusCode = 200; Content = [pscustomobject]@{ body = $notes } }
    $draft = [pscustomobject]@{
        tag_name = '1.2.3'; draft = $true; id = 1; html_url = 'https://example.test/draft'; body = $notes
    }
    $published = [pscustomobject]@{ tag_name = '1.2.3'; draft = $false; id = 2; html_url = 'https://example.test/release' }
    $firstPage = @(1..100 | ForEach-Object {
        [pscustomobject]@{ tag_name = "other-$_"; draft = $false }
    })

    Set-Responses @(
        $previous
        [pscustomobject]@{ StatusCode = 200; Content = $firstPage }
        [pscustomobject]@{ StatusCode = 200; Content = @($draft) }
    )
    $result = New-GitHubDraftRelease @releaseArgs
    if ($result.Created -or -not $result.Draft -or $result.Id -ne 1 -or
        $script:requests.Count -ne 3 -or $script:requests[2] -notlike '*page=2') {
        throw 'An existing draft on a later page was not reused.'
    }

    Set-Responses @($previous, [pscustomobject]@{ StatusCode = 200; Content = @($published) })
    Assert-Throws { New-GitHubDraftRelease @releaseArgs } 'published release'

    Set-Responses @(
        $previous
        [pscustomobject]@{ StatusCode = 200; Content = @() }
        $generated
        [pscustomobject]@{ StatusCode = 201; Content = $draft }
    )
    $highlight = '- Fix concurrent invocation binding metadata. (#123)'
    $result = New-GitHubDraftRelease @releaseArgs -ReleaseHighlights $highlight
    if (-not $result.Created -or -not $result.Draft -or $script:requests.Count -ne 4) {
        throw 'A missing draft was not created.'
    }
    if ($script:requests[0] -cne 'Get repos/Azure/example/releases/tags/1.2.2' -or
        $script:requests[2] -cne 'Post repos/Azure/example/releases/generate-notes' -or
        $script:requestBodies[2].previous_tag_name -cne '1.2.2' -or
        $script:requestBodies[2].target_commitish -cne $releaseArgs.Commit -or
        $script:requestBodies[2].tag_name -cne '1.2.3' -or
        $script:requestBodies[3].body -cne "## Highlights`n$highlight`n`n$notes" -or
        $script:requestBodies[3].ContainsKey('generate_release_notes')) {
        throw 'Draft notes did not preserve the explicit baseline, build commit, highlights, and generated changes.'
    }

    Set-Responses @(
        $previous
        [pscustomobject]@{ StatusCode = 200; Content = @() }
        $generated
        [pscustomobject]@{ StatusCode = 201; Content = $draft }
    )
    $null = New-GitHubDraftRelease @releaseArgs
    if ($script:requestBodies[3].body -cne $notes) {
        throw 'Generated notes were changed when no highlights were supplied.'
    }

    Set-Responses @(
        $previous
        [pscustomobject]@{ StatusCode = 200; Content = @() }
        $generated
        [pscustomobject]@{ StatusCode = 422; Content = [pscustomobject]@{ message = 'conflict' } }
        [pscustomobject]@{ StatusCode = 200; Content = @($draft) }
    )
    $result = New-GitHubDraftRelease @releaseArgs
    if ($result.Created -or $result.Id -ne 1 -or $script:requests.Count -ne 5) {
        throw 'A draft created by a concurrent request was not reused.'
    }

    Set-Responses @($previous, [pscustomobject]@{ StatusCode = 403; Content = $null })
    Assert-Throws { New-GitHubDraftRelease @releaseArgs } 'Listing releases'

    Set-Responses @($previous, [pscustomobject]@{ StatusCode = 200; Content = @($draft, $draft) })
    Assert-Throws { New-GitHubDraftRelease @releaseArgs } 'Multiple releases'

    foreach ($invalidTag in @('1.2.3', '1.2.4', '2.19.999', 'not-a-version')) {
        Set-Responses @()
        $invalidArgs = $releaseArgs.Clone()
        $invalidArgs.PreviousTag = $invalidTag
        Assert-Throws { New-GitHubDraftRelease @invalidArgs } 'previous tag'
        if ($script:requests.Count -ne 0) { throw 'An invalid baseline reached GitHub.' }
    }
    foreach ($previousResponse in @(
        [pscustomobject]@{ StatusCode = 404; Content = $null }
        [pscustomobject]@{ StatusCode = 200; Content = [pscustomobject]@{ tag_name = '1.2.2'; draft = $true; prerelease = $false } }
        [pscustomobject]@{ StatusCode = 200; Content = [pscustomobject]@{ tag_name = '1.2.2'; draft = $false; prerelease = $true } }
    )) {
        Set-Responses @($previousResponse)
        Assert-Throws { New-GitHubDraftRelease @releaseArgs } 'previous release'
        if ($script:requests.Count -ne 1) { throw 'An unpublished baseline allowed further release requests.' }
    }
    Set-Responses @(
        $previous
        [pscustomobject]@{ StatusCode = 200; Content = @() }
        [pscustomobject]@{ StatusCode = 403; Content = $null }
    )
    Assert-Throws { New-GitHubDraftRelease @releaseArgs } 'Generating release notes'
    if ($script:requests.Count -ne 3) { throw 'A release was created after note generation failed.' }

    $wrongBaseline = [pscustomobject]@{
        tag_name = '1.2.3'; draft = $true; id = 3; html_url = 'https://example.test/wrong'
        body = $notes.Replace('1.2.2...', '1.2.1...')
    }
    Set-Responses @($previous, [pscustomobject]@{ StatusCode = 200; Content = @($wrongBaseline) })
    Assert-Throws { New-GitHubDraftRelease @releaseArgs } 'expected comparison'
    Set-Responses @(
        $previous
        [pscustomobject]@{ StatusCode = 200; Content = @() }
        [pscustomobject]@{ StatusCode = 200; Content = [pscustomobject]@{ body = '' } }
    )
    Assert-Throws { New-GitHubDraftRelease @releaseArgs } 'expected comparison'

    $preflight = [regex]::Match($Pipeline, '(?ms)- pwsh: \|\r?\n(?<body>.*?)(?=^                displayName:)').Groups['body'].Value
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($preflight, [ref]$tokens, [ref]$errors)
    if ($errors.Count -ne 0) { throw ($errors | Out-String) }
    $preview = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.IfStatementAst] -and
        $node.Clauses[0].Item1.Extent.Text -like '*$env:ACTION*' -and
        $node.Clauses[0].Item1.Extent.Text -like '*$env:PREVIOUS_TAG*'
    }, $true)
    if ($null -eq $preview -or $preflight.IndexOf('Test-GitPushAccess') -lt $preview.Extent.EndOffset) {
        throw 'Release note preview must run in preflight before write permission probes.'
    }
    $previewScript = [scriptblock]::Create($preview.Extent.Text)
    $savedAction = $env:ACTION
    $savedPreviousTag = $env:PREVIOUS_TAG
    $savedCommit = $env:OFFICIAL_BUILD_COMMIT
    try {
        $workerAuth = $releaseArgs.Authorization
        $worker = $releaseArgs.Repository
        $version = $releaseArgs.Version
        $env:PREVIOUS_TAG = '1.2.2'
        $env:OFFICIAL_BUILD_COMMIT = $releaseArgs.Commit
        foreach ($action in @('prepare', 'publish')) {
            $env:ACTION = $action
            Set-Responses @($previous, $generated)
            & $previewScript
            $expectedTarget = if ($action -eq 'publish') { $releaseArgs.Commit } else { 'dev' }
            if ($script:requests.Count -ne 2 -or
                $script:requests[1] -cne 'Post repos/Azure/example/releases/generate-notes' -or
                $script:requestBodies[1].target_commitish -cne $expectedTarget -or
                $script:requestBodies[1].previous_tag_name -cne '1.2.2') {
                throw "The $action preflight did not preview the correct comparison without creating a release."
            }
        }
        $env:PREVIOUS_TAG = ''
        $env:ACTION = 'publish'
        Set-Responses @()
        Assert-Throws { & $previewScript } 'explicit previousTag'
        $env:ACTION = 'preflight'
        & $previewScript
        if ($script:requests.Count -ne 0) { throw 'Preflight without release inputs generated notes.' }
    }
    finally {
        $env:ACTION = $savedAction
        $env:PREVIOUS_TAG = $savedPreviousTag
        $env:OFFICIAL_BUILD_COMMIT = $savedCommit
    }

    Write-Host 'GitHub draft release tests passed.'
} $pipeline

$refspecs = [regex]::Matches($pipeline, '(?<quote>["''])\+refs/heads/[^"''\r\n]*\$[^"''\r\n]*\k<quote>')
if ($refspecs.Count -eq 0) {
    throw 'No dynamic Git fetch refspecs were found in the release pipeline.'
}
$version = '2.19.999'
$branch = 'java/2.19.999'
foreach ($refspec in $refspecs) {
    $actual = & ([scriptblock]::Create($refspec.Value))
    $source = if ($refspec.Value -match '\$\{?branch\}?') { $branch } else { "release/$version" }
    $expected = "+refs/heads/${source}:refs/remotes/origin/$source"
    if ($actual -cne $expected) {
        throw "Git fetch refspec '$actual' did not match '$expected'."
    }
}
Write-Host 'Release pipeline Git refspec tests passed.'

$fixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) "java-worker-release-tests-$([guid]::NewGuid())"
function New-HostFixture {
    param([string] $Notes)
    $repository = Join-Path $fixtureRoot ([guid]::NewGuid().ToString())
    $propsDirectory = Join-Path (Join-Path $repository 'eng') 'build'
    New-Item -ItemType Directory -Path $propsDirectory -Force | Out-Null
    git -C $repository init --quiet
    if ($LASTEXITCODE -ne 0) { throw 'Initializing Host fixture failed.' }
    git -C $repository config user.name 'Release test'
    git -C $repository config user.email 'release-test@example.test'
    git -C $repository config core.autocrlf false
    git -C $repository checkout -b dev --quiet
    if ($LASTEXITCODE -ne 0) { throw 'Creating Host fixture base branch failed.' }
    [System.IO.File]::WriteAllText(
        (Join-Path $propsDirectory 'Workers.Java.props'),
        '<PackageReference Include="Microsoft.Azure.Functions.JavaWorker" VersionOverride="2.19.5" />',
        [System.Text.UTF8Encoding]::new($false)
    )
    [System.IO.File]::WriteAllText((Join-Path $repository 'release_notes.md'), $Notes, [System.Text.UTF8Encoding]::new($false))
    git -C $repository add .
    git -C $repository commit -m base --quiet
    if ($LASTEXITCODE -ne 0) { throw 'Committing Host fixture base failed.' }
    git -C $repository checkout -b release-test --quiet
    if ($LASTEXITCODE -ne 0) { throw 'Creating Host fixture release branch failed.' }
    return $repository
}
function Assert-HostNotesRejected {
    param([string] $Repository)
    $rejected = $false
    try {
        $null = Assert-HostJavaWorkerBranchChanges -RepositoryPath $Repository -BaseRef 'dev' -BranchRef 'release-test' -Version $version
    }
    catch {
        if ($_.Exception.Message -notlike '*only the expected Java Worker release note*') { throw }
        $rejected = $true
    }
    if (-not $rejected) { throw 'An unrelated Host release note change was accepted.' }
}
try {
    $entry = "- Update Java Worker Version to [$version](https://github.com/Azure/azure-functions-java-worker/releases/tag/$version)"
    foreach ($attack in @(
        @{ Base = "first`n---`nlast`n"; Changed = "first`nlast`n$entry`n" },
        @{ Base = "first`nsecond`nlast`n"; Changed = "second`nlast`nfirst`n$entry" }
    )) {
        $repository = New-HostFixture -Notes $attack.Base
        Update-HostJavaWorkerVersion -RepositoryPath $repository -Version $version
        [System.IO.File]::WriteAllText((Join-Path $repository 'release_notes.md'), $attack.Changed, [System.Text.UTF8Encoding]::new($false))
        git -C $repository add .
        git -C $repository commit -m unexpected --quiet
        if ($LASTEXITCODE -ne 0) { throw 'Committing unexpected Host fixture change failed.' }
        Assert-HostNotesRejected -Repository $repository
    }

    foreach ($notes in @("first`nlast", "first`r`nlast", "first`nlast`n", "first`n---")) {
        $repository = New-HostFixture -Notes $notes
        Update-HostJavaWorkerVersion -RepositoryPath $repository -Version $version
        git -C $repository add .
        git -C $repository commit -m release --quiet
        if ($LASTEXITCODE -ne 0) { throw 'Committing Host fixture release failed.' }
        $null = Assert-HostJavaWorkerBranchChanges -RepositoryPath $repository -BaseRef 'dev' -BranchRef 'release-test' -Version $version

        [System.IO.File]::AppendAllText((Join-Path $repository 'release_notes.md'), "unrelated`n")
        git -C $repository add .
        git -C $repository commit -m unrelated --quiet
        if ($LASTEXITCODE -ne 0) { throw 'Committing unrelated Host fixture change failed.' }
        Assert-HostNotesRejected -Repository $repository
    }

    & {
        param([string] $FixtureRoot, [string] $Pipeline)

        function Invoke-FixtureGit {
            param([string] $Repository, [string[]] $GitArgs)
            $output = git -C $Repository @GitArgs
            if ($LASTEXITCODE -ne 0) { throw "Fixture Git command failed: $($GitArgs -join ' ')" }
            return $output
        }
        function Assert-Throws {
            param([scriptblock] $Action, [string] $ExpectedMessage)
            $caught = $false
            try { & $Action }
            catch {
                if ($_.Exception.Message -notlike "*$ExpectedMessage*") { throw }
                $caught = $true
            }
            if (-not $caught) { throw "Expected an error containing '$ExpectedMessage'." }
        }
        function Assert-RefreshRejected {
            param([string] $Message)
            $before = Invoke-FixtureGit $workerPath @('rev-parse', 'HEAD')
            $caught = $false
            try { & $refreshScript }
            catch {
                if ($_.Exception.Message -notlike "*$Message*") { throw }
                $caught = $true
            }
            if (-not $caught) { throw "Expected refresh to reject '$Message'." }
            if ((Invoke-FixtureGit $workerPath @('rev-parse', 'HEAD')) -ne $before) {
                throw 'A rejected refresh changed the release branch.'
            }
        }
        function Invoke-RestMethod {
            param($Uri, $Headers, [switch] $SkipHttpErrorCheck, [string] $StatusCodeVariable)
            if ($Uri -like '*/_apis/build/builds?definitions=*') {
                Set-Variable -Name $StatusCodeVariable -Value 200 -Scope 1
                return [pscustomobject]@{ value = @($fixtureRuns) }
            }
            Set-Variable -Name $StatusCodeVariable -Value $fixtureStatus -Scope 1
            return [pscustomobject]@{
                value = @([pscustomobject]@{
                    name = 'Microsoft.Azure.Functions.JavaWorker'
                    versions = @($fixtureVersions)
                })
            }
        }

        $prepare = [regex]::Matches($Pipeline, '(?ms)- pwsh: \|\r?\n(?<body>.*?)(?=^                displayName:)')[1].Groups['body'].Value
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($prepare, [ref]$tokens, [ref]$errors)
        if ($errors.Count -ne 0) { throw ($errors | Out-String) }
        $refresh = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -like '*REFRESH_RELEASE_BRANCH*'
        }, $true)
        if ($null -eq $refresh) { throw 'No existing-branch refresh implementation found.' }
        $refreshScript = [scriptblock]::Create($refresh.Extent.Text)

        $root = Join-Path $FixtureRoot ([guid]::NewGuid().ToString())
        $workerPath = Join-Path $root 'worker'
        $remotePath = Join-Path $root 'remote.git'
        New-Item -ItemType Directory -Path $workerPath, $remotePath -Force | Out-Null
        Invoke-FixtureGit $remotePath @('init', '--bare', '--quiet')
        Invoke-FixtureGit $workerPath @('init', '--quiet')
        Invoke-FixtureGit $workerPath @('config', 'user.name', 'Release test')
        Invoke-FixtureGit $workerPath @('config', 'user.email', 'release-test@example.test')
        Invoke-FixtureGit $workerPath @('config', 'core.autocrlf', 'false')
        Invoke-FixtureGit $workerPath @('checkout', '-b', 'dev', '--quiet')
        $pomPath = Join-Path $workerPath 'pom.xml'
        $pom = "<project>`n  <artifactId>azure-functions-java-worker</artifactId>`n  <version>2.19.5</version>`n" + ("`n" * 10) +
            "  <properties><guava.version>33.5.0-android</guava.version></properties>`n</project>`n"
        [System.IO.File]::WriteAllText($pomPath, $pom)
        Invoke-FixtureGit $workerPath @('add', 'pom.xml')
        Invoke-FixtureGit $workerPath @('commit', '-m', 'base', '--quiet')
        Invoke-FixtureGit $workerPath @('remote', 'add', 'origin', $remotePath)
        Invoke-FixtureGit $workerPath @('push', '--quiet', 'origin', 'dev')
        $branch = 'release/2.19.6'
        $version = '2.19.6'
        Invoke-FixtureGit $workerPath @('checkout', '-b', $branch, '--quiet')
        Set-WorkerPomVersion -RepositoryPath $workerPath -Version $version
        Invoke-FixtureGit $workerPath @('commit', '-am', 'release version', '--quiet')
        Invoke-FixtureGit $workerPath @('push', '--quiet', 'origin', $branch)
        $originalRelease = Invoke-FixtureGit $workerPath @('rev-parse', 'HEAD')
        Invoke-FixtureGit $workerPath @('checkout', 'dev', '--quiet')
        [System.IO.File]::WriteAllText($pomPath, $pom.Replace('33.5.0-android', '33.7.2-android'))
        Invoke-FixtureGit $workerPath @('commit', '-am', 'dependency fix', '--quiet')
        Invoke-FixtureGit $workerPath @('push', '--quiet', 'origin', 'dev')
        $devCommit = Invoke-FixtureGit $workerPath @('rev-parse', 'HEAD')
        Invoke-FixtureGit $workerPath @('checkout', $branch, '--quiet')
        $savedRefresh = $env:REFRESH_RELEASE_BRANCH
        $savedExpected = $env:EXPECTED_DEV_COMMIT
        $savedBuildId = $env:BUILD_BUILDID
        $savedCollection = $env:SYSTEM_COLLECTIONURI
        try {
            $env:BUILD_BUILDID = '100'
            $env:SYSTEM_COLLECTIONURI = 'https://dev.azure.com/example/'
            $fixtureRuns = @([pscustomobject]@{ id = 100; buildNumber = 'self'; status = 'inProgress' })
            $fixtureStatus = 200
            $fixtureVersions = @()
            $env:REFRESH_RELEASE_BRANCH = 'false'
            & $refreshScript
            if ((Invoke-FixtureGit $workerPath @('rev-parse', 'HEAD')) -ne $originalRelease) {
                throw 'Prepare changed an existing branch without an explicit refresh.'
            }
            $env:REFRESH_RELEASE_BRANCH = 'true'
            $env:EXPECTED_DEV_COMMIT = $originalRelease
            Assert-RefreshRejected 'reviewed dev commit'
            $env:EXPECTED_DEV_COMMIT = $devCommit
            Invoke-FixtureGit $workerPath @('tag', $version)
            Invoke-FixtureGit $workerPath @('push', '--quiet', 'origin', "refs/tags/$version")
            Assert-RefreshRejected 'Tag'
            Invoke-FixtureGit $workerPath @('push', '--quiet', 'origin', ":refs/tags/$version")
            $fixtureVersions = @([pscustomobject]@{ version = $version; isDeleted = $true })
            Assert-RefreshRejected 'exists or is reserved'
            $fixtureVersions = @()
            $fixtureStatus = 403
            Assert-RefreshRejected 'HTTP 403'
            $fixtureStatus = 200
            $fixtureRuns += [pscustomobject]@{ id = 101; buildNumber = 'publish'; status = 'inProgress' }
            Assert-RefreshRejected 'Another release run is active: publish (101)'
            $fixtureRuns = @($fixtureRuns[0])
            & $refreshScript
            $null = Assert-ReleaseBranchVersionChange -RepositoryPath $workerPath -BaseRef 'refs/remotes/origin/dev' -BranchRef "refs/heads/$branch" -Version $version
            Invoke-FixtureGit $workerPath @('merge-base', '--is-ancestor', $devCommit, 'HEAD')
            if (-not ([System.IO.File]::ReadAllText($pomPath)).Contains('33.7.2-android')) {
                throw 'Refresh did not include the reviewed dependency fix.'
            }
            $refreshed = Invoke-FixtureGit $workerPath @('rev-parse', 'HEAD')
            & $refreshScript
            if ((Invoke-FixtureGit $workerPath @('rev-parse', 'HEAD')) -ne $refreshed) {
                throw 'Repeating refresh created a different release commit.'
            }

            $releaseRef = 'refs/remotes/origin/release/2.19.6'
            Invoke-FixtureGit $workerPath @('fetch', '--quiet', 'origin', "+refs/heads/${branch}:$releaseRef")
            $null = Assert-PublishReleaseBranch -RepositoryPath $workerPath -BaseRef 'refs/remotes/origin/dev' -BranchRef $releaseRef -Version $version -Commit $refreshed
            Invoke-FixtureGit $workerPath @('tag', '-f', '-a', $version, '-m', 'release', $refreshed)
            Invoke-FixtureGit $workerPath @('push', '--quiet', 'origin', "refs/tags/$version")
            Invoke-FixtureGit $workerPath @('checkout', 'dev', '--quiet')
            Invoke-FixtureGit $workerPath @('merge', '--no-ff', '--quiet', '-m', 'merge-back', $branch)
            Invoke-FixtureGit $workerPath @('push', '--quiet', 'origin', 'dev')
            Invoke-FixtureGit $workerPath @('fetch', '--quiet', 'origin', '+refs/heads/dev:refs/remotes/origin/dev')
            Assert-Throws { Assert-ReleaseBranchVersionChange -RepositoryPath $workerPath -BaseRef 'refs/remotes/origin/dev' -BranchRef $releaseRef -Version $version } 'must be greater than the base version'
            $retry = Assert-PublishReleaseBranch -RepositoryPath $workerPath -BaseRef 'refs/remotes/origin/dev' -BranchRef $releaseRef -Version $version -Commit $refreshed
            if (-not $retry.Tagged) { throw 'A merged merge-back retry did not use the existing tag.' }
            Assert-Throws { Assert-PublishReleaseBranch -RepositoryPath $workerPath -BaseRef 'refs/remotes/origin/dev' -BranchRef $releaseRef -Version $version -Commit $originalRelease } 'not the official build commit'
            Invoke-FixtureGit $workerPath @('push', '--quiet', 'origin', ":refs/tags/$version")
            Assert-Throws { Assert-PublishReleaseBranch -RepositoryPath $workerPath -BaseRef 'refs/remotes/origin/dev' -BranchRef $releaseRef -Version $version -Commit $refreshed } 'must be greater than the base version'
        }
        finally {
            $env:REFRESH_RELEASE_BRANCH = $savedRefresh
            $env:EXPECTED_DEV_COMMIT = $savedExpected
            $env:BUILD_BUILDID = $savedBuildId
            $env:SYSTEM_COLLECTIONURI = $savedCollection
        }
    } $fixtureRoot $pipeline
    Write-Host 'Unpublished release branch refresh tests passed.'
}
finally {
    if (Test-Path -LiteralPath $fixtureRoot) {
        Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
    }
}
Write-Host 'Host release note branch validation tests passed.'
