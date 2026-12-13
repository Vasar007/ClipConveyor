#Requires -Version 7.4

. "$PSScriptRoot/Fixture.ps1"

# Test the shell contract without calling the Recycle Bin.
Add-Type -LiteralPath "$recordingModule/WindowsBin.cs"
$type = [ClipConveyor.Recordings.WindowsBin]
$item = $type.GetNestedType('IShellItem', 'NonPublic')
$source = $type.GetNestedType('ITransferSource', 'NonPublic')
$slots = ($source.GetMethods() | Sort-Object MetadataToken).Name -join ','
Assert-Recording ($item.GUID -eq '43826d1e-e718-42ee-bc55-a1e261c37bfe' -and
    (($item.GetMethods() | Sort-Object MetadataToken).Name -join ',') -ceq 'BindToHandler,GetParent') 'Wrong shell item interface.'
Assert-Recording ($source.GUID -eq '00adb003-bde9-45c6-8e29-d09f9353e108' -and
    $slots -ceq 'Advise,Unadvise,SetProperties,OpenItem,MoveItem,RecycleItem') 'Wrong transfer interface or recycle slot.'
Assert-Recording ($type::HasReceipt(0, $true) -and $type::HasReceipt(0x00270001, $true)) 'A successful receipt needs a new item.'
foreach ($status in 0x800704c7, 0x80004005, 0x80270000, 0x00270003, 0x00270004) {
    Assert-Recording (!$type::HasReceipt($status, $true)) 'Cancellation, failure or a pending result counted as success.'
}
Assert-Recording (!$type::HasReceipt(0, $false)) 'A missing bin item counted as success.'

'Windows bin contract tests passed.'
