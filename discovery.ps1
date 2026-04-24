<#
.SYNOPSIS
    GitLab Discovery — Lists every group and project (repository) visible to
    a GitLab personal access token and exports the results to CSV and JSON.

.DESCRIPTION
    This script connects to the GitLab REST API (v4) and enumerates all groups
    and projects (repositories) the supplied token can access. Results are
    written to both a JSON file (full API payload) and a flat CSV file suitable
    for spreadsheets or further processing.

    Features:
      - Automatic keyset pagination (handles thousands of projects)
      - Retry with exponential back-off on rate-limit (429) and server errors (5xx)
      - Scoped queries: all memberships, all visible, or a specific group tree
      - No external modules required — uses only built-in PowerShell cmdlets
      - Works on PowerShell 5.1 (Windows) and PowerShell 7+ (cross-platform)

    Token scope needed: read_api (minimum).

    PREREQUISITES
    =============
    1. PowerShell 5.1+ (built into Windows) or PowerShell 7+ (cross-platform).
    2. A GitLab Personal Access Token with the "read_api" scope.
       Create one at: GitLab -> Settings -> Access Tokens.
    3. Network access to the target GitLab instance.

    HOW TO RUN
    ==========
    Step 1: Open PowerShell.

    Step 2: If you get an execution policy error, run (one-time):
        Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned

    Step 3: Set your GitLab token (choose one method):
        Option A — Environment variable:
            $env:GITLAB_TOKEN = "glpat-your-token-here"
        Option B — Pass directly via the -Token parameter.

    Step 4: Run the script:
        .\discovery.ps1 -Group "your-group-name"

    Step 5: Check the output files in the current directory:
        - gitlab_inventory.csv  (spreadsheet-ready table of all repos)
        - gitlab_inventory.json (full API payload for audit/reference)

    OUTPUT
    ======
    CSV columns: project_id, project_name, path_with_namespace, group_path,
    visibility, default_branch, archived, empty_repo, repo_size_bytes,
    last_activity_at, created_at, http_clone_url, ssh_clone_url, web_url.

    TROUBLESHOOTING
    ===============
    - "401 Unauthorized"  -> Token is expired or invalid.
    - "403 Forbidden"     -> Token needs the read_api scope.
    - Script hangs / slow -> Use -Group to limit the scan scope.

.PARAMETER Url
    Base URL of the GitLab instance. Defaults to https://gitlab.com.
    For self-hosted instances use e.g. https://gitlab.mycompany.com.

.PARAMETER Token
    GitLab personal access token with at least the read_api scope.
    If omitted, the script reads the GITLAB_TOKEN environment variable.
    Create a token at: GitLab -> Settings -> Access Tokens.

.PARAMETER Group
    Limit discovery to this group path and its subgroups.
    Recommended for most use cases to avoid scanning all of gitlab.com.
    Example: "my-org" or "my-org/team-a".

.PARAMETER AllVisible
    When set, lists every project the token can see (not just memberships).
    WARNING: On gitlab.com this can be very slow. Use -Group instead.

.PARAMETER OutPrefix
    Filename prefix for the output files. Defaults to "gitlab_inventory".
    Produces <OutPrefix>.json and <OutPrefix>.csv in the current directory.

.EXAMPLE
    .\discovery.ps1 -Group "my-org"

    Scans the "my-org" group and all its subgroups using the GITLAB_TOKEN
    environment variable. Writes gitlab_inventory.csv and gitlab_inventory.json.

.EXAMPLE
    .\discovery.ps1 -Group "my-org" -Token "glpat-xxxxxxxxxxxx"

    Same as above but passes the token directly instead of using the
    environment variable.

.EXAMPLE
    .\discovery.ps1 -Url https://gitlab.mycompany.com -Group "my-org"

    Scans a self-hosted GitLab instance.

.EXAMPLE
    .\discovery.ps1

    Lists all projects where the token owner is a member on gitlab.com.

