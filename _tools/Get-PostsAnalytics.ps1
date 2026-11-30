#requires -Version 7.0

<#
.SYNOPSIS
Shows length, structure and readability analytics for the posts under _posts, or for a single article.

.DESCRIPTION
Scans the Markdown (.md) posts under _posts, or a single article given with -Path, and outputs
one row per article with the following columns:
- Article: the front matter title (HTML tags removed), or the file name if there is no title.
- Words: the number of words in the post body, code samples included.
- SectionDepth: how many heading levels the post nests, counted from its top heading level.
  For example a post using only "##" headings has a depth of 1, a post using "##" and "###"
  has a depth of 2, and a post with no headings has a depth of 0.
- FleschKincaidGrade: the Flesch-Kincaid Grade Level of the prose, rounded to one decimal.
  It approximates the US school grade needed to understand the text, lower is easier to read:
  0.39 * (words / sentences) + 11.8 * (syllables / words) - 15.59

Each row also carries properties hidden from the default view (use Format-List * or Select-Object *):
- Path: the article path, relative to the repository root.
- ProseWords, Sentences, Syllables: the inputs of the Flesch-Kincaid formula.

Rows are sorted by Words (descending) unless -SortBy and -SortOrder say otherwise.

Word counting rules (Words):
- The YAML front matter is ignored.
- Fenced code blocks (``` or ~~~) are counted as is, and their content is never treated as headings.
- Outside of code, HTML tags and comments, Liquid tags ({% %} and {{ }}), image references and
  link URLs are removed before counting; link texts are kept.
- A word is any whitespace separated token containing at least one letter or digit, so
  punctuation only tokens (braces, table pipes, list dashes) are not counted.

Readability rules (FleschKincaidGrade):
- Only prose is scored: fenced code blocks are excluded. Inline code spans are kept as words, with
  their punctuation replaced by spaces, so `IObservable<T>` counts as two words. ProseWords is
  therefore usually lower than Words, but can be slightly higher for a post without code blocks.
- The same markup as for Words is removed, as well as bare URLs.
- Paragraphs, headings, list items, table rows and HTML block elements (div, p, br, li...) each
  end a sentence, even without terminal punctuation.
- Inside a block, a sentence ends at ".", "!" or "?" (closing quotes and brackets included) followed
  by the end of the block, or by a space and a word that does not start with a lowercase letter.
  So 'Did it run?" when...' stays one sentence. The abbreviations "i.e." and "vs." do not end a sentence.
- Syllables are estimated with an English vowel group heuristic. The grade is an approximation,
  more reliable to compare posts with each other than as an absolute measure.

.PARAMETER Path
Path of a single article to analyze, for example _posts/2017-01-01-my-post.md.
A relative path is resolved from the current folder first, then from the repository root,
so it works both from the repository root and from inside _tools.

.PARAMETER PostsPath
Path to the posts folder. Defaults to the _posts folder next to the _tools folder.
Ignored when -Path is used.

.PARAMETER SortBy
The column to sort on: Article, Words, SectionDepth or FleschKincaidGrade. Defaults to Words.
Ties are sorted by Article.

.PARAMETER SortOrder
Ascending or Descending. Defaults to Ascending when sorting by Article, Descending otherwise.

.EXAMPLE
./_tools/Get-PostsAnalytics.ps1

Displays the analytics of all posts, longest first.

.EXAMPLE
./_tools/Get-PostsAnalytics.ps1 -SortBy FleschKincaidGrade | Select-Object -First 10

Displays the ten hardest posts to read.

.EXAMPLE
./_tools/Get-PostsAnalytics.ps1 -SortBy Words -SortOrder Ascending

Displays all posts, shortest first.

.EXAMPLE
./_tools/Get-PostsAnalytics.ps1 _posts/2026-11-30-idempotent-event-processing-with-azure-event-hubs-part-3-rely-on-natural-state.md | Format-List *

Displays every measurement of a single article, including the Flesch-Kincaid inputs.

.NOTES
Use Get-Help ./_tools/Get-PostsAnalytics.ps1 -Detailed for full help.
#>
[CmdletBinding(DefaultParameterSetName = 'AllPosts')]
param(
    [Parameter(ParameterSetName = 'SingleArticle', Mandatory, Position = 0)]
    [string]$Path,

    [Parameter(ParameterSetName = 'AllPosts')]
    [string]$PostsPath = (Join-Path $PSScriptRoot '..' '_posts'),

    [ValidateSet('Article', 'Words', 'SectionDepth', 'FleschKincaidGrade')]
    [string]$SortBy = 'Words',

    [ValidateSet('Ascending', 'Descending')]
    [string]$SortOrder
)

$ErrorActionPreference = 'Stop'

$analyticsTypeName = 'TechDominator.PostAnalytics'
$repositoryRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$currentLocation = (Get-Location -PSProvider FileSystem).ProviderPath

# Keeps the default table readable, the other properties stay available with Format-List *
Update-TypeData -TypeName $analyticsTypeName -Force `
    -DefaultDisplayPropertySet 'Article', 'Words', 'SectionDepth', 'FleschKincaidGrade'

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

function ConvertTo-ReadableText {
    param([string]$Text)

    $clean = $Text
    # Inline code reads as words, but its dots and parentheses must not end sentences
    $clean = $clean -replace '(`+)([^`\r\n]+?)\1', { ' ' + ($_.Groups[2].Value -replace '[^\p{L}\p{N}]+', ' ') + ' ' }
    # HTML block elements end a sentence, like a Markdown paragraph does
    $clean = $clean -replace '(?i)</?(?:p|div|br|hr|li|ul|ol|h[1-6]|table|thead|tbody|tr|td|th|blockquote|figure|figcaption|section|details|summary)\b[^>]*>', "`n`n"
    $clean = Remove-ProseMarkup $clean
    $clean = $clean -replace '\b(?:https?|ftp)://\S+', ' '
    $clean = [System.Net.WebUtility]::HtmlDecode($clean)
    $clean = $clean -replace '(?i)\bi\.e\.', 'ie' -replace '(?i)\bvs\.', 'vs'

    return $clean
}

function Measure-Readability {
    param([string]$Text)

    $syllableCache = @{}
    $sentences = 0
    $words = 0
    $syllables = 0

    foreach ($block in ($Text -split '\r?\n\s*\r?\n')) {
        # A terminator followed by a lowercase word is mid-sentence: 'did I process it?" when...'
        # -csplit, because a case-insensitive \p{Ll} would match uppercase letters too
        foreach ($sentence in ($block -csplit '[.!?]+["'')\]]*(?=\s+[^\p{Ll}\s]|\s*$)')) {
            $sentenceWords = 0

            foreach ($token in ($sentence -split '\s+')) {
                if ($token -notmatch '[\p{L}\p{N}]') {
                    continue
                }

                $sentenceWords++
                $letters = $token.ToLowerInvariant() -replace '[^a-z]', ''
                if (-not $syllableCache.ContainsKey($letters)) {
                    $syllableCache[$letters] = Measure-Syllables $letters
                }
                $syllables += $syllableCache[$letters]
            }

            if ($sentenceWords -gt 0) {
                $sentences++
                $words += $sentenceWords
            }
        }
    }

    $grade = $null
    if ($words -gt 0) {
        $grade = [Math]::Round(0.39 * ($words / $sentences) + 11.8 * ($syllables / $words) - 15.59, 1)
    }

    return [PSCustomObject]@{
        Words     = $words
        Sentences = $sentences
        Syllables = $syllables
        Grade     = $grade
    }
}

function Measure-Syllables {
    param([string]$Letters)

    # Numbers and short words count as one syllable
    if ($Letters.Length -le 3) {
        return 1
    }

    # Silent endings ("makes", "used", "make"), but not "-le" ("table") nor vowel endings ("agree")
    $stem = $Letters -replace '(?:[^laeiouy]es|ed|[^laeiouy]e)$', '' -replace '^y', ''

    return [Math]::Max(1, [regex]::Matches($stem, '[aeiouy]{1,2}').Count)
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
    $readable = [System.Text.StringBuilder]::new()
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
            # A code block ends the paragraph before it
            [void]$readable.AppendLine()
            continue
        }

        $isHeading = $false
        if ($line -match '^\s{0,3}(#{1,6})\s+\S') {
            [void]$headingLevels.Add($Matches[1].Length)
            $line = $line -replace '^\s{0,3}#{1,6}\s+', '' -replace '\s+#+\s*$', ''
            $isHeading = $true
        }

        foreach ($htmlHeading in [regex]::Matches($line, '<h([1-6])[\s>]', 'IgnoreCase')) {
            [void]$headingLevels.Add([int]$htmlHeading.Groups[1].Value)
        }

        [void]$prose.AppendLine($line)

        # Headings, list items and table rows are sentences of their own, even without a period.
        # List items and table rows stay open after them, so that their continuation lines join them.
        if ($isHeading) {
            [void]$readable.AppendLine().AppendLine($line).AppendLine()
        }
        elseif ($line -match '^\s*(?:[-*+]|\d+[.)])\s+') {
            [void]$readable.AppendLine().AppendLine(($line -replace '^\s*(?:[-*+]|\d+[.)])\s+', ''))
        }
        elseif ($line -match '^\s*\|') {
            [void]$readable.AppendLine().AppendLine(($line -replace '\|', ' '))
        }
        else {
            [void]$readable.AppendLine(($line -replace '^\s*(?:>\s?)+', ''))
        }
    }

    $sectionDepth = 0
    if ($headingLevels.Count -gt 0) {
        $levels = [int[]]@($headingLevels)
        $sectionDepth = [int](([System.Linq.Enumerable]::Max($levels)) - ([System.Linq.Enumerable]::Min($levels)) + 1)
    }

    $words = (Measure-Words (Remove-ProseMarkup $prose.ToString())) + (Measure-Words $code.ToString())
    $readability = Measure-Readability (ConvertTo-ReadableText $readable.ToString())

    $result = [PSCustomObject]@{
        Article            = $title
        Words              = $words
        SectionDepth       = $sectionDepth
        FleschKincaidGrade = $readability.Grade
        Path               = [System.IO.Path]::GetRelativePath($repositoryRoot, $File.FullName).Replace('\', '/')
        ProseWords         = $readability.Words
        Sentences          = $readability.Sentences
        Syllables          = $readability.Syllables
    }
    $result.PSObject.TypeNames.Insert(0, $analyticsTypeName)

    return $result
}

