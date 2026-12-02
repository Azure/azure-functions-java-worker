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
        [pscustomobject]@{
            Name      = $ruleset.name
            Include   = @($detail.Content.conditions.ref_name.include) -join ', '
            Rules     = @($detail.Content.rules | ForEach-Object type) -join ', '
            CanBypass = $detail.Content.current_user_can_bypass
        }
    }
}

Export-ModuleMember -Function Get-GitHubAuthorization, Invoke-GitHubApi, Test-GitPushAccess, Test-GitHubWriteEndpoint, Get-RulesetBypass