.EXAMPLE
    .\discovery.ps1 -AllVisible -OutPrefix "full_scan"

    Lists every project visible to the token and writes output to
    full_scan.csv and full_scan.json.

.NOTES
    Author : gl_discovery contributors
    License: MIT
    Requires: PowerShell 5.1+ or PowerShell 7+
    No external modules or dependencies needed.
#>

[CmdletBinding()]
param(
    [Parameter(HelpMessage = "Base URL of the GitLab instance")]
    [ValidateNotNullOrEmpty()]
    [string]$Url = "https://gitlab.com",

    [Parameter(HelpMessage = "GitLab personal access token (read_api scope)")]
    [string]$Token,

    [Parameter(HelpMessage = "Limit to this group path (e.g. 'my-org')")]
    [string]$Group,

    [Parameter(HelpMessage = "List every project the token can see")]
    [switch]$AllVisible,

    [Parameter(HelpMessage = "Output filename prefix")]
    [ValidateNotNullOrEmpty()]
    [string]$OutPrefix = "gitlab_inventory"
)

# ---------------------------------------------------------------------------
# Strict mode — catch common mistakes early
# ---------------------------------------------------------------------------
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------------------
# Helper: terminate with a clear error message
# ---------------------------------------------------------------------------
function Stop-WithError {
    <#
    .SYNOPSIS
        Prints an error message to stderr and exits with a non-zero code.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [int]$ExitCode = 1
    )
    Write-Error "ERROR: $Message"
    exit $ExitCode
}

# ---------------------------------------------------------------------------
# Helper: invoke a single GitLab API GET request with retry logic
# ---------------------------------------------------------------------------
function Invoke-GitLabApi {
    <#
    .SYNOPSIS
        Sends a GET request to a GitLab API endpoint.
    .DESCRIPTION
        Returns a PSCustomObject with two properties:
          - Data    : the parsed JSON response body (array or object)
          - Headers : a plain hashtable of response headers
        Uses Invoke-RestMethod with -ResponseHeadersVariable so that
        headers are always returned as a regular Dictionary, which works
        identically in PowerShell 5.1 and PowerShell 7+.
        Automatically retries on HTTP 429 (rate-limited) and 5xx (server
        error) with exponential back-off. Aborts immediately on 401/403.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Uri,

        [Parameter(Mandatory)]
        [string]$Token,

        [int]$MaxRetries = 3
    )

    # Build common request parameters.
    # Invoke-RestMethod returns parsed JSON directly and
    # -ResponseHeadersVariable gives us a plain hashtable of headers.
    $requestParams = @{
        Uri                     = $Uri
        Method                  = "GET"
        Headers                 = @{ "PRIVATE-TOKEN" = $Token }
        ContentType             = "application/json"
        ResponseHeadersVariable = "respHeaders"
        TimeoutSec              = 60
    }

    for ($attempt = 0; $attempt -lt $MaxRetries; $attempt++) {
        try {
            $data = Invoke-RestMethod @requestParams

            return [PSCustomObject]@{
                Data    = $data
                Headers = $respHeaders   # plain hashtable from -ResponseHeadersVariable
            }
        }
        catch {
            $statusCode = 0
            if ($_.Exception.Response) {
                $statusCode = [int]$_.Exception.Response.StatusCode
            }

            # 401 / 403 — token problems, no point retrying
            if ($statusCode -eq 401) {
                Stop-WithError "401 Unauthorized — check your GitLab token (needs read_api scope)."
            }
            if ($statusCode -eq 403) {
                Stop-WithError "403 Forbidden — token is invalid or lacks permission (needs read_api scope)."
            }

            # 429 (rate-limit) or 5xx (server error) — retry with back-off
            if ($statusCode -eq 429 -or ($statusCode -ge 500 -and $statusCode -lt 600)) {
                $wait = [math]::Pow(2, $attempt)
                Write-Warning "HTTP $statusCode on $Uri — retrying in ${wait}s (attempt $($attempt + 1)/$MaxRetries)..."
                Start-Sleep -Seconds $wait
                continue
            }

            # Any other HTTP error — abort
            if ($statusCode -gt 0) {
                Stop-WithError "HTTP $statusCode on ${Uri}: $($_.Exception.Message)"
            }

            # Network / connection error — retry with back-off
            if ($attempt -eq ($MaxRetries - 1)) {
                Stop-WithError "Network error on ${Uri}: $($_.Exception.Message)"
            }
            $wait = [math]::Pow(2, $attempt)
            Write-Warning "Network error, retrying in ${wait}s (attempt $($attempt + 1)/$MaxRetries)..."
            Start-Sleep -Seconds $wait
        }
    }

    Stop-WithError "Giving up after $MaxRetries retries on $Uri"
}

