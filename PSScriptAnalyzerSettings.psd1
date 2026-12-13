@{
    Severity = @('ParseError', 'Warning', 'Error')
    # PowerShell 7 reads UTF-8 without a byte order mark on both platforms.
    ExcludeRules = @('PSUseBOMForUnicodeEncodedFile')
}