function Resolve-ArticleFile {
    param([string]$ArticlePath)

    $candidates = @(
        [System.IO.Path]::GetFullPath($ArticlePath, $currentLocation)
        [System.IO.Path]::GetFullPath($ArticlePath, $repositoryRoot)
    ) | Select-Object -Unique

    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return Get-Item -LiteralPath $candidate
        }

        if (Test-Path -LiteralPath $candidate -PathType Container) {
            throw "'$ArticlePath' is a folder, use -PostsPath to analyze a folder of posts."
        }
    }

    throw "Article not found: '$ArticlePath'. Looked for: $($candidates -join ', ')"
}

if ($PSCmdlet.ParameterSetName -eq 'SingleArticle') {
    $files = @(Resolve-ArticleFile -ArticlePath $Path)
}
else {
    $resolvedPostsPath = [System.IO.Path]::GetFullPath($PostsPath, $currentLocation)
    if (-not (Test-Path -LiteralPath $resolvedPostsPath -PathType Container)) {
        throw "Posts folder does not exist: $resolvedPostsPath"
    }

    $files = @(Get-ChildItem -LiteralPath $resolvedPostsPath -File | Where-Object { $_.Extension -eq '.md' })
}

if (-not $PSBoundParameters.ContainsKey('SortOrder')) {
    $SortOrder = if ($SortBy -eq 'Article') { 'Ascending' } else { 'Descending' }
}

$tieBreaker = if ($SortBy -eq 'Article') { 'Path' } else { 'Article' }
$sortProperties = @(
    @{ Expression = $SortBy; Descending = ($SortOrder -eq 'Descending') }
    @{ Expression = $tieBreaker; Descending = $false }
)

$files |
    ForEach-Object { Get-PostAnalytics -File $_ } |
    Sort-Object -Property $sortProperties