# ---------------------------------------------------------------------------
# Helper: parse the RFC 5988 Link header to find the "next" page URL
# ---------------------------------------------------------------------------
function Get-NextPageUrl {
    <#
    .SYNOPSIS
        Extracts the URL with rel="next" from a Link header value.
    .DESCRIPTION
        GitLab uses RFC 5988 Link headers for pagination. This function
        parses the header and returns the next-page URL, or $null if there
        is no next page.
    #>
    param(
        [AllowNull()]
        [AllowEmptyString()]
        $LinkHeader
    )

    if (-not $LinkHeader) { return $null }

    # The header may come as a string or a string array — normalize
    $headerValue = if ($LinkHeader -is [array]) { $LinkHeader[0] } else { $LinkHeader }
    if ([string]::IsNullOrWhiteSpace($headerValue)) { return $null }

    # Split on commas (each segment is a URL + rel pair)
    foreach ($part in $headerValue -split ",") {
        $segments = $part -split ";"
        if ($segments.Count -lt 2) { continue }

        $url = $segments[0].Trim().TrimStart("<").TrimEnd(">")
        $rel = $segments[1].Trim()

        if ($rel -eq 'rel="next"') {
            return $url
        }
    }

    return $null
}

# ---------------------------------------------------------------------------
# Helper: paginate through all results from a GitLab API list endpoint
# ---------------------------------------------------------------------------
function Get-AllPages {
    <#
    .SYNOPSIS
        Fetches all items from a paginated GitLab API endpoint.
    .DESCRIPTION
        Uses keyset pagination (order_by=id, sort=asc) with 100 items per
        page. Follows the "next" Link header until all pages are consumed.
        Returns an array of all items.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$BaseUrl,

        [Parameter(Mandatory)]
        [string]$Token,

        [hashtable]$Params = @{}
    )

    # Set pagination defaults (keyset pagination is the most efficient)
    $queryParams = @{
        per_page   = "100"
        pagination = "keyset"
        order_by   = "id"
        sort       = "asc"
    }

    # Merge caller-supplied parameters (they take precedence)
    foreach ($key in $Params.Keys) {
        $queryParams[$key] = $Params[$key]
    }

    # Build the initial query string
    $queryString = ($queryParams.GetEnumerator() |
        ForEach-Object { "$($_.Key)=$([uri]::EscapeDataString($_.Value))" }) -join "&"
    $url = "${BaseUrl}?${queryString}"

    $allItems = [System.Collections.Generic.List[object]]::new()

    while ($url) {
        $result = Invoke-GitLabApi -Uri $url -Token $Token

        # Append items from this page
        if ($result.Data) {
            # Ensure we iterate even if a single object is returned
            foreach ($item in @($result.Data)) {
                $allItems.Add($item)
            }
        }

        # Follow the next-page link from the Link header
        $linkHeader = $null
        foreach ($key in @("Link", "link")) {
            if ($result.Headers -and $result.Headers.ContainsKey($key)) {
                $linkHeader = $result.Headers[$key]
                break
            }
        }
        $url = Get-NextPageUrl -LinkHeader $linkHeader
    }

    return $allItems
}

