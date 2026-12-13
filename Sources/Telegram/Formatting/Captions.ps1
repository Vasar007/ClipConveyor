function ConvertTo-ClipText {
    param([string]$Text)

    # Replace isolated surrogates before Unicode normalization.
    $utf8 = [Text.Encoding]::UTF8
    return $utf8.GetString($utf8.GetBytes($Text)).Normalize()
}

function ConvertTo-ClipTag {
    param([string]$Text)

    $body = [Text.StringBuilder]::new()
    $hasLetter = $false
    $separator = $false
    foreach ($rune in (ConvertTo-ClipText -Text $Text).EnumerateRunes()) {
        if (-not [Text.Rune]::IsLetterOrDigit($rune) -and $rune.Value -ne [int][char]'_') {
            $separator = $body.Length -gt 0
            continue
        }

        if ($body.Length + [int]$separator + $rune.Utf16SequenceLength -gt 256) { break }
        if ($separator) { [void]$body.Append('_') }
        $separator = $false
        [void]$body.Append($rune.ToString())
        $hasLetter = $hasLetter -or [Text.Rune]::IsLetter($rune)
    }
    if ($hasLetter) { return $body.ToString() }
}

function ConvertFrom-ClipComment {
    param([string]$Text, [switch]$KeepTagWords)

    $tags = [Collections.Generic.List[string]]::new()
    $comment = (ConvertTo-ClipText -Text $Text) -replace '(?<![\p{L}\p{Nd}_#])#+([^\s#]+)', {
        $word = $_.Groups[1].Value
        $length = 0
        foreach ($rune in $word.EnumerateRunes()) {
            if (-not [Text.Rune]::IsLetterOrDigit($rune) -and $rune.Value -ne [int][char]'_') { break }
            $length += $rune.Utf16SequenceLength
        }

        $tag = ConvertTo-ClipTag -Text $word.Substring(0, $length)
        if (-not $tag) { return $_.Value }
        if ($tag -notin $tags) { $tags.Add($tag) }
        if ($KeepTagWords) { return $word }
        return $word.Substring($length)
    }

    if (-not $KeepTagWords -and $tags.Count) {
        $comment = $comment -replace '[ \t]+', ' ' -replace ' ([,.!?])', '$1'
    }
    return @{ Comment = $comment.Trim(); Tags = $tags.ToArray() }
}

function Format-ClipCaption {
    param(
        [System.Collections.IDictionary]$Config,
        [System.Collections.IDictionary]$Candidate
    )

    $options = $Config.Telegram
    $game = [string]$Candidate['Game']
    $map = $options.GameTags[$game] ?? @{}
    $full = (ConvertTo-ClipTag -Text $map['Full']) ?? (ConvertTo-ClipTag -Text $game)
    $short = $map['Short']
    if (-not $short -and $full -match '_') {
        $initials = foreach ($part in $full.Split('_')) {
            if ($part) { @($part.EnumerateRunes())[0].ToString() }
        }
        $short = $initials -join ''
    }

    $sources = @{
        Full = $full
        Short = $short
        Common = $options.CommonTags
        Game = $map['Tags']
        Judge = $Candidate['Tags']
        Comment = $Candidate['OwnerTags']
    }

    # A replacement caption cannot bypass the tag limit or source switches.
    $caption = (ConvertFrom-ClipComment -Text $Candidate['Caption'] -KeepTagWords).Comment
    $tags = [Collections.Generic.List[string]]::new()
    $remaining = 1024
    foreach ($source in $options.TagOrder) {
        if (-not $options.TagEnabled[$source]) { continue }
        foreach ($value in $sources[$source]) {
            if ($tags.Count -ge $options.MaxTags) { break }
            $tag = ConvertTo-ClipTag -Text $value
            if (-not $tag -or "#$tag" -in $tags) { continue }

            # Reserve one separator per tag and room for the first caption character.
            $cost = $tag.Length + 2
            if ($remaining - $cost -lt [Math]::Min(2, $caption.Length)) { continue }
            $tags.Add("#$tag")
            $remaining -= $cost
        }
    }

    if ($caption.Length -gt $remaining) {
        if ([char]::IsHighSurrogate($caption[$remaining - 1])) { $remaining-- }
        $caption = $caption.Substring(0, $remaining)
    }
    return (($tags -join ' ') + "`n" + $caption).Trim()
}
