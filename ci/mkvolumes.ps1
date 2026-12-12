# drop!: create volumes with other file systems, and an SMB share of an
# NTFS folder, for the tests. Not part of Git.
$volumes = @(
	@{ fs = 'NTFS'; letter = 'P' },
	@{ fs = 'ReFS'; letter = 'Q' },
	@{ fs = 'FAT32'; letter = 'R' },
	@{ fs = 'exFAT'; letter = 'S' }
)
foreach ($v in $volumes) {
	$vhd = Join-Path $env:RUNNER_TEMP "$($v.fs).vhdx"
	$script = Join-Path $env:RUNNER_TEMP "diskpart-$($v.fs).txt"
	@(
		"create vdisk file=`"$vhd`" maximum=4096 type=expandable",
		"select vdisk file=`"$vhd`"",
		"attach vdisk",
		"create partition primary",
		"format fs=$($v.fs) quick label=$($v.fs)",
		"assign letter=$($v.letter)"
	) | Set-Content -Encoding ascii $script
	$out = diskpart /s $script
	if ($LASTEXITCODE -ne 0) {
		Write-Output "::warning::diskpart failed for $($v.fs)"
		$out | Write-Output
	}
}
$share = Join-Path $env:RUNNER_TEMP 'smb'
New-Item -ItemType Directory -Force $share | Out-Null
New-SmbShare -Name gitsmb -Path $share -FullAccess 'Everyone' | Out-Null
net use Z: \\localhost\gitsmb
Get-Volume | Where-Object DriveLetter | Sort-Object DriveLetter |
	Format-Table DriveLetter, FileSystem, FileSystemLabel, Size -AutoSize |
	Out-String | Write-Output
Get-PSDrive -PSProvider FileSystem |
	Format-Table Name, Root, DisplayRoot -AutoSize | Out-String | Write-Output