# ---------------------------------------------------------------------------
# Fetch all groups visible to the token
# ---------------------------------------------------------------------------
function Get-GitLabGroups {
    <#
    .SYNOPSIS
        Retrieves all GitLab groups the token can access.
    .DESCRIPTION
        If a root group is specified, fetches that group and all its
        descendant subgroups. Otherwise fetches all available groups.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$ApiBase,

        [Parameter(Mandatory)]
        [string]$Token,

        [string]$RootGroup
    )

    if ($RootGroup) {
        $encoded = [uri]::EscapeDataString($RootGroup)

        # Fetch the root group itself
        $rootResult = Invoke-GitLabApi -Uri "$ApiBase/groups/$encoded" -Token $Token
        $groups = [System.Collections.Generic.List[object]]::new()
        $groups.Add($rootResult.Data)

        # Fetch all descendant (nested) subgroups
        $descendants = Get-AllPages -BaseUrl "$ApiBase/groups/$encoded/descendant_groups" -Token $Token
        foreach ($g in @($descendants)) { $groups.Add($g) }

        return $groups
    }
    else {
        return Get-AllPages -BaseUrl "$ApiBase/groups" -Token $Token -Params @{ all_available = "true" }
    }
}

# ---------------------------------------------------------------------------
# Fetch all projects (repositories) visible to the token
# ---------------------------------------------------------------------------
function Get-GitLabProjects {
    <#
    .SYNOPSIS
        Retrieves all GitLab projects (repositories) the token can access.
    .DESCRIPTION
        If a root group is specified, fetches projects within that group and
        all its subgroups. Otherwise fetches projects based on membership or
        full visibility depending on the AllVisible flag.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$ApiBase,

        [Parameter(Mandatory)]
        [string]$Token,

        [bool]$AllVisible = $false,

        [string]$RootGroup
    )

    if ($RootGroup) {
        $encoded = [uri]::EscapeDataString($RootGroup)
        return Get-AllPages -BaseUrl "$ApiBase/groups/$encoded/projects" -Token $Token -Params @{
            include_subgroups = "true"
            archived          = "false"
            statistics        = "true"
        }
    }
    else {
        $params = @{ statistics = "true" }
        if (-not $AllVisible) {
            $params["membership"] = "true"
        }
        return Get-AllPages -BaseUrl "$ApiBase/projects" -Token $Token -Params $params
    }
}

# ===========================================================================
# MAIN EXECUTION
# ===========================================================================

# --- Resolve the API token ------------------------------------------------
if (-not $Token) {
    $Token = $env:GITLAB_TOKEN
}
if (-not $Token) {
    Stop-WithError "No token provided. Pass -Token or set the GITLAB_TOKEN environment variable (personal access token, read_api scope)."
}

# --- Build the API base URL -----------------------------------------------
$apiBase = $Url.TrimEnd("/") + "/api/v4"
Write-Host "Connecting to $apiBase ..." -ForegroundColor Cyan

# --- Verify the token by fetching the current user ------------------------
try {
    $userResult = Invoke-GitLabApi -Uri "$apiBase/user" -Token $Token
    $user = $userResult.Data
    Write-Host "Authenticated as: $($user.username) ($($user.name))" -ForegroundColor Green
}
catch {
    Stop-WithError "Failed to authenticate. Verify your token and GitLab URL."
}

# --- Fetch groups ---------------------------------------------------------
Write-Host "Fetching groups..." -ForegroundColor Cyan
$groups = @(Get-GitLabGroups -ApiBase $apiBase -Token $Token -RootGroup $Group)
Write-Host "  $($groups.Count) group(s) found" -ForegroundColor Gray

# --- Fetch projects (repositories) ----------------------------------------
Write-Host "Fetching projects (repositories)..." -ForegroundColor Cyan
$projects = @(Get-GitLabProjects -ApiBase $apiBase -Token $Token -AllVisible $AllVisible.IsPresent -RootGroup $Group)
Write-Host "  $($projects.Count) project(s) / repo(s) found" -ForegroundColor Gray

