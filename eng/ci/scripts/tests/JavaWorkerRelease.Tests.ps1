$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\JavaWorkerRelease.psm1') -Force

& (Get-Module JavaWorkerRelease) {
    $script:responses = [System.Collections.Generic.Queue[object]]::new()
    $script:requests = [System.Collections.Generic.List[string]]::new()

    function Invoke-GitHubApi {
        param($Authorization, $Method, $Path, $Body)
        $script:requests.Add("$Method $Path")
        if ($script:responses.Count -eq 0) {
            throw "Unexpected GitHub request: $Method $Path"
        }
        return $script:responses.Dequeue()
    }

    function Set-Responses {
        param([object[]] $Responses)
        $script:responses.Clear()
        $script:requests.Clear()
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
    }
    $draft = [pscustomobject]@{ tag_name = '1.2.3'; draft = $true; id = 1; html_url = 'https://example.test/draft' }
    $published = [pscustomobject]@{ tag_name = '1.2.3'; draft = $false; id = 2; html_url = 'https://example.test/release' }
    $firstPage = @(1..100 | ForEach-Object {
        [pscustomobject]@{ tag_name = "other-$_"; draft = $false }
    })

    Set-Responses @(
        [pscustomobject]@{ StatusCode = 200; Content = $firstPage }
        [pscustomobject]@{ StatusCode = 200; Content = @($draft) }
    )
    $result = New-GitHubDraftRelease @releaseArgs
    if ($result.Created -or -not $result.Draft -or $result.Id -ne 1 -or
        $script:requests.Count -ne 2 -or $script:requests[1] -notlike '*page=2') {
        throw 'An existing draft on a later page was not reused.'
    }

    Set-Responses @([pscustomobject]@{ StatusCode = 200; Content = @($published) })
    Assert-Throws { New-GitHubDraftRelease @releaseArgs } 'published release'

    Set-Responses @(
        [pscustomobject]@{ StatusCode = 200; Content = @() }
        [pscustomobject]@{ StatusCode = 201; Content = $draft }
    )
    $result = New-GitHubDraftRelease @releaseArgs
    if (-not $result.Created -or -not $result.Draft -or $script:requests.Count -ne 2) {
        throw 'A missing draft was not created.'
    }

    Set-Responses @(
        [pscustomobject]@{ StatusCode = 200; Content = @() }
        [pscustomobject]@{ StatusCode = 422; Content = [pscustomobject]@{ message = 'conflict' } }
        [pscustomobject]@{ StatusCode = 200; Content = @($draft) }
    )
    $result = New-GitHubDraftRelease @releaseArgs
    if ($result.Created -or $result.Id -ne 1 -or $script:requests.Count -ne 3) {
        throw 'A draft created by a concurrent request was not reused.'
    }

    Set-Responses @([pscustomobject]@{ StatusCode = 403; Content = $null })
    Assert-Throws { New-GitHubDraftRelease @releaseArgs } 'Listing releases'

    Set-Responses @([pscustomobject]@{ StatusCode = 200; Content = @($draft, $draft) })
    Assert-Throws { New-GitHubDraftRelease @releaseArgs } 'Multiple releases'

    Write-Host 'GitHub draft release tests passed.'
}

$pipelinePath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') '..') 'release.yml'
$pipeline = [System.IO.File]::ReadAllText((Resolve-Path $pipelinePath))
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
}
finally {
    if (Test-Path -LiteralPath $fixtureRoot) {
        Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
    }
}
Write-Host 'Host release note branch validation tests passed.'
