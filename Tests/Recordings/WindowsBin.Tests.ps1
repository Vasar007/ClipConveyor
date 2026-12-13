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
$handler = $type.GetField('TransferHandler', 'NonPublic, Static').GetValue($null)
$bin = $type.GetField('RecycleFolder', 'NonPublic, Static').GetValue($null)
Assert-Recording ($handler -eq 'd5e346a1-f753-4932-b403-4574800e2498' -and
    $bin -eq 'b7534046-3ecb-4c18-be4e-64cd4cb7d6ac') 'Wrong Windows transfer handler or bin.'
$method = $source.GetMethod('RecycleItem')
$parameters = $method.GetParameters()
Assert-Recording ($method.ReturnType -eq [int] -and $parameters.Length -eq 4 -and
    $parameters[0].ParameterType -eq $item -and $parameters[1].ParameterType -eq $item -and
    $parameters[2].ParameterType -eq [uint32] -and $parameters[3].IsOut -and
    $parameters[3].ParameterType -eq $item.MakeByRefType() -and
    $method.GetMethodImplementationFlags().HasFlag([Reflection.MethodImplAttributes]::PreserveSig)) 'The recycle signature must match the Windows SDK.'
Assert-Recording ($type::HasReceipt(0, $true) -and $type::HasReceipt(0x00270001, $true)) 'A successful receipt needs a new item.'
foreach ($status in 0x800704c7, 0x80004005, 0x80270000, 0x00270003, 0x00270004) {
    Assert-Recording (!$type::HasReceipt($status, $true)) 'Cancellation, failure or a pending result counted as success.'
}
Assert-Recording (!$type::HasReceipt(0, $false)) 'A missing bin item counted as success.'

'Windows bin contract tests passed.'