# --- Enrich projects with statistics and LFS info -------------------------
# Group project listings with keyset pagination omit statistics and lfs_enabled
$needsEnrich = @($projects | Where-Object {
    -not $_.PSObject.Properties["statistics"] -or
    -not $_.PSObject.Properties["lfs_enabled"]
})
if ($needsEnrich.Count -gt 0) {
    Write-Host "Fetching repo details for $($needsEnrich.Count) project(s)..." -ForegroundColor Cyan
    $count = 0
    foreach ($p in $needsEnrich) {
        $detail = Invoke-GitLabApi -Uri "$apiBase/projects/$($p.id)?statistics=true" -Token $Token
        $p | Add-Member -NotePropertyName "statistics" -NotePropertyValue $detail.Data.statistics -Force
        $p | Add-Member -NotePropertyName "lfs_enabled" -NotePropertyValue $detail.Data.lfs_enabled -Force
        $count++
        if ($count % 25 -eq 0) {
            Write-Host "  $count/$($needsEnrich.Count) done..." -ForegroundColor Gray
        }
    }
    Write-Host "  $($needsEnrich.Count) project(s) enriched" -ForegroundColor Gray
}

# --- Write JSON output (full API payload, useful for audits) ---------------
$jsonPath = "${OutPrefix}.json"
$jsonPayload = @{
    groups   = $groups
    projects = $projects
} | ConvertTo-Json -Depth 10

$jsonPayload | Out-File -FilePath $jsonPath -Encoding UTF8
Write-Host "Wrote $jsonPath" -ForegroundColor Green

# --- Write flat CSV output (one row per project/repo) ----------------------
$csvPath = "${OutPrefix}.csv"
$csvRows = foreach ($p in $projects) {
    [PSCustomObject]@{
        project_id            = $p.id
        project_name          = $p.name
        path_with_namespace   = $p.path_with_namespace
        group_path            = if ($p.namespace) { $p.namespace.full_path } else { "" }
        visibility            = $p.visibility
        default_branch        = $p.default_branch
        archived              = $p.archived
        empty_repo            = $p.empty_repo
        repo_size_bytes       = if ($p.PSObject.Properties["statistics"] -and $p.statistics) { $p.statistics.repository_size } else { "" }
        lfs_enabled           = if ($p.PSObject.Properties["lfs_enabled"]) { $p.lfs_enabled } else { "" }
        lfs_objects_size_bytes = if ($p.PSObject.Properties["statistics"] -and $p.statistics) { $p.statistics.lfs_objects_size } else { "" }
        storage_size_bytes    = if ($p.PSObject.Properties["statistics"] -and $p.statistics) { $p.statistics.storage_size } else { "" }
        last_activity_at      = $p.last_activity_at
        created_at            = $p.created_at
        http_clone_url        = $p.http_url_to_repo
        ssh_clone_url         = $p.ssh_url_to_repo
        web_url               = $p.web_url
    }
}

$csvRows | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8
Write-Host "Wrote $csvPath" -ForegroundColor Green

# --- Print a friendly grouped summary to the console ----------------------
$byGroup = @{}
foreach ($p in $projects) {
    $ns = if ($p.namespace) { $p.namespace.full_path } else { "(no namespace)" }
    if (-not $byGroup.ContainsKey($ns)) {
        $byGroup[$ns] = [System.Collections.Generic.List[object]]::new()
    }
    $byGroup[$ns].Add($p)
}

Write-Host ""
foreach ($groupPath in ($byGroup.Keys | Sort-Object)) {
    $repos = $byGroup[$groupPath]
    Write-Host "[$groupPath]  ($($repos.Count) repo(s))" -ForegroundColor Yellow
    foreach ($p in ($repos | Sort-Object -Property name)) {
        Write-Host "  - $($p.name)  <$($p.http_url_to_repo)>"
    }
    Write-Host ""
}

Write-Host "Discovery complete. $($projects.Count) repositories found across $($groups.Count) groups." -ForegroundColor Green
