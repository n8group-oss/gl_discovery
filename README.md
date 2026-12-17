# GitLab Discovery

A lightweight PowerShell script that inventories all **groups** and **repositories** in a GitLab instance using the REST API. No external modules or dependencies required.

## What It Does

- Connects to GitLab using a personal access token
- Enumerates all groups and projects (repositories) the token can see
- Exports results to **CSV** (spreadsheet-ready) and **JSON** (full API payload)
- Prints a grouped summary to the console

## Planning a move to GitHub?

Separate archived and empty projects from active repositories. Check large repositories and Git LFS usage before choosing a pilot. Keep the CSV private because it contains project names and clone URLs.

[See what Shyftport migrates from GitLab to GitHub](https://shyftport.dev/en/gitlab-to-github-migration?utm_source=github&utm_medium=readme&utm_campaign=gl_discovery).

You can analyze the exported CSV offline without credentials. For direct GitLab.com discovery, set `GITLAB_TOKEN` with read API access and run the separate readiness CLI.

```sh
shyftport-readiness gitlab example/team --output gitlab.md
```

[Install the Python CLI](https://github.com/n8group-oss/shyftport-migration-readiness#run-locally) · [Run the free GitHub Action](https://github.com/marketplace/actions/shyftport-gitlab-migration-readiness)

## Prerequisites

| Requirement | Details |
|---|---|
| **PowerShell** | 5.1+ (Windows) or 7+ (cross-platform) |
| **GitLab Token** | Personal Access Token with **`read_api`** scope |
| **Network** | Access to the GitLab instance API |

### Creating a GitLab Token

1. Go to **GitLab → Settings → Access Tokens**
2. Create a token with the **`read_api`** scope
3. Copy the token (starts with `glpat-`)

## Quick Start

```powershell
# 1. Set your token (one-time per session)
$env:GITLAB_TOKEN = "glpat-your-token-here"

# 2. Run discovery for a specific group
.\discovery.ps1 -Group "your-group-name"
```

Output files will be created in the current directory:
- `gitlab_inventory.csv` — flat table of all repositories
- `gitlab_inventory.json` — full API response for audit/reference

## Usage Examples

```powershell
# Scan a specific group and its subgroups
.\discovery.ps1 -Group "my-org"

# Pass token directly (instead of environment variable)
.\discovery.ps1 -Group "my-org" -Token "glpat-xxxx"

# Self-hosted GitLab instance
.\discovery.ps1 -Url https://gitlab.mycompany.com -Group "my-org"

# List all projects you are a member of (no group filter)
.\discovery.ps1

# List every project visible to the token
.\discovery.ps1 -AllVisible

# Custom output file names
.\discovery.ps1 -Group "my-org" -OutPrefix "my_scan_results"
```

## Parameters

| Parameter | Required | Default | Description |
|---|---|---|---|
| `-Url` | No | `https://gitlab.com` | GitLab instance base URL |
| `-Token` | No | `$env:GITLAB_TOKEN` | Personal access token (`read_api` scope) |
| `-Group` | No | — | Limit scan to this group path (recommended) |
| `-AllVisible` | No | `$false` | List all projects visible to the token |
| `-OutPrefix` | No | `gitlab_inventory` | Output filename prefix |

## CSV Output Columns

| Column | Description |
|---|---|
| `project_id` | GitLab project ID |
| `project_name` | Repository name |
| `path_with_namespace` | Full path (e.g. `my-org/my-repo`) |
| `group_path` | Parent group path |
| `visibility` | `private`, `internal`, or `public` |
| `default_branch` | Default branch name |
| `archived` | Whether the repo is archived |
| `empty_repo` | Whether the repo has no commits |
| `repo_size_bytes` | Repository size in bytes |
| `last_activity_at` | Last activity timestamp |
| `created_at` | Creation timestamp |
| `http_clone_url` | HTTPS clone URL |
| `ssh_clone_url` | SSH clone URL |
| `web_url` | Web browser URL |

## Built-in Help

```powershell
Get-Help .\discovery.ps1 -Full
```

## Troubleshooting

| Issue | Solution |
|---|---|
| `401 Unauthorized` | Check your token — it may be expired or invalid |
| `403 Forbidden` | Token needs the `read_api` scope |
| Script hangs / slow | Use `-Group` to scope the scan instead of scanning all of gitlab.com |
| Execution policy error | Run `Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned` |
