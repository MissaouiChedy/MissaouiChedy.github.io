#requires -Version 7.0

<#
.SYNOPSIS
Shows the word count and section depth of every post under _posts.

.DESCRIPTION
Scans the Markdown (.md) posts under _posts and outputs one row
per post, sorted by word count (descending), with the following columns:
- Article: the front matter title (HTML tags removed), or the file name if there is no title.
- Words: the number of words in the post body, code samples included.
- SectionDepth: how many heading levels the post nests, counted from its top heading level.
  For example a post using only "##" headings has a depth of 1, a post using "##" and "###"
  has a depth of 2, and a post with no headings has a depth of 0.

Counting rules:
- The YAML front matter is ignored.
- Fenced code blocks (``` or ~~~) are counted as is, and their content is never treated as headings.
- Outside of code, HTML tags and comments, Liquid tags ({% %} and {{ }}), image references and
  link URLs are removed before counting; link texts are kept.
- A word is any whitespace separated token containing at least one letter or digit, so
  punctuation only tokens (braces, table pipes, list dashes) are not counted.

.PARAMETER PostsPath
Path to the posts folder. Defaults to the _posts folder next to the _tools folder.

.EXAMPLE
./_tools/Get-PostsLengthAnalytics.ps1

Displays the table for all posts.

.EXAMPLE
./_tools/Get-PostsLengthAnalytics.ps1 | Select-Object -First 10

Displays the ten longest posts.

.NOTES
Use Get-Help ./_tools/Get-PostsLengthAnalytics.ps1 -Detailed for full help.
#>
[CmdletBinding()]
param(
    [string]$PostsPath = (Join-Path $PSScriptRoot '..' '_posts')
)

$ErrorActionPreference = 'Stop'

$resolvedPath = [System.IO.Path]::GetFullPath($PostsPath)
if (-not (Test-Path -LiteralPath $resolvedPath -PathType Container)) {
    throw "Posts folder does not exist: $resolvedPath"
}

function Measure-Words {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return 0
    }

    return @($Text -split '\s+' | Where-Object { $_ -match '[\p{L}\p{N}]' }).Count
}

function Remove-ProseMarkup {
    param([string]$Text)

    $clean = $Text
    $clean = $clean -replace '(?s)<!--.*?-->', ' '
    $clean = $clean -replace '(?s)\{%.*?%\}', ' '
    $clean = $clean -replace '(?s)\{\{.*?\}\}', ' '
    $clean = $clean -replace '!\[[^\]]*\]\([^)]*\)', ' '
    $clean = $clean -replace '\[([^\]]*)\]\([^)]*\)', '$1'
    $clean = $clean -replace '(?m)^\s*\[[^\]]+\]:\s*\S+.*$', ' '
    $clean = $clean -replace '(?s)<[^>]+>', ' '
    $clean = $clean -replace '&nbsp;', ' '

    return $clean
}

function Get-PostAnalytics {
    param([System.IO.FileInfo]$File)

    $raw = Get-Content -LiteralPath $File.FullName -Raw
    if ($null -eq $raw) {
        $raw = ''
    }

    $title = $null
    $body = $raw
    if ($raw -match '^(?s)---\r?\n(.*?)\r?\n---\r?\n?') {
        $frontMatter = $Matches[1]
        $body = $raw.Substring($Matches[0].Length)

        if ($frontMatter -match '(?m)^title\s*:\s*(.+?)\s*$') {
            $title = $Matches[1].Trim().Trim('"', "'")
            $title = ($title -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim()
        }
    }

    if ([string]::IsNullOrWhiteSpace($title)) {
        $title = $File.BaseName
    }

    $headingLevels = [System.Collections.Generic.HashSet[int]]::new()
    $prose = [System.Text.StringBuilder]::new()
    $code = [System.Text.StringBuilder]::new()
    $fence = $null

    foreach ($line in ($body -split '\r?\n')) {
        if ($null -ne $fence) {
            if ($line -match "^\s{0,3}$([regex]::Escape($fence))+\s*$") {
                $fence = $null
            }
            else {
                [void]$code.AppendLine($line)
            }
            continue
        }

        if ($line -match '^\s{0,3}(```|~~~)') {
            $fence = $Matches[1]
            continue
        }

        if ($line -match '^\s{0,3}(#{1,6})\s+\S') {
            [void]$headingLevels.Add($Matches[1].Length)
            $line = $line -replace '^\s{0,3}#{1,6}\s+', '' -replace '\s+#+\s*$', ''
        }

        foreach ($htmlHeading in [regex]::Matches($line, '<h([1-6])[\s>]', 'IgnoreCase')) {
            [void]$headingLevels.Add([int]$htmlHeading.Groups[1].Value)
        }

        [void]$prose.AppendLine($line)
    }

    $sectionDepth = 0
    if ($headingLevels.Count -gt 0) {
        $levels = [int[]]@($headingLevels)
        $sectionDepth = [int](([System.Linq.Enumerable]::Max($levels)) - ([System.Linq.Enumerable]::Min($levels)) + 1)
    }

    $words = (Measure-Words (Remove-ProseMarkup $prose.ToString())) + (Measure-Words $code.ToString())

    [PSCustomObject]@{
        Article      = $title
        Words        = $words
        SectionDepth = $sectionDepth
    }
}

Get-ChildItem -LiteralPath $resolvedPath -File |
    Where-Object { $_.Extension -eq '.md' } |
    ForEach-Object { Get-PostAnalytics -File $_ } |
    Sort-Object -Property @{ Expression = 'Words'; Descending = $true }, 'Article'
