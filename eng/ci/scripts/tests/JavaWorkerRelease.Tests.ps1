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
