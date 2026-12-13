#requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../../Sources/Telegram/Formatting/Captions.ps1')

$options = @{
    MaxTags = 7
    TagOrder = 'Full', 'Short', 'Common', 'Game', 'Judge', 'Comment'
    TagEnabled = @{ Full = $true; Short = $true; Common = $true; Game = $true; Judge = $true; Comment = $true }
    CommonTags = @('###Видео!', 'уровень 2')
    GameTags = @{ Puzzle = @{ Full = 'Игра...  Семь'; Short = '#ИС'; Tags = @('Уровень_2', 'Дуэт') } }
}
$config = @{ Telegram = $options }
$clip = @{
    Game = 'Puzzle'
    Caption = 'Снова <ход> & *очки*'
    Tags = @('123', 'ДУЭТ', '#Игра-Семь', 'Раунд-1')
}

$reply = ConvertFrom-ClipComment -Text 'Ход #лаборатория, #Лаборатория #𐐡_2 #ход-конец #123 C#code'
if ($reply -isnot [hashtable] -or $reply.Tags -isnot [string[]] -or
    ($reply.Tags -join ',') -cne 'лаборатория,𐐡_2,ход' -or
    $reply.Comment -cne 'Ход, -конец #123 C#code') {
    throw 'The comment lost text or returned incorrect tags.'
}

$plain = ConvertFrom-ClipComment -Text 'Score  #123'
if ($plain.Comment -cne 'Score  #123' -or $plain.Tags -isnot [string[]] -or $plain.Tags.Length) {
    throw 'A score changed a comment with no tags.'
}

$clip.OwnerTags = $reply.Tags
$text = Format-ClipCaption -Config $config -Candidate $clip
if ($text -isnot [string] -or $text -cne "#Игра_Семь #ИС #Видео #уровень_2 #Дуэт #Раунд_1 #лаборатория`nСнова <ход> & *очки*") {
    throw 'The caption changed the source order, tag spelling or plain text.'
}

$options.TagOrder = 'Comment', 'Judge', 'Full', 'Common', 'Short', 'Game'
$options.TagEnabled.Judge = $false
$options.MaxTags = 5
$clip.Caption = 'C# #4 #слово ##пять!'
$text = Format-ClipCaption -Config $config -Candidate $clip
if ($text -cne "#лаборатория #𐐡_2 #ход #Игра_Семь #Видео`nC# #4 слово пять!") {
    throw 'The replacement caption ignored the source switches, order or tag limit.'
}

$options.TagOrder = 'Full', 'Short'
$unknown = @{ Game = '𐐡 — Лес' }
if ((Format-ClipCaption -Config $config -Candidate $unknown) -cne '#𐐡_Лес #𐐡Л') {
    throw 'The fallback lost part of the name or its initials.'
}

$options.TagOrder = @('Comment')
$long = 'я' * 255
$clip.OwnerTags = @(('2' * 256 + 'A'), ($long + '𐐡'), ($long + 'бв'))
$clip.Caption = ''
if ((Format-ClipCaption -Config $config -Candidate $clip) -cne "#$long #${long}б") {
    throw 'A tag exceeded its limit, lost its only letter or split a character.'
}

$clip.OwnerTags = @('a')
$clip.Caption = 'ю' * 1020 + '🎲'
if ((Format-ClipCaption -Config $config -Candidate $clip) -cne ("#a`n" + 'ю' * 1020)) {
    throw 'The caption cut a character in half.'
}

$options.MaxTags = 0
$clip.Caption = 'ю' * 1022 + '🎲!'
if ((Format-ClipCaption -Config $config -Candidate $clip) -cne ('ю' * 1022 + '🎲')) {
    throw 'The caption did not fit exactly when tags were off.'
}

$random = [Random]::new(73)
$parts = @('é', "e`u{301}", "#", '---', 'Я', '𐐡', '２', "`n", '🎲', '_', [char]0xD800)
$strictUtf8 = [Text.UTF8Encoding]::new($false, $true)
foreach ($case in 1..40) {
    $options.MaxTags = $random.Next(1, 10)
    $clip.OwnerTags = foreach ($number in 1..12) {
        $part = $parts[$random.Next($parts.Count)]
        "tag$number" + ([string]$part * $random.Next(1, 400))
    }
    $clip.Caption = "🎲$([char]0xDC00)" + 'д' * 1100
    $text = Format-ClipCaption -Config $config -Candidate $clip
    [void]$strictUtf8.GetByteCount($text)
    $header, $body = $text -split "`n", 2
    $tags = $header -split ' '
    if ($text.Length -gt 1024 -or -not $body.StartsWith('🎲') -or $tags.Count -gt $options.MaxTags) {
        throw "The caption exceeded its limits or lost its text in case $case."
    }
    foreach ($tag in $tags) {
        if ($tag.Length -gt 257 -or $tag -cnotmatch '^#tag[0-9]+(?:[\p{L}\p{Nd}_]|𐐡)*$') {
            throw "The caption contained an invalid tag in case $case."
        }
    }
}

'Caption tests passed.'
